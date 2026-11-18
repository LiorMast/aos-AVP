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
THUMBS_DIR=app_image_thumbs

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
BACKUP_DIR=${NOVA_BACKUP_DIR:-$(dirname -- "$ROOT")/nova-backups}

# install=default: install when a device answers over adb (--install insists, --no-install skips)
build_type=debug flavor=noamazon universal=1 lint=1 clean=0 sync=0 install=default downgrade=0
action=build restore_file= thumbs=auto
# the same build machine as vlc-android's build-apk.sh unless NOVA_BUILD_HOST says otherwise
build_host=${NOVA_BUILD_HOST-${VLC_BUILD_HOST:-}}
gradle_args=()
# core.mk's native build knobs, handed on to remote builds
NATIVE_ENV=(BUILD NDK_CPU_ARM_NEON NDK_CPU_X86 NDK_CPU_X86_64 MAKE_JOBS VERBOSE NDK_DEBUG ASAN)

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
  5. ./build-apk.sh (builds and installs), then ./build-apk.sh --restore <the saved .zip>
  6. In your build: Settings > Posters & info > Import media library + credentials + shortcuts.
Settings are not part of Nova's export: set them again once (and log in to Trakt again).
EOF
}

usage() {
  cat <<EOF
Usage:
  ./build-apk.sh [options] [-- gradle args]   build Nova (debug, one universal APK by default)
                                               and install it on the connected device
  ./build-apk.sh --backup [--thumbs|--no-thumbs]   copy Nova's data from the device to this PC
  ./build-apk.sh --restore FILE                put a backup back (.zip export, .tar snapshot
                                               or .tar thumbnails)

Build options:
  --release       release build (minified) instead of debug
  --universal     a single APK for all ABIs (the default)
  --per-abi       one APK per ABI instead
  --flavor NAME   noamazon (default), amazon or manageexternalstorage
  --no-lint       skip the lint pass that runs before assemble
  --clean         clean first (also wipes native objects: full native rebuild)
  --sync          fetch the submodules and fast-forward them to their default.xml branch
  --install       install the APK matching the connected device (adb install -r); the default,
                  but without this flag a build with no device reachable only warns
  --no-install    only build: leave the APKs in out/
  --downgrade     with the install: allow a lower versionCode (adb install -r -d, debug builds only)
  --remote HOST   build on another Linux machine over ssh (default: \$NOVA_BUILD_HOST, else
                  \$VLC_BUILD_HOST${build_host:+, now $build_host}) and copy the APKs back;
                  --sync and --install still act on this checkout and the device attached here
  --local         build here even when a build host is set

The first build installs the Android SDK/NDK, clones the sources listed in default.xml and
creates your signing key. APKs are copied to out/.

Remote builds sync this workspace (submodules and their .git included, gitignored files such
as build outputs left out) to HOST:\$NOVA_REMOTE_DIR with rsync and run this script there, so
HOST needs key-based ssh login, rsync, git, make, python3, curl, unzip and a JDK 17+ (e.g.
sudo apt install rsync git make python3 curl unzip openjdk-17-jdk-headless); the script
installs the Android SDK and NDK there itself. The native knobs of core.mk (BUILD,
NDK_CPU_*, MAKE_JOBS, ...) are passed on. Signing keys travel both ways through
$BACKUP_DIR/signing, so remote builds install over local ones.

Backups go to $BACKUP_DIR
  --backup saves Nova's own export (Settings > Posters & info > Export ...) when it is on
  the device, plus a snapshot of the database and settings when a debug build is installed.
  Nova's export leaves out the generated thumbnails ($THUMBS_DIR, which an imported database
  expects to find, or those videos show no thumbnail). They are saved as nova-thumbs_*.tar:
  automatically from a debug build (seconds); from a release build only with --thumbs, which
  reads them through Nova's content provider (no root, but about 40 minutes for 10,000 files;
  rerun to resume after an interruption, needs python3-pil). --no-thumbs skips them.
  Restoring a thumbnails .tar needs a debug build; import the matching Nova export first.
  --install snapshots an installed debug build first (the last $AUTO_SNAPSHOTS_KEPT are kept in auto/).
  Backups contain your network share credentials: keep them private.

Environment:
  ANDROID_SDK_ROOT, ANDROID_HOME  Android SDK (default ~/Android/Sdk)
  JAVA_HOME                       JDK 17+ (default: found in /usr/lib/jvm)
  NOVA_SIGNING_PROPS              signing settings (default ~/.android/nova-keystore.properties)
  NOVA_BACKUP_DIR                 backup directory
  NOVA_BUILD_HOST                 [user@]host to build on (unset: VLC_BUILD_HOST; empty: build here)
  NOVA_REMOTE_DIR                 workspace on the build host, relative to its home
                                  (default aos-AVP)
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
  local keystore=$HOME/.android/nova-release.jks saved=$BACKUP_DIR/signing
  if [[ ! -f $props && ! -e $keystore && -f $saved/nova-release.jks && -f $saved/nova-keystore.properties ]]; then
    mkdir -p "$(dirname -- "$keystore")" "$(dirname -- "$props")"
    cp "$saved/nova-release.jks" "$keystore"
    # storeFile is an absolute path, which differs when the key comes from another machine
    (umask 077 && sed "s|^storeFile=.*|storeFile=$keystore|" "$saved/nova-keystore.properties" >"$props")
    info "Restored your signing key $keystore and $props from $saved"
  fi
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
    mkdir -p "$saved"
    cp "$keystore" "$saved/"
    cp "$props" "$saved/nova-keystore.properties"
    warn "keep $keystore and $props (copies are in $saved):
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
  list_apks
}

list_apks() {
  local apk where=$ROOT/out
  if command -v wslpath >/dev/null; then where+=" ($(wslpath -w "$ROOT/out"))"; fi
  info "APKs in $where:"
  for apk in out/*.apk; do
    printf '  %6s  %s\n' "$(du -h "$apk" | cut -f1)" "${apk#out/}"
  done
}

# --- remote build ------------------------------------------------------------------

# A copy of this machine's signing key in the backup dir, for the build host to restore
stage_signing_key() {
  local props=${NOVA_SIGNING_PROPS:-$HOME/.android/nova-keystore.properties} saved=$BACKUP_DIR/signing
  local store_file
  [[ -f $props ]] || return 0
  store_file=$(sed -n 's/^storeFile=//p' "$props")
  [[ -f $store_file ]] || return 0
  mkdir -p "$saved"
  if [[ ! -f $saved/nova-release.jks ]]; then
    cp "$store_file" "$saved/nova-release.jks"
    (umask 077 && cp "$props" "$saved/nova-keystore.properties")
  elif ! cmp -s "$store_file" "$saved/nova-release.jks"; then
    warn "$store_file differs from the copy in $saved, which the build host gets:
  its APKs will not install over builds signed with $store_file"
  fi
}

# Files git tracks although a .gitignore matches them (MediaLib/proguard-project.txt), as
# rsync patterns
tracked_ignored() {
  git ls-files -ci --exclude-standard | sed 's|^|/|'
  git submodule foreach -q --recursive 'git ls-files -ci --exclude-standard | sed "s|^|/$displaypath/|"'
}

# Sync the workspace to the build host, run this script there and bring the APKs back.
# Gitignored files (build outputs, native objects, local.properties, keystore.properties)
# stay out; .git does not, since the script there finds its sources through it.
remote_build() {
  local rdir=${NOVA_REMOTE_DIR:-aos-AVP} rbackup tool cmd var
  local -a ssh_cmd forward=() env_vars=() tty=() filters
  rbackup=$(dirname -- "$rdir")/nova-backups
  for tool in ssh rsync; do
    command -v "$tool" >/dev/null || die "$tool not found, install it with: sudo apt install ${tool/ssh/openssh-client}"
  done
  mkdir -p -m 700 "$HOME/.ssh"
  # one ssh connection for all the steps below
  ssh_cmd=(ssh -o ControlMaster=auto -o "ControlPath=$HOME/.ssh/nova-build-%C" -o ControlPersist=120)
  # sentry.properties is gitignored but -PbugReport needs it
  filters=(--include=/Video/sentry.properties --filter=':- .gitignore' --exclude=/out/ --exclude=.idea/)

  local probe arch missing
  probe=$("${ssh_cmd[@]}" "$build_host" "uname -m; for t in rsync git make python3 curl unzip javac; do
      command -v \$t >/dev/null || printf '%s ' \$t; done; echo
    mkdir -p $(printf %q "$rdir") $(printf %q "$rbackup/signing") && chmod 700 $(printf %q "$rbackup/signing")")
  arch=$(sed -n 1p <<<"$probe")
  missing=$(sed -n 2p <<<"$probe")
  # Google ships the Linux SDK tools (aapt2, the NDK) for x86_64 only
  [[ $arch == x86_64 ]] || die "$build_host is an $arch machine, but Android's Linux build tools
  (aapt2, the NDK) only exist for x86_64: build on an x86_64 machine instead"
  [[ -z $missing ]] || die "$build_host lacks: $missing
  Install them there with: sudo apt install rsync git make python3 curl unzip openjdk-17-jdk-headless"

  # this checkout is the one to build: clone what is missing (and --sync) here first
  sync_sources
  stage_signing_key
  info "Syncing the sources to $build_host:$rdir"
  rsync -rlpt --delete -e "${ssh_cmd[*]}" --include-from=<(tracked_ignored) "${filters[@]}" \
    "$ROOT/" "$build_host:$rdir/"
  if [[ -d $BACKUP_DIR/signing ]]; then
    rsync -rt --ignore-existing --chmod=D700,F600 -e "${ssh_cmd[*]}" \
      "$BACKUP_DIR/signing/" "$build_host:$rbackup/signing/"
  fi

  if [[ $build_type == release ]]; then forward+=(--release); fi
  if ((!universal)); then forward+=(--per-abi); fi
  # the APK is installed from here once copied back: the build host has no device
  forward+=(--no-install)
  if ((!lint)); then forward+=(--no-lint); fi
  if ((clean)); then forward+=(--clean); fi
  forward+=(--flavor "$flavor")
  if ((${#gradle_args[@]})); then forward+=(-- "${gradle_args[@]}"); fi
  for var in "${NATIVE_ENV[@]}"; do
    if [[ -n ${!var+set} ]]; then env_vars+=("$var=${!var}"); fi
  done
  cmd="cd $(printf %q "$rdir") && NOVA_BUILD_HOST= "
  if ((${#env_vars[@]})); then cmd+="$(printf '%q ' "${env_vars[@]}")"; fi
  cmd+="./build-apk.sh $(printf '%q ' "${forward[@]}")"
  if [[ -t 0 && -t 1 ]]; then tty=(-t); fi
  info "Building on $build_host"
  "${ssh_cmd[@]}" "${tty[@]}" "$build_host" "$cmd"

  # a key the build host created comes back, for local builds to restore
  mkdir -p "$BACKUP_DIR/signing" out
  rsync -rt --ignore-existing --chmod=D700,F600 -e "${ssh_cmd[*]}" \
    "$build_host:$rbackup/signing/" "$BACKUP_DIR/signing/"
  rsync -rt --delete -e "${ssh_cmd[*]}" "$build_host:$rdir/out/" "$ROOT/out/"
  list_apks
}

# --- device ------------------------------------------------------------------------

find_adb() {
  if [[ -z ${ADB:-} ]]; then
    ADB=adb
    command -v adb >/dev/null || ADB=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Android/Sdk}}/platform-tools/adb
  fi
}

setup_adb() {
  find_adb
  command -v "$ADB" >/dev/null || die "adb not found: install it (sudo apt install adb) or set ADB"
  local state
  if ! state=$("$ADB" get-state 2>&1); then
    die "no device reachable over adb: $state
  Wireless debugging: enable it on the phone, then adb pair <ip:port> and adb connect <ip:port>.
  USB: attach the phone to WSL with usbipd-win, or use Windows' adb: ADB=adb.exe ./build-apk.sh ..."
  fi
}

# install=default becomes 1 when a device answers over adb, else 0 with a warning
want_device() {
  [[ $install == default ]] || return 0
  install=1
  find_adb
  if ! command -v "$ADB" >/dev/null || ! "$ADB" get-state >/dev/null 2>&1; then
    warn "no device reachable over adb: the APK will only be built (--install to insist, --no-install to skip this check)"
    install=0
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

# The generated thumbnails that media.db points at. Nova's export leaves them out, so an
# imported database would show those videos without a thumbnail (it does not regenerate them).
count_jpegs() { grep -c '\.jpg$' <<<"$1" || true; }

device_thumb_count() {
  "$ADB" shell "run-as $APP_ID sh -c 'ls $THUMBS_DIR 2>/dev/null | wc -l'" 2>/dev/null | tr -d '[:space:]' || true
}

# Debug builds: run-as can tar the app's private folder directly.
thumbs_from_run_as() {
  local version file listing count on_device
  version=$(app_version)
  file=$BACKUP_DIR/nova-thumbs_$(date +%Y%m%d-%H%M%S)_${version:-unknown}.tar
  "$ADB" shell am force-stop "$APP_ID"
  if ! "$ADB" exec-out "run-as $APP_ID tar -cf - $THUMBS_DIR" >"$file.part" 2>/dev/null; then
    rm -f "$file.part"
    warn "could not read $THUMBS_DIR from the device"
    return 1
  fi
  listing=$(tar -tf "$file.part" 2>/dev/null) || true
  count=$(count_jpegs "$listing")
  if ((count == 0)); then
    rm -f "$file.part"
    info "No generated thumbnails on the device ($THUMBS_DIR is empty)"
    return 1
  fi
  on_device=$(device_thumb_count)
  mv -f "$file.part" "$file"
  info "Saved $count thumbnails as $file ($(du -h "$file" | cut -f1))"
  if [[ $on_device =~ ^[0-9]+$ ]] && ((count < on_device)); then
    warn "the device holds $on_device thumbnails but only $count were archived: rerun --backup"
  fi
}

# Release builds refuse run-as, but Nova's exported content provider serves every thumbnail
# file to adb, so no root is needed. About 4 files/s: resumable, the stage outlives a reboot.
thumbs_from_provider() {
  local puller=$ROOT/pull_thumbs.py serial version prefix work
  [[ -f $puller ]] || die "$puller is missing"
  python3 -I -c 'import PIL.Image' 2>/dev/null || die "pull_thumbs.py needs Pillow: sudo apt install python3-pil"
  serial=$("$ADB" get-serialno | tr -d '\r')
  version=$(app_version)
  prefix=nova-thumbs_$(date +%Y%m%d-%H%M%S)_${version:-unknown}
  work=${XDG_CACHE_HOME:-$HOME/.cache}/nova-thumbs-stage/$serial
  mkdir -p "$work/out"
  info "Reading thumbnails through Nova's content provider (about 40 minutes for 10,000; rerun to resume)"
  if ! python3 -I "$puller" --adb "$ADB" --serial "$serial" --stage "$work/files" \
    --out-dir "$work/out" --prefix "$prefix"; then
    warn "not every thumbnail was read: rerun ./build-apk.sh --backup --thumbs to resume (progress is kept in $work)"
    return 1
  fi
  mv -f "$work/out/$prefix.tar" "$work/out/$prefix.manifest.csv" "$BACKUP_DIR/"
  rm -rf "$work"
  info "Saved $BACKUP_DIR/$prefix.tar ($(du -h "$BACKUP_DIR/$prefix.tar" | cut -f1))"
}

backup_thumbs() {
  [[ $thumbs != no ]] || return 1
  installed_app || return 1
  if app_debuggable; then
    thumbs_from_run_as
  elif [[ $thumbs == force ]]; then
    thumbs_from_provider
  else
    echo "Thumbnails ($THUMBS_DIR) are not in Nova's export, and this release build refuses run-as."
    echo "Pass --thumbs to read them through Nova's content provider (about 40 minutes for 10,000 files)."
    return 1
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
  if backup_thumbs; then saved=1; fi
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

# A snapshot (databases + settings) and a thumbnails archive are both .tar files
tar_kind() {
  local listing
  listing=$(tar -tf "$1" 2>/dev/null) || die "$1 is not a tar archive"
  if [[ $'\n'$listing$'\n' == *$'\ndatabases/media.db\n'* ]]; then
    echo snapshot
  elif grep -qE "^$THUMBS_DIR/.+\.jpg\$" <<<"$listing"; then
    echo thumbs
  else
    die "$1 is neither a Nova snapshot nor a thumbnails archive"
  fi
}

# Merges into the existing folder: thumbnails of videos scanned since the backup stay.
restore_thumbs() {
  local file=$1 expected have tmp=/data/local/tmp/nova-thumbs.tar
  expected=$(count_jpegs "$(tar -tf "$file")")
  installed_app || die "Nova is not installed on the device"
  app_debuggable || die "the installed Nova is not a debug build, so thumbnails cannot be restored
  into it (run-as is refused): install your own build first (--install)"
  "$ADB" push "$(host_path "$file")" "$tmp" >/dev/null
  "$ADB" shell am force-stop "$APP_ID"
  if ! "$ADB" shell "cat $tmp | run-as $APP_ID tar -xf -"; then
    "$ADB" shell rm -f "$tmp"
    die "restoring $file failed"
  fi
  "$ADB" shell rm -f "$tmp"
  have=$(device_thumb_count)
  info "Restored $expected thumbnails from $(basename -- "$file"); the device now holds ${have:-?}"
  if [[ $have =~ ^[0-9]+$ ]] && ((have < expected)); then
    warn "fewer thumbnails on the device ($have) than in the archive ($expected)"
  fi
  echo "The imported database must be the matching one: import the Nova export taken with these thumbnails"
  echo "(Settings > Posters & info > Import ...), otherwise Nova will not use them."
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
  local -a flags=(-r)
  ((downgrade)) && flags+=(-d)
  if log=$("$ADB" install "${flags[@]}" "$(host_path "$ROOT/$apk")" 2>&1); then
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
      echo "The installed Nova has a higher versionCode. Universal builds (the default) use a fixed versionCode"
      echo "that is higher than the date-based one of --per-abi builds, so stick to one kind; a debug build can"
      echo "be downgraded with: ./build-apk.sh --downgrade"
      ;;
  esac
  exit 1
}

# --- main --------------------------------------------------------------------------

while (($#)); do
  case $1 in
    --release) build_type=release ;;
    --universal) universal=1 ;;
    --per-abi) universal=0 ;;
    --flavor)
      (($# > 1)) || die "--flavor needs a value"
      flavor=$2
      shift
      ;;
    --no-lint) lint=0 ;;
    --clean) clean=1 ;;
    --sync) sync=1 ;;
    --install) install=1 ;;
    --no-install) install=0 ;;
    --downgrade) downgrade=1 ;;
    --remote)
      (($# > 1)) || die "--remote needs a host"
      build_host=$2
      shift
      ;;
    --local) build_host= ;;
    --backup) action=backup ;;
    --thumbs) thumbs=force ;;
    --no-thumbs) thumbs=no ;;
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
      *.tar)
        kind=$(tar_kind "$restore_file")
        "restore_$kind" "$restore_file"
        ;;
      *) die "expected a Nova export (.zip), a snapshot or a thumbnails archive (.tar): $restore_file" ;;
    esac
    ;;
  build)
    want_device
    if [[ -n $build_host ]]; then
      if ((install)); then setup_adb; fi
      remote_build
      if ((install)); then install_apk; fi
      exit 0
    fi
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
