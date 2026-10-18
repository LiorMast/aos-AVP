#!/usr/bin/env python3
"""Pull Nova's generated video thumbnails off an Android device without root or run-as.

Nova's VideoProvider (authority com.archos.media.videocommunity) is exported and serves every row of its
`thumbnails` table through openFile(), so `adb shell content read` can stream the JPEGs that live in the
app-private app_image_thumbs/ directory. This script is read-only on the device: it writes nothing there.

* resumable: a thumbnail already staged and valid is skipped on the next run
* every file is fully decoded as a JPEG before it is accepted
* survives the device dropping off adb: it waits (--wait-minutes) for it to come back and re-pulls what was lost
* writes <out-dir>/<prefix>.tar (members named app_image_thumbs/<file>.jpg, restorable with
  `run-as org.courville.nova tar -xf -`) and <out-dir>/<prefix>.manifest.csv with a sha256 per file.
  Nothing final-looking is written unless every thumbnail was pulled (partial runs get *.partial.csv, no tar).
"""
import argparse
import base64
import concurrent.futures as cf
import csv
import hashlib
import io
import os
import re
import sqlite3
import subprocess
import sys
import tarfile
import threading
import time

from PIL import Image

URI = "content://com.archos.media.videocommunity/external/video/thumbnails"
ROW = re.compile(r"Row: \d+ _id=(\d+), _data=(.*?), video_id=([^,\s]+)")


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


class Device:
    def __init__(self, adb, serial):
        self.adb, self.serial = adb, serial

    def run(self, command, timeout=300):
        return subprocess.run([self.adb, "-s", self.serial, "exec-out", command],
                              capture_output=True, timeout=timeout).stdout.decode("utf-8", "replace")

    def state(self):
        try:
            r = subprocess.run([self.adb, "-s", self.serial, "get-state"], capture_output=True, timeout=30)
            return (r.stdout.decode().strip() or r.stderr.decode().strip())
        except Exception as e:  # adb itself hung or vanished
            return f"adb error: {e}"


_outage_logged = threading.Event()


def wait_for_device(dev, max_wait_s):
    """Block until the device is attached and authorised; False if it does not come back in time."""
    t0 = time.time()
    while True:
        st = dev.state()
        if st == "device":
            if _outage_logged.is_set():
                _outage_logged.clear()
                log("device is back")
            return True
        if not _outage_logged.is_set():
            _outage_logged.set()
            log(f"device {dev.serial} not available ({st[:70]}); waiting up to {max_wait_s // 60} min for it to reconnect")
        if time.time() - t0 > max_wait_s:
            return False
        time.sleep(5)


def enumerate_rows(dev):
    """All (thumb_id, device_path, video_id) rows according to the app's own provider."""
    text = dev.run(f"content query --uri {URI} --projection _id:_data:video_id")
    rows = [(int(m.group(1)), m.group(2), m.group(3)) for m in map(ROW.match, text.splitlines()) if m]
    count = dev.run(f"content query --uri {URI} --projection 'count(*)'")
    expected = int(re.search(r"count\(\*\)=(\d+)", count).group(1))
    return rows, expected


def check_jpeg(data):
    """Fully decode; returns (width, height) or raises."""
    img = Image.open(io.BytesIO(data))
    if img.format != "JPEG":
        raise ValueError(f"not a JPEG ({img.format})")
    img.load()
    return img.size


def staged_ok(path):
    try:
        if os.path.getsize(path) == 0:
            return False
        with open(path, "rb") as f:
            check_jpeg(f.read())
        return True
    except Exception:
        return False


def store(stage, name, data):
    path = os.path.join(stage, name)
    tmp = path + ".part"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)
    try:  # file names are creation times in ms; keep them as mtimes
        ts = int(os.path.splitext(name)[0]) / 1000.0
        os.utime(path, (ts, ts))
    except ValueError:
        pass


def pull_once(dev, batch, stage):
    """Stream one batch through a single adb session. Returns (done_ids, bytes)."""
    names = {i: os.path.basename(p) for i, p, _ in batch}
    ids = " ".join(str(i) for i, _, _ in batch)
    script = (f"for id in {ids}; do echo @@BEGIN $id; content read --uri {URI}/$id 2>/dev/null"
              f" | base64 -w0; echo; echo @@END $id; done")
    proc = subprocess.Popen([dev.adb, "-s", dev.serial, "exec-out", script],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    watchdog = threading.Timer(60 + 5 * len(batch), proc.kill)
    watchdog.start()
    done, nbytes, cur, payload = set(), 0, None, []
    try:
        for raw in proc.stdout:
            line = raw.rstrip(b"\r\n")
            if line.startswith(b"@@BEGIN "):
                cur, payload = int(line[8:]), []
            elif line.startswith(b"@@END ") and cur is not None:
                try:
                    data = base64.b64decode(b"".join(payload), validate=True)
                    if data:
                        check_jpeg(data)
                        store(stage, names[cur], data)
                        done.add(cur)
                        nbytes += len(data)
                except Exception:
                    pass  # counted as failed, retried in the next round
                cur = None
            elif cur is not None:
                payload.append(line)
    finally:
        watchdog.cancel()
        proc.kill()
        proc.wait()
    return done, nbytes


def pull_batch(dev, batch, stage, max_wait):
    """pull_once, but if the device vanished meanwhile, wait for it and re-pull whatever was lost."""
    done, nbytes, remaining = set(), 0, list(batch)
    for _ in range(4):
        if not wait_for_device(dev, max_wait):
            break
        d, nb = pull_once(dev, remaining, stage)
        done |= d
        nbytes += nb
        remaining = [r for r in remaining if r[0] not in done]
        if not remaining or dev.state() == "device":
            break  # finished, or the device is fine so what is left are genuine per-file failures
    return done, nbytes


def run_pass(dev, todo, stage, jobs, batch_size, total, already, max_wait):
    batches = [todo[i:i + batch_size] for i in range(0, len(todo), batch_size)]
    finished, got_bytes, t0 = 0, 0, time.time()
    done_all = set()
    with cf.ThreadPoolExecutor(max_workers=jobs) as pool:
        futures = [pool.submit(pull_batch, dev, b, stage, max_wait) for b in batches]
        for fut in cf.as_completed(futures):
            done, nbytes = fut.result()
            done_all |= done
            finished += len(done)
            got_bytes += nbytes
            elapsed = time.time() - t0
            rate = finished / elapsed if elapsed else 0
            left = len(todo) - finished
            eta = f"{left / rate / 60:5.1f} min" if rate else "  ?"
            log(f"{already + finished:>6}/{total} thumbnails  {got_bytes / 1e6:7.1f} MB  "
                f"{rate:4.1f} files/s  ETA ~{eta}")
    return done_all


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--serial", required=True)
    ap.add_argument("--adb", default="adb.exe")
    ap.add_argument("--stage", required=True, help="working dir for the individual JPEGs (fast local disk)")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--prefix", required=True, help="output basename, e.g. nova-thumbs_20261018-1330_SM-P613")
    ap.add_argument("--jobs", type=int, default=6)
    ap.add_argument("--batch", type=int, default=100)
    ap.add_argument("--wait-minutes", type=int, default=30, help="how long to wait for the device to (re)appear")
    ap.add_argument("--limit", type=int, default=0, help="only the first N rows (testing)")
    ap.add_argument("--compare-db", help="a Nova export media.db; report which of its thumbnails were pulled")
    ap.add_argument("--no-tar", action="store_true")
    args = ap.parse_args()

    dev = Device(args.adb, args.serial)
    max_wait = args.wait_minutes * 60
    os.makedirs(args.stage, exist_ok=True)

    if not wait_for_device(dev, max_wait):
        sys.exit(f"device {args.serial} did not appear within {args.wait_minutes} min")
    rows, expected = enumerate_rows(dev)
    log(f"provider reports {expected} thumbnail rows, parsed {len(rows)}")
    if len(rows) != expected or not rows:
        sys.exit("row count mismatch: refusing to continue (output truncated?)")
    if args.limit:
        rows = rows[:args.limit]
    total = len(rows)

    todo = [r for r in rows if not staged_ok(os.path.join(args.stage, os.path.basename(r[1])))]
    already = total - len(todo)
    log(f"{already} already staged and valid, {len(todo)} to pull ({args.jobs} parallel sessions, batches of {args.batch})")

    for rnd in range(1, 5):
        if not todo:
            break
        if rnd > 1:
            log(f"retry round {rnd - 1}: {len(todo)} missing")
        done = run_pass(dev, todo, args.stage, args.jobs, args.batch if rnd == 1 else 20, total, already, max_wait)
        already += len(done)
        todo = [r for r in todo if r[0] not in done]
        if rnd > 1 and not done:
            break

    names = {os.path.basename(p) for _, p, _ in rows}
    have = {n for n in names if os.path.exists(os.path.join(args.stage, n))}
    failed = [r for r in rows if os.path.basename(r[1]) not in have]
    log(f"pulled {len(have)}/{total}; failed {len(failed)}")
    for i, p, v in failed[:20]:
        log(f"  FAILED thumb _id={i} {os.path.basename(p)} (video_id={v})")

    complete = not failed
    manifest = os.path.join(args.out_dir, args.prefix + (".manifest.csv" if complete else ".manifest.partial.csv"))
    with open(manifest, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["thumb_id", "video_id", "name", "bytes", "sha256"])
        for i, p, v in rows:
            name = os.path.basename(p)
            if name in have:
                with open(os.path.join(args.stage, name), "rb") as fh:
                    blob = fh.read()
                w.writerow([i, v, name, len(blob), hashlib.sha256(blob).hexdigest()])
    log(f"manifest: {manifest}")

    if args.compare_db:
        con = sqlite3.connect(f"file:{args.compare_db}?mode=ro&immutable=1", uri=True)
        wanted = {os.path.basename(r[0]) for r in con.execute("SELECT _data FROM videothumbnails WHERE _data IS NOT NULL")}
        gone = wanted - names
        not_pulled = (wanted & names) - have
        log(f"export DB references {len(wanted)} thumbnail files: {len(wanted & have)} are in the pulled set, "
            f"{len(not_pulled)} exist on the device but were not pulled, {len(gone)} are no longer on the device")

    if not args.no_tar and complete:
        tar_path = os.path.join(args.out_dir, args.prefix + ".tar")
        part = tar_path + ".part"
        with tarfile.open(part, "w") as tf:
            d = tarfile.TarInfo("app_image_thumbs")
            d.type, d.mode, d.mtime = tarfile.DIRTYPE, 0o771, int(time.time())
            tf.addfile(d)
            for name in sorted(names):
                path = os.path.join(args.stage, name)
                ti = tf.gettarinfo(path, arcname=f"app_image_thumbs/{name}")
                ti.uid = ti.gid = 0
                ti.uname = ti.gname = ""
                ti.mode = 0o600
                with open(path, "rb") as fh:
                    tf.addfile(ti, fh)
        os.replace(part, tar_path)
        with tarfile.open(tar_path) as tf:
            members = [m for m in tf.getmembers() if m.isfile()]
        ok = len(members) == len(names) and all(
            os.path.getsize(os.path.join(args.stage, os.path.basename(m.name))) == m.size for m in members)
        log(f"tar: {tar_path} ({os.path.getsize(tar_path) / 1e6:.1f} MB, {len(members)} files) verification: {'OK' if ok else 'MISMATCH'}")
    sys.exit(0 if complete else 2)


if __name__ == "__main__":
    main()
