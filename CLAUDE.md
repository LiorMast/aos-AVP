# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

`aos-AVP` is the entry-point repo of **Nova Video Player** (Android, app id `org.courville.nova`; a fork of Archos Video Player). It holds almost no app code: only the manifests that pin the other repos, the top-level `Makefile`/`core.mk`, release tooling, the FAQ site, `CHANGELOG.md`, and Docker/F-Droid/fastlane metadata. The app lives in separate git repos checked out underneath it:

- `Video/` (aos-Video): the app module and the **Gradle root project**: UI, player activity/service, preferences.
- `MediaLib/` (aos-MediaLib): Java side of the native player, media database/provider, scraping (TMDb), Trakt, UPnP.
- `FileCoreLibrary/` (aos-FileCoreLibrary): file access over local, `content://`, SMB, SFTP, FTP, WebDAV and zip.
- `native/avos/` (aos-avos): the C playback core (FFmpeg + MediaCodec) and its JNI glue.
- `native/*-android-builder`, `boost`, `libtorrent-android-builder`, `torrentd`, `audiocompress`, `libnativehelper`: native dependency builders and helpers. `native/prebuilt/*` are repos of **committed binaries** (ffmpeg, dav1d, opus, openssl, libmysofa, torrentd), so normal builds need no nasm/meson.

Each of these is an independent git repo under the `nova-video-player` GitHub org. Changing app code means committing inside the relevant repo, not here.

### How the workspace is assembled

- **`repo` tool** with manifest `default.xml` (symlink to `v6_4.xml`), used by the README, `docker/Dockerfile` and CI: `repo init -u https://github.com/nova-video-player/aos-AVP -b nova -m v6_4.xml && repo sync -j4 && repo forall -c 'git checkout -t $REPO_REMOTE/$REPO_RREV'`. The manifest copies `Makefile` to the workspace root and places this repo in `AVP/`.
- **git submodules** (`.gitmodules`): this checkout; `build-apk.sh` clones whatever `default.xml` lists. The tracked self-symlink `AVP -> .` makes the `repo`-layout paths work (native builder scripts do `source ../../AVP/android-setup-light.sh`). Don't remove it.

The **manifest, not `.gitmodules`, is the source of truth for branches**: Video, MediaLib, FileCoreLibrary and native/avos are developed on `v6.4-lint` (`.gitmodules` still names `v6.4` / `ffmpeg_n8_0`). Submodules are deliberately checked out on those branch tips rather than the SHAs recorded here, so `git status` shows them as modified; `git submodule update` would reset them to the recorded SHAs on detached HEADs. Fast-forward them with `./build-apk.sh --sync` instead. Video, MediaLib and FileCoreLibrary still track legacy Eclipse `.project`/`.classpath` files that Java language servers (VS Code's Red Hat Java / Buildship) rewrite on import, also leaving untracked `.gradle/` dirs: don't stage those changes.

## Build

**Toolchain.** JDK 17+ **with `javac`** (a JRE-only default `java` fails with `does not provide the required capabilities: [JAVA_COMPILER]`, so set `JAVA_HOME`); Android SDK with NDK `29.0.14206865` and cmake `3.22.1` (pinned in `docker/Dockerfile` and `build-apk.sh`); `ANDROID_HOME`/`ANDROID_SDK_ROOT` exported (`core.mk` reads them, `build-apk.sh` does it for you). The checkout path must not contain spaces; builds under WSL `/mnt/<drive>` are slow.

```bash
./build-apk.sh                  # first run installs SDK/NDK, clones sources, creates a signing key; debug APK per ABI -> out/
./build-apk.sh --install        # also `adb install -r` the APK matching the device ABI
./build-apk.sh [--release] [--universal] [--flavor NAME] [--no-lint] [--clean] [--sync] [--install] [-- gradle args]
./build-apk.sh --backup [--thumbs|--no-thumbs] | --restore FILE    # device data; see --help (also explains moving off the official app)

make                            # = cd Video && ./gradlew aND   (assembleNoamazonDebug, per-ABI split APKs)
make full                       # adds -PadultScrape -Psponsor
make install                    # installNoamazonDebug
```

Nova's own export omits the generated thumbnails in the app's private `app_image_thumbs/` folder (an imported `media.db` expects them), so `--backup` saves them separately as `nova-thumbs_*.tar`: through `run-as` on debug builds, or on release builds only with `--thumbs`, via `pull_thumbs.py` (reads them through the exported `VideoProvider` with `adb shell content read`, no root, ~40 min per 10k files, resumable). `--restore` of a thumbnails tar needs a debug build.

Gradle is run from `Video/` (`MediaLib` and `FileCoreLibrary` are pulled in by `Video/settings.gradle` and have no wrapper of their own). `aND` / `aNR` are Gradle abbreviations for `assembleNoamazonDebug` / `assembleNoamazonRelease`; CI builds `aNR`. Flavors: `noamazon` (default), `amazon`, `manageexternalstorage`. All `make` targets live in `core.mk` (`Makefile` only includes it). Without a local toolchain, `docker/Dockerfile` builds an image with everything plus a `repo sync` of `v6_4.xml`; run `make` inside it.

- Properties: `-Puniversal` (single APK, fixed versionName/Code), `-Poneapk` (universal APK alongside per-ABI), `-Psponsor`, `-PadultScrape`, `-PbugReport` (Sentry, needs `Video/sentry.properties`), `-PjcifsNgJar=/abs/path.jar` (test a local jcifs-ng build).
- **Lint is wired into every `assemble*`** and has `abortOnError = true`, so a lint error fails the build (`Video/lint.xml`). Standalone: `./gradlew lintNoamazonDebug`, `:MediaLib:lintDebug`, `:FileCoreLibrary:lintDebug`.
- Non-universal builds get a date-based versionName/versionCode (`getDate()` in `Video/build.gradle`), lower than the fixed universal code, so switching between the two kinds hits `INSTALL_FAILED_VERSION_DOWNGRADE`.
- Gitignored local files in `Video/`: `keystore.properties` (signing; `build-apk.sh` creates it from `~/.android/nova-keystore.properties`; keep `~/.android/nova-release.jks`, since it is the key installed builds are signed with), `sentry.properties`, `nova.json` (Play publishing). TMDb/Trakt keys are string resources in `MediaLib/res/values/donottranslate.xml` (the README's `MediaLib/src/community/...` path is outdated).
- Gradle depends on published forks (`com.github.nova-video-player:jcifs-ng`, `jsch-mwiede`, `smbj`, `sardine-android` via JitPack). `external/*` and the `make jcifs-ng|cling|seamless|trakt-java|external_build` targets are legacy and don't apply to the current layout.

### Native build

Gradle's `:MediaLib:ndkBuild` / `:FileCoreLibrary:ndkBuild` (Exec tasks with `workingDir = ../`) call the root Makefile: `make native_libnativehelper native_avos_full native_torrentd` and `make native_build_FileCoreLibrary`. `core.mk` then runs the builder scripts (no-ops when `native/prebuilt/*` already holds the output), copies the prebuilt `.so`s into `MediaLib/libs/<abi>/` (that module's `jniLibs`), runs `ndk-build -C native/avos` with `LIBAV_CONFIG=full` against `native/prebuilt/ffmpeg/dist-full-<abi>`, and copies the avos `.so`s there too.

- Knobs (env vars): `BUILD=RELEASE` (default `DEBUG`; changing it force-cleans native objects), `NDK_CPU_ARM_NEON=0 NDK_CPU_X86=0 NDK_CPU_X86_64=0` (build only arm64-v8a; each defaults to 1), `MAKE_JOBS`, `VERBOSE=1`, `NDK_DEBUG`, `ASAN`.
- `make native_clean` wipes native objects/libs (it is what Gradle `clean` runs). **Avoid `make clean`**: it also runs the legacy `external_clean` (Maven in a non-existent `external/`) and fails. `make clean_prebuilt` deletes the committed prebuilts so they are rebuilt from the builder repos (needs nasm, meson, ninja; see README for the version-upstep recipe).

## Tests

Run from `Video/`:

```bash
./gradlew testNoamazonDebugUnitTest                                   # app module (Video/src/test)
./gradlew testNoamazonDebugUnitTest --tests 'com.archos.mediacenter.video.player.TrackSelectionTest'   # one class; append .method for one test
./gradlew --offline :MediaLib:testDebugUnitTest [--tests 'fully.qualified.Class[.method]']   # full suite is required before committing MediaLib changes
./gradlew :FileCoreLibrary:testDebugUnitTest [--tests '...']
./gradlew :MediaLib:connectedDebugAndroidTest                        # instrumented, needs a device (same for :FileCoreLibrary)
```

- JUnit 4 + Robolectric. Reports land in `<module>/build/reports/tests/`. Test catalogs and the required checks per change type are in `MediaLib/doc/TEST.md` and `Video/doc/TEST.md`.
- **Every unit-test task depends on its module's `ndkBuild`**, which shells out to `make`, so the NDK must be installed and the first run may build native code.
- CI (`.github/workflows/nova.yml`) only runs `./gradlew aNR`; it never runs tests.
- Opt-in diagnostics skip themselves unless a `-D` property is passed: `-Dnova.test.mediaDbPath=` (`RealDatabasePruningTest`), `-Dnova.test.speedtestCsv=` (`SpeedTestTransferTest`), `-Dnova.test.webdavPropfindCsv=`. Their inputs hold real credentials or library paths: never commit them. `ScraperIntegrationTest` makes live TMDb requests.
- Native avos host tests need no device: from `native/avos`, `python3 -m unittest discover -s test -p 'test_*.py'` (use `-p test_slew_offset.py` for one file). They compile excerpts of production C with `$CC -Werror`, so an error showing compiler diagnostics rather than an assertion comes from the host toolchain. `make test` there only builds host helpers. Device stress harnesses (`native/avos/test/*.sh`) are described in `native/avos/doc/TEST.md`.

## Device debugging and release

- `make logs` (logcat of the running app to the next `nova-NNN.log`), `clearlogs`, `screenshot`, `layout` (uiautomator dump), `extractdb` (`media.db` via `run-as`, debug builds only). `logback/debug.sh` and `debugsmb.sh` push a verbose `logback.xml` to the app's external files dir. `script/av.sh <cmd>` sends an `avsh` command to the native player via broadcast.
- **`make release`, `make publish` and `make share` upload to external services** (a draft GitHub release, Google Play, and Google Drive via rclone). Don't run them unless asked. `release/release.sh` reads the version from `versionName` in `Video/build.gradle`, builds with `-Poneapk -PbugReport -Psponsor -PadultScrape`, pins every repo into `manifest.xml` (`release/gen-manifest.sh`), and takes release notes from `Video/src/noamazon/play/release-notes/en-US/internal.txt`. The Play plugin is applied only when a requested task name contains `publish`, so those tasks don't show up in `gradlew tasks`.
- `python3 script/sync_changelog.py` (from the repo root) prepends missing GitHub releases to `CHANGELOG.md`. `faq/gen.sh` (run inside `faq/`, needs `markdown`) regenerates the committed `faq.html`/`index.html` from `faq/faq.md`. Translations come from Crowdin (`make crowdindl`).

## Architecture

**Playback.** `MediaLib/.../medialib/IMediaPlayer` has two implementations: `AvosMediaPlayer` (JNI into native avos: FFmpeg demux/decode plus MediaCodec) and `AndroidMediaPlayer` (framework `MediaPlayer`). `MediaFactory` chooses from preferences (`dec_choice == -1` selects the framework player for playback). `LibAvos` loads the native libs in a fixed order (FFmpeg libs, then `avos_android`, `avos`, `avosjni`) and `LibAvos.isAvailable()` guards native-only paths. The player UI is `Video/.../video/player/` (`PlayerActivity` and `PlayerService` are multi-thousand-line files).

**Remote files reach the player through a local HTTP relay**, not an `smb://` URL handed to FFmpeg: `AvosMediaPlayer -> SmbProxy -> StreamOverHttp -> FileEditor`. Despite the name, `SmbProxy` also serves SFTP/SSHJ/WebDAV/FTP/`content://`, and FFmpeg reads `http://localhost:<ephemeral port>`. Local paths and `http(s)://` bypass it, and `upnp://` is resolved to the server's HTTP URL (`StreamUriFinder`/`UpnpProxy`). `Video/buffer.md` is the canonical doc for this path and for buffer sizes.

**FileCoreLibrary** dispatches on URI scheme through `MetaFile2Factory`, `FileEditorFactory`, `ListingEngineFactory` and `RawListerFactory`. Each protocol package (`smbj/ jcifs/ sftp/ sshj/ ftp/ webdav/ localstorage/ contentstorage/ zip/`) supplies a `*File2`, `*FileEditor`, `*ListingEngine` and `*RawLister`. SMB and SFTP each have **two implementations** selected at runtime by the `pref_smbj` / `pref_sshj` preferences (default off, meaning jcifs-ng / JSch), so behavior changes must be mirrored across both.

**UI.** `EntryActivity` routes to `MainActivity` (phone/tablet, `browser/*` packages) or `MainActivityLeanback` (Android TV, `leanback/*`) based on `UiChoiceDialog.applicationIsInLeanbackMode`. These are parallel trees over shared loaders, so a UI feature often needs both. Patched copies of leanback classes live in `Video/src/main/java/androidx/leanback` and `.../com/archos/customizedleanback`.

**Library database and indexing (MediaLib).** `mediaprovider/video/` holds `VideoOpenHelper` (schema owner), `VideoProvider` (ContentProvider), `ScraperTables` and `ListTables`. Network refresh runs `NetworkAutoRefresh -> NetworkScannerServiceVideo -> AutoScrapeService` (batch accounting under one lock; `doc/SCANNING.md`), local media is mirrored from MediaStore by `VideoStoreImportImpl`, and scraping (`mediascraper/`: filename preprocessing, TMDb search, ranking) is specified in `doc/SCRAPE.md`. Trakt sync is in `doc/TRAKT.md`.

**Schema migrations are high-risk. Read `MediaLib/doc/DATABASE_UPDATE.md` before touching any table, view or trigger.** `onCreate` builds the frozen v36 schema and then *replays every migration*, so a fresh install exercises all of them. Never edit the v36 base SQL or a released migration step. Gate each step with `oldVersion < N && newVersion >= N`, use the `SQLiteUtils` helpers for triggers/views, bump `DATABASE_VERSION` in `VideoOpenHelper` last, and extend `DatabaseMigrationTest`. It must work on old Android SQLite, and a downgrade deletes the database. Version numbers quoted in the docs lag the code, so trust `VideoOpenHelper`. Runtime connection and transaction rules are in `doc/DATABASE_RUNTIME.md`.

**Likes and categories** (phone/tablet only) live in their own `video_tags_db` (`Video/.../utils/VideoTagsDb`), not in `media.db`, keyed by the video's `_data` path; only library videos can be tagged. A category also takes every library video whose file name contains its name as whole words in any of their English forms (sit/sitting, `CategoryNameMatcher.stem`), or contains anywhere one of the strings attached to it (`category_strings`), applied by `CategoryAutoTagger` when the category page loads, a category is created, or a details page shows. Unticking such a video is remembered in `video_category_exclusions` so the rule doesn't re-add it, and `video_categories.by_rule` marks the tags a rule made, so that removing a string takes back only those. Strings are attached and categories deleted (from every video) on the Category settings screen, `utils/VideoCategoriesActivity`, opened from that page's ⋮ menu. Nova's export/import (`MediaLibraryBackupService`) carries the file. The details page edits them and `BrowserByVideoTags` (drawer "Liked & categories", whose ⋮ menu also switches to the library videos in no category) lists them by resolving paths to `_id`s in chunks of 500 (old SQLite allows 999 arguments).

**Libraries** (phone/tablet only): a named set of locations (device folders or network URIs) shown as one list. Stored in `video_tags_db` too (`libraries`, `library_locations`; so Nova's export carries them), locations normalized by `LibraryLocations.normalize` (plain path or URI without credentials/trailing slash). `BrowserByVideoLibrary` (extends `BrowserByVideoSelection`, so sort menu, hide-watched and view modes are shared) queries media.db directly with `LibraryLocations.selection`: `substr(_data, 1, N) = prefix + "/"` per location, never `LIKE` (network paths are percent-encoded). Only videos **in media.db** show, so a network location must be an indexed folder (`ShortcutDbAdapter.VIDEO`); `VideoLibraryActivity` offers to add and scan one that is not. Drawer entry "Libraries" (`BrowserVideoLibraries`) lists them; long press or the page's menu edits.

**Watch count**: `files.Archos_watchCount` (media.db v63, also in the `video` view), incremented by `IndexHelper.incrementWatchCount` when `WatchCountTracker` (fed by `PlayerService`) decides a playback counts: more than a minute actually played, or 90% of a video of a minute or less; once per playback, not in Private Mode, only for videos in the library. External players count only when they report the video finished. `writeVideoInfo` never writes it. Shown on the details page and in list rows (`VideoPresenter.showWatchCount`), sortable from the sort menus of `BrowserByVideoSelection` and `BrowserAllVideos` (`SortOrder.WATCH_COUNT`; check it before `name` when reading a stored sort order back, since the sort ends with a sort by name).

**Torrent streaming.** `native/torrentd` is a libtorrent HTTP-streaming *executable* packaged as `libtorrentd.so` (extracted because of `useLegacyPackaging = true`) and spawned with `Runtime.exec` from `nativeLibraryDir` by `Video/.../browser/TorrentObserverService`.

**Conventions.** Java only (no Kotlin), Java 17 with core-library desugaring, minSdk 23. Logging is mixed: newer code uses SLF4J/logback-android (`LoggerFactory.getLogger`, guarded by `if (log.isDebugEnabled())`), older code uses `android.util.Log`. Release builds are R8-minified but not obfuscated (`Video/doc/process_proguard.md`). Specs live next to the code (`MediaLib/doc/`, `Video/doc/`, `native/avos/doc/`); `MediaLib/doc/README.md` asks that the relevant doc be updated, with its enforcing tests cross-referenced, whenever behavior, invariants, schema or validation change.
