#!/bin/bash
#
# Build the Nova Video Player APK from this aos-AVP workspace, install it with adb and
# back up / restore Nova's data on the device. Run ./build-apk.sh --help for details.

set -euo pipefail
shopt -s nullglob

# toolchain pins, in line with docker/Dockerfile
CMDLINE_TOOLS_BUILD=13114758
NDK_VERSION=29.0.14206865
CMAKE_VERSION=3.22.1

APP_ID=org.courville.nova
DEVICE_EXPORT=/sdcard/Android/data/$APP_ID/files/backup.zip
AUTO_SNAPSHOTS_KEPT=10

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
BACKUP_DIR=${NOVA_BACKUP_DIR:-$(dirname -- "$ROOT")/nova-backups}

build_type=debug flavor=noamazon universal=0 lint=1 clean=0 sync=0 install=0
action=build restore_file=
gradle_args=()

if [[ -t 1 ]]; then
  bold=$'\e[1m' yellow=$'\e[1;33m' red=$'\e[1;31m' reset=$'\e[0m'
else
  bold='' yellow='' red='' reset=''
fi
info() { echo "${bold}==> $*${reset}"; }
warn() { echo "${yellow}warning:${reset} $*" >&2; }
die() { echo "${red}error:${reset} $*" >&2; exit 1; }

migration_recipe() {
  cat <<EOF
Moving from the official Nova (Play Store, F-Droid or GitHub) to your build needs an
uninstall, because the two are signed with different keys. To keep your library:
  1. Update the official app (an in-place update keeps your data). The Play Store can lag
     behind your build's database version; GitHub releases share the Play Store's signing
     key, so they install over it: https://github.com/nova-video-player/aos-AVP/releases
  2. In it: Settings > Posters & info > Export media library + credentials + shortcuts.
  3. ./build-apk.sh --backup           copies that export to this PC, checks its DB version
  4. adb uninstall $APP_ID  removes the official app and its data
  5. ./build-apk.sh --install, then ./build-apk.sh --restore <the saved .zip>
  6. In your build: Settings > Posters & info > Import media library + credentials + shortcuts.
Settings are not part of Nova's export: set them again once (and log in to Trakt again).
EOF
}

usage() {
  cat <<EOF
Usage:
  ./build-apk.sh [options] [-- gradle args]   build Nova (debug, one APK per ABI by default)
  ./build-apk.sh --backup                      copy Nova's data from the device to this PC
  ./build-apk.sh --restore FILE                put a backup back (.zip export or .tar snapshot)

Build options:
  --release       release build (minified) instead of debug
  --universal     a single APK for all ABIs
  --flavor NAME   noamazon (default), amazon or manageexternalstorage
  --no-lint       skip the lint pass that runs before assemble
  --clean         clean first (also wipes native objects: full native rebuild)
  --sync          fetch the submodules and fast-forward them to their default.xml branch
  --install       install the APK matching the connected device (adb install -r)

The first build installs the Android SDK/NDK, clones the sources listed in default.xml and
creates your signing key. APKs are copied to out/.

Backups go to $BACKUP_DIR
  --backup saves Nova's own export (Settings > Posters & info > Export ...) when it is on
  the device, plus a snapshot of the database and settings when a debug build is installed.
  --install snapshots an installed debug build first (the last $AUTO_SNAPSHOTS_KEPT are kept in auto/).
  Backups contain your network share credentials: keep them private.

Environment:
  ANDROID_SDK_ROOT, ANDROID_HOME  Android SDK (default ~/Android/Sdk)
  JAVA_HOME                       JDK 17+ (default: found in /usr/lib/jvm)
  NOVA_SIGNING_PROPS              signing settings (default ~/.android/nova-keystore.properties)
  NOVA_BACKUP_DIR                 backup directory
  ADB, ANDROID_SERIAL             adb to use (ADB=adb.exe uses Windows' adb) and device

$(migration_recipe)
EOF
}

# --- build environment -------------------------------------------------------------

check_build_host() {
  if [[ $ROOT =~ [[:space:]] ]]; then
    die "this checkout's path contains spaces: $ROOT
  The Android NDK and core.mk cannot build there: clone the repo to a path without spaces."
  fi
  [[ $ROOT != /mnt/[a-z]/* ]] || warn "the checkout is on a Windows drive: builds through WSL's 9p mount are slow"
  local tool missing=()
  for tool in git make python3 curl unzip; do
    command -v "$tool" >/dev/null || missing+=("$tool")
  done
  ((${#missing[@]} == 0)) || die "missing tools, install them with: sudo apt install ${missing[*]}"
}

setup_java() {
  local jdk version
  for jdk in ${JAVA_HOME:+"$JAVA_HOME"} /usr/lib/jvm/java-17-* /usr/lib/jvm/java-2[0-9]-*; do
    [[ -x $jdk/bin/javac ]] || continue
    version=$("$jdk/bin/javac" -version 2>&1 | sed -nE 's/^javac ([0-9]+).*/\1/p')
    if [[ $version =~ ^[0-9]+$ ]] && ((version >= 17)); then
      export JAVA_HOME=$jdk PATH=$jdk/bin:$PATH
      return
    fi
  done
  die "no JDK 17+ found, install one with: sudo apt install openjdk-17-jdk-headless"
}

setup_sdk() {
  SDK=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Android/Sdk}}
  [[ ! $SDK =~ [[:space:]] ]] || die "the Android SDK path contains spaces: $SDK"
  local sdkmanager=$SDK/cmdline-tools/latest/bin/sdkmanager
  if [[ ! -x $sdkmanager ]]; then
    info "Installing the Android command-line tools in $SDK"
    local tmp
    tmp=$(mktemp -d)
    curl -fL --progress-bar -o "$tmp/tools.zip" \
      "https://dl.google.com/android/repository/commandlinetools-linux-${CMDLINE_TOOLS_BUILD}_latest.zip"
    unzip -q "$tmp/tools.zip" -d "$tmp"
    mkdir -p "$SDK/cmdline-tools"
    rm -rf "$SDK/cmdline-tools/latest"
    mv "$tmp/cmdline-tools" "$SDK/cmdline-tools/latest"
    rm -rf "$tmp"
  fi
  local packages=()
  [[ -d $SDK/platform-tools ]] || packages+=(platform-tools)
  [[ -d $SDK/ndk/$NDK_VERSION ]] || packages+=("ndk;$NDK_VERSION")
  [[ -d $SDK/cmake/$CMAKE_VERSION ]] || packages+=("cmake;$CMAKE_VERSION")
  if ((${#packages[@]})); then
    info "Installing Android SDK packages: ${packages[*]}"
    { yes || true; } | "$sdkmanager" --sdk_root="$SDK" --licenses >/dev/null
    "$sdkmanager" --sdk_root="$SDK" "${packages[@]}"
  fi
  # core.mk takes the SDK from ANDROID_SDK_ROOT, Gradle from ANDROID_HOME
  export ANDROID_HOME=$SDK ANDROID_SDK_ROOT=$SDK
}

# --- sources -----------------------------------------------------------------------

# "path<TAB>name<TAB>revision" for every project of default.xml except AVP itself
manifest_projects() {
  python3 -I - default.xml <<'EOF'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
default = root.find("default")
default_revision = default.get("revision", "master") if default is not None else "master"
for project in root.iter("project"):
    path = project.get("path", project.get("name"))
    if path != "AVP":
        print(path, project.get("name"), project.get("revision", default_revision), sep="\t")
EOF
}

upstream_base() {
  local url
  url=$(git remote get-url upstream 2>/dev/null) || url=https://github.com/nova-video-player/aos-AVP.git
  echo "${url%/*}"
}

# --sync: fast-forward a checkout that sits, clean, on its manifest branch
update_checkout() {
  local path=$1 rev=$2 branch before
  git -C "$path" fetch -q origin
  branch=$(git -C "$path" symbolic-ref -q --short HEAD) || branch=
  before=$(git -C "$path" rev-parse HEAD)
  if [[ $branch != "$rev" ]]; then
    warn "$path is on '${branch:-a detached HEAD}' but default.xml wants '$rev': left as is"
  elif [[ -n $(git -C "$path" status --porcelain --untracked-files=no) ]]; then
    warn "$path has uncommitted changes: left as is"
  elif ! git -C "$path" merge -q --ff-only "origin/$rev" 2>/dev/null; then
    warn "$path has commits that are not in origin/$rev: left as is (rebase it yourself)"
  elif [[ $(git -C "$path" rev-parse HEAD) != "$before" ]]; then
    info "$path: updated to $(git -C "$path" log -1 --format='%h %s')"
  fi
}

# Clones what default.xml lists (the branches upstream builds) on first use. The
# submodule URLs and branches are set in .git/config only, so .gitmodules stays as
# upstream has it.
sync_sources() {
  local projects base key path name rev submodule i
  local -A submodule_of=()
  local -a new_paths=() new_revs=()
  projects=$(manifest_projects)
  base=$(upstream_base)
  while read -r key path; do
    name=${key#submodule.}
    submodule_of[$path]=${name%.path}
  done < <(git config -f .gitmodules --get-regexp '^submodule\..*\.path$')

  while IFS=$'\t' read -r path name rev; do
    if [[ -e $path/.git ]]; then
      ((!sync)) || update_checkout "$path" "$rev" </dev/null
      continue
    fi
    submodule=${submodule_of[$path]:-}
    if [[ -z $submodule ]]; then
      warn "$path is in default.xml but not in .gitmodules, cloning it directly"
      git clone -b "$rev" "$base/$name.git" "$path" </dev/null
      continue
    fi
    git config "submodule.$submodule.url" >/dev/null || git config "submodule.$submodule.url" "$base/$name.git"
    git config "submodule.$submodule.branch" "$rev"
    new_paths+=("$path")
    new_revs+=("$rev")
  done <<<"$projects"

  if ((${#new_paths[@]})); then
    info "Cloning ${#new_paths[@]} source repositories"
    git submodule update --init --remote --jobs 4 -- "${new_paths[@]}"
    for i in "${!new_paths[@]}"; do
      git -C "${new_paths[i]}" checkout -q -B "${new_revs[i]}" --track "origin/${new_revs[i]}"
    done
  fi
}

# --- signing -----------------------------------------------------------------------

setup_signing() {
  local props=${NOVA_SIGNING_PROPS:-$HOME/.android/nova-keystore.properties}
  local keystore=$HOME/.android/nova-release.jks
  if [[ ! -f $props ]]; then
    [[ ! -e $keystore ]] || die "$keystore exists but its settings file $props is missing.
  Restore it (or point NOVA_SIGNING_PROPS at it); an existing key is never overwritten."
    info "Creating your signing key $keystore"
    local password
    password=$(python3 -I -c 'import secrets; print(secrets.token_hex(16))')
    mkdir -p "$(dirname -- "$keystore")" "$(dirname -- "$props")"
    NOVA_KEYSTORE_PASSWORD=$password keytool -genkeypair -noprompt -keystore "$keystore" \
      -storetype PKCS12 -alias nova -keyalg RSA -keysize 4096 -validity 10000 \
      -dname "CN=Nova Video Player personal build" \
      -storepass:env NOVA_KEYSTORE_PASSWORD -keypass:env NOVA_KEYSTORE_PASSWORD
    (
      umask 077
      printf 'storeFile=%s\nstorePassword=%s\nkeyAlias=nova\nkeyPassword=%s\n' \
        "$keystore" "$password" "$password" >"$props"
    )
    mkdir -p "$BACKUP_DIR/signing"
    cp "$keystore" "$props" "$BACKUP_DIR/signing/"
    warn "keep $keystore and $props (copies are in $BACKUP_DIR/signing):
  without them, new builds cannot update the installed app."
  fi
  # Video/build.gradle signs debug and release builds with this file; Video ignores it in git
  cmp -s "$props" Video/keystore.properties || cp "$props" Video/keystore.properties
}

# --- build -------------------------------------------------------------------------

build_apks() {
  local variant=${flavor^}${build_type^}
  local outputs=Video/build/outputs/apk/$flavor/$build_type
  local args=() apks apk
  if ((clean)); then args+=(clean); fi
  args+=("assemble$variant")
  if ((universal)); then args+=(-Puniversal); fi
  if ((!lint)); then args+=(-x "lint$variant"); fi
  args+=("${gradle_args[@]}")

  rm -rf "$outputs"
  info "Building: ./gradlew ${args[*]}"
  (cd Video && ./gradlew "${args[@]}")

  apks=("$outputs"/*.apk)
  ((${#apks[@]})) || die "the build produced no APK in $outputs"
  mkdir -p out
  rm -f out/*.apk
  cp "${apks[@]}" out/
  local where=$ROOT/out
  if command -v wslpath >/dev/null; then where+=" ($(wslpath -w "$ROOT/out"))"; fi
  info "APKs in $where:"
  for apk in out/*.apk; do
    printf '  %6s  %s\n' "$(du -h "$apk" | cut -f1)" "${apk#out/}"
  done
}

# --- device ------------------------------------------------------------------------

setup_adb() {
  if [[ -z ${ADB:-} ]]; then
    ADB=adb
    command -v adb >/dev/null || ADB=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Android/Sdk}}/platform-tools/adb
  fi
  command -v "$ADB" >/dev/null || die "adb not found: install it (sudo apt install adb) or set ADB"
  local state
  if ! state=$("$ADB" get-state 2>&1); then
    die "no device reachable over adb: $state
  Wireless debugging: enable it on the phone, then adb pair <ip:port> and adb connect <ip:port>.
  USB: attach the phone to WSL with usbipd-win, or use Windows' adb: ADB=adb.exe ./build-apk.sh ..."
  fi
}

# adb.exe (Windows) needs Windows paths for files on this side
host_path() {
  if [[ $ADB == *.exe ]]; then
    echo "$(wslpath -w "$(dirname -- "$1")")\\$(basename -- "$1")"
  else
    echo "$1"
  fi
}

remote_test() { "$ADB" shell "test $1 '$2'" >/dev/null 2>&1; }
installed_app() { [[ -n $("$ADB" shell pm path "$APP_ID" 2>/dev/null) ]]; }
app_debuggable() { "$ADB" shell run-as "$APP_ID" true >/dev/null 2>&1; }

app_version() {
  local dump
  dump=$("$ADB" shell dumpsys package "$APP_ID" 2>/dev/null) || return 0
  sed -nE '/^ *versionName=/{s/^ *versionName=([^[:space:]]+).*/\1/p;q}' <<<"$dump"
}

export_db_version() { { unzip -p "$1" db_version.txt 2>/dev/null || true; } | tr -dc '0-9'; }

workspace_db_version() {
  local helper=MediaLib/src/com/archos/mediaprovider/video/VideoOpenHelper.java
  if [[ -f $helper ]]; then sed -nE 's/.*int DATABASE_VERSION = ([0-9]+);.*/\1/p' "$helper"; fi
}

# Nova's Import refuses an export whose database version differs from the app's
report_db_compat() {
  local current
  current=$(workspace_db_version)
  if [[ -z $1 || -z $current ]]; then
    return 0
  elif [[ $1 == "$current" ]]; then
    info "Database version $1 matches this workspace's build, which can import it"
  else
    warn "database version $1 differs from this workspace's build ($current): Nova's Import refuses it"
  fi
}

# Database and settings of an installed debug build (run-as only works for those).
# Scraped posters and backdrops are left out: Nova downloads them again.
snapshot() {
  local dir=$BACKUP_DIR file listing version old
  [[ ${1:-} != auto ]] || dir=$BACKUP_DIR/auto
  mkdir -p "$dir"
  version=$(app_version)
  file=$dir/nova-snapshot_$(date +%Y%m%d-%H%M%S)_${version:-unknown}.tar
  "$ADB" shell am force-stop "$APP_ID"
  "$ADB" exec-out "run-as $APP_ID sh -c 'tar -cf - \$(ls -d databases shared_prefs 2>/dev/null)'" >"$file"
  listing=$(tar -tf "$file" 2>/dev/null) || true
  if [[ $'\n'$listing$'\n' != *$'\ndatabases/media.db\n'* ]]; then
    rm -f "$file"
    warn "found no Nova database to snapshot"
    return 1
  fi
  info "Saved $file ($(du -h "$file" | cut -f1))"
  if [[ ${1:-} == auto ]]; then
    old=("$dir"/nova-snapshot_*.tar)
    if ((${#old[@]} > AUTO_SNAPSHOTS_KEPT)); then
      rm -f -- "${old[@]:0:${#old[@]}-AUTO_SNAPSHOTS_KEPT}"
    fi
  fi
}

backup_device() {
  local saved=0 mtime stamp version file
  mkdir -p "$BACKUP_DIR"
  if remote_test -f "$DEVICE_EXPORT"; then
    mtime=$("$ADB" shell stat -c %Y "$DEVICE_EXPORT" | tr -d '\r') || true
    [[ $mtime =~ ^[0-9]+$ ]] || mtime=$(date +%s)
    stamp=$(date -d "@$mtime" +%Y%m%d-%H%M%S)
    "$ADB" pull "$DEVICE_EXPORT" "$(host_path "$BACKUP_DIR/.export.zip")" >/dev/null
    version=$(export_db_version "$BACKUP_DIR/.export.zip")
    file=$BACKUP_DIR/nova-export_${stamp}_db${version:-unknown}.zip
    mv -f "$BACKUP_DIR/.export.zip" "$file"
    info "Saved Nova's export from $(date -d "@$mtime" '+%F %R') as $file"
    if (($(date +%s) - mtime > 86400)); then
      warn "that export is more than a day old: tap Export in Nova again for a fresh one, then rerun --backup"
    fi
    report_db_compat "$version"
    saved=1
  fi
  if installed_app && app_debuggable && snapshot; then saved=1; fi
  ((saved)) || die "nothing to back up. In Nova: Settings > Posters & info > Export media library +
  credentials + shortcuts, wait for the confirmation, then run --backup again."
  echo "Backups contain your network share credentials: keep them private."
}

restore_export() {
  local file=$1 version had_dir=1 kept
  version=$(export_db_version "$file")
  [[ -n $version ]] || die "$file is not a Nova export (it has no db_version.txt)"
  report_db_compat "$version"
  installed_app || die "Nova is not installed on the device: install your build first (--install)"
  if remote_test -f "$DEVICE_EXPORT"; then
    mkdir -p "$BACKUP_DIR"
    kept=$BACKUP_DIR/nova-export_$(date +%Y%m%d-%H%M%S)_pre-restore.zip
    "$ADB" pull "$DEVICE_EXPORT" "$(host_path "$kept")" >/dev/null
    info "Saved the export that was on the device as $kept"
  fi
  if ! remote_test -d "$(dirname -- "$DEVICE_EXPORT")"; then
    # Nova creates its folder itself; launching it once is enough
    had_dir=0
    "$ADB" shell monkey -p "$APP_ID" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
    sleep 5
  fi
  "$ADB" push "$(host_path "$file")" "$DEVICE_EXPORT" >/dev/null
  info "Copied $(basename -- "$file") to the device"
  echo "Now in Nova: Settings > Posters & info > Import media library + credentials + shortcuts > OK."
  if ((!had_dir)); then
    echo "If Nova says it found no backup, open that Import entry once, then run --restore again."
  fi
}

restore_snapshot() {
  local file=$1 listing tmp=/data/local/tmp/nova-restore.tar
  listing=$(tar -tf "$file" 2>/dev/null) || die "$file is not a tar archive"
  [[ $'\n'$listing$'\n' == *$'\ndatabases/media.db\n'* ]] || die "$file is not a Nova snapshot"
  installed_app || die "Nova is not installed on the device"
  app_debuggable || die "the installed Nova is not a debug build, so snapshots cannot be restored
  into it: restore a Nova export (.zip) instead"
  info "Snapshotting the current data first"
  snapshot auto || true
  "$ADB" push "$(host_path "$file")" "$tmp" >/dev/null
  "$ADB" shell am force-stop "$APP_ID"
  if ! "$ADB" shell "run-as $APP_ID rm -rf databases shared_prefs && cat $tmp | run-as $APP_ID tar -xf -"; then
    "$ADB" shell rm -f "$tmp"
    die "restoring $file failed"
  fi
  "$ADB" shell rm -f "$tmp"
  info "Restored $(basename -- "$file"): start Nova to use it"
}

install_apk() {
  local apks=(out/*.apk) apk='' abis abi log
  local -a matches
  if ((${#apks[@]} == 1)); then
    apk=${apks[0]}
  else
    abis=$("$ADB" shell getprop ro.product.cpu.abilist | tr -d '\r')
    for abi in ${abis//,/ }; do
      matches=(out/*-"$abi"-"$build_type".apk)
      if ((${#matches[@]})); then
        apk=${matches[0]}
        break
      fi
    done
    [[ -n $apk ]] || die "no APK in out/ fits the device (ABIs: $abis)"
  fi
  if installed_app; then
    if app_debuggable; then
      info "Snapshotting the installed debug build's data first"
      snapshot auto || true
    else
      echo "The installed Nova is not a debug build, so it cannot be snapshotted from here."
      echo "For an extra copy of its data: Export in Nova, then ./build-apk.sh --backup."
    fi
  fi
  info "Installing $(basename -- "$apk")"
  if log=$("$ADB" install -r "$(host_path "$ROOT/$apk")" 2>&1); then
    echo "$log" | tail -n 1
    return
  fi
  echo "$log" >&2
  case $log in
    *INSTALL_FAILED_UPDATE_INCOMPATIBLE*)
      echo
      migration_recipe
      ;;
    *INSTALL_FAILED_VERSION_DOWNGRADE*)
      echo
      echo "The installed Nova has a higher versionCode. Universal builds use a fixed versionCode that is"
      echo "higher than the date-based one of per-ABI builds, so stick to one kind; a debug build can be"
      echo "downgraded with: adb install -r -d <apk>"
      ;;
  esac
  exit 1
}

# --- main --------------------------------------------------------------------------

while (($#)); do
  case $1 in
    --release) build_type=release ;;
    --universal) universal=1 ;;
    --flavor)
      (($# > 1)) || die "--flavor needs a value"
      flavor=$2
      shift
      ;;
    --no-lint) lint=0 ;;
    --clean) clean=1 ;;
    --sync) sync=1 ;;
    --install) install=1 ;;
    --backup) action=backup ;;
    --restore)
      (($# > 1)) || die "--restore needs a file"
      action=restore
      restore_file=$(realpath -m -- "$2")
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      gradle_args=("$@")
      break
      ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done
case $flavor in
  noamazon | amazon | manageexternalstorage) ;;
  *) die "unknown flavor: $flavor" ;;
esac

[[ -f $ROOT/core.mk && -f $ROOT/.gitmodules && -e $ROOT/default.xml ]] || die "$ROOT is not an aos-AVP checkout"
cd "$ROOT"

case $action in
  backup)
    setup_adb
    backup_device
    ;;
  restore)
    [[ -f $restore_file ]] || die "no such file: $restore_file"
    setup_adb
    case $restore_file in
      *.zip) restore_export "$restore_file" ;;
      *.tar) restore_snapshot "$restore_file" ;;
      *) die "expected a Nova export (.zip) or a snapshot (.tar): $restore_file" ;;
    esac
    ;;
  build)
    check_build_host
    if ((install)); then setup_adb; fi
    setup_java
    setup_sdk
    sync_sources
    setup_signing
    build_apks
    if ((install)); then install_apk; fi
    ;;
esac
