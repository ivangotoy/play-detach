<p align="center">
  <b>English</b> | 
  <a href="README_ru.md">Русский</a> | 
  <a href="README_zh.md">中文</a>
</p>
<hr>

<p align="center"><img src="module/banner.png" alt="Play Detach" width="640"></p>

# Play Detach

A Zygisk module that stops the Play Store from updating the apps you choose.

The Play Store updates apps on its own, even when auto-update is turned off for them. Play Detach hides the chosen apps from the Play Store, so it never offers or installs updates for them. The apps themselves are not changed: they keep working, and you can still update them by hand.

## Features

- WebUI with app icons and names, search, and tabs for user, system and detached apps
- One switch per app, changes apply right away without a reboot
- Sideloaded apps (APK files, other stores, patched apps) are marked and can be detached all at once
- Optional automatic detach of new sideloaded apps right after they are installed, with a notification; installers you trust (for example Aurora Store) can be excluded
- Select several apps to detach or re-attach them together; long-press an app to open it in the Play Store
- Status line that shows whether the module is active in the Play Store, with a self-check each time the Play Store starts and a notification if it stops working, for example after a Play Store update; it also tells when Zygisk did not load the module at all
- History of list changes (when an app was detached or re-attached, and by whom)
- Command line tool for terminals, plus a short `play-detach` command in Termux
- Backup and restore of the list in its own Play-Detach folder in internal storage, plus an automatic backup after every change; the list can also be copied or shared as text
- Optional `detach.txt` in the module zip to detach apps at install time
- English, Russian and Simplified Chinese, chosen in the WebUI from the language menu next to Help; the installer and the module description follow the same choice
- Works only inside the Play Store process, nothing else is touched

## Requirements

- arm64 device with Android 10 or newer
- A working Zygisk: ReZygisk, Zygisk Next or NeoZygisk on KernelSU, SukiSU-Ultra or APatch, the built-in Zygisk of SukiSU-Ultra, or Zygisk enabled in Magisk v26.1 or newer
- zygisk-detach must not run at the same time, both modules change the same Play Store calls. If it is installed, Play Detach copies its detached apps during install and offers to remove it (Vol+), keep it (Vol-), or disables it if no key is pressed

## Install

1. Download the zip from [Releases](https://github.com/nikakvo/play-detach/releases).
2. Install it in your root manager and reboot.
3. Open the module WebUI and turn on the switch next to the apps you want to detach. Magisk has no WebUI of its own: open it with KSU WebUI Standalone or WebUI X, or use the command line below.

Careful with apps that check Play Integrity: banking apps and apps with strict anti-spam checks (for example Discord) ask the Play Store whether they are genuine. Detaching them can make that check fail and, in rare cases, lock your account. Detach such apps only if you really need to.

## Command line

```
su -c '/data/adb/modules/play-detach/play-detach list'
su -c '/data/adb/modules/play-detach/play-detach add com.example.app'
su -c '/data/adb/modules/play-detach/play-detach remove com.example.app'
su -c '/data/adb/modules/play-detach/play-detach clear'
su -c '/data/adb/modules/play-detach/play-detach set com.example.app com.example.other'
su -c '/data/adb/modules/play-detach/play-detach import /sdcard/Download/apps.txt'
su -c '/data/adb/modules/play-detach/play-detach status'
su -c '/data/adb/modules/play-detach/play-detach backup'
su -c '/data/adb/modules/play-detach/play-detach restore /sdcard/Play-Detach/play-detach-backup.txt'
su -c '/data/adb/modules/play-detach/play-detach autobackup off'
su -c '/data/adb/modules/play-detach/play-detach autodetach on'
su -c '/data/adb/modules/play-detach/play-detach autoskip add com.aurora.store'
su -c '/data/adb/modules/play-detach/play-detach history'
su -c '/data/adb/modules/play-detach/play-detach history clear'
su -c '/data/adb/modules/play-detach/play-detach autolog'
su -c '/data/adb/modules/play-detach/play-detach scan'
su -c '/data/adb/modules/play-detach/play-detach version'
su -c '/data/adb/modules/play-detach/play-detach help'
```

The list is stored in `/data/adb/play-detach/detach.list`, one package per line. Each time the Play Store starts and loads the list, the module overwrites a one-line `status` file in the same folder with the time and the list it read (the self-check result is saved next to it in `hook`), which `play-detach status` and the WebUI use to show whether the current list is active.

A small background script (`service.sh`) sleeps on Linux inotify events (busybox or toybox `inotifyd`, or a check every 3 seconds without it or when it keeps ending at once) and notices new apps and Play Store updates, so it does no work while nothing changes, except for a full check once an hour. With `autodetach on`, new apps installed from outside the Play Store are detached right away; apps restored by Xiaomi Backup, Swift Backup or Neo Backup are left alone.

Backups go to `/sdcard/Play-Detach`, which the installer creates (or to `Download` if that folder was deleted). After every change the list is also saved there as `play-detach-auto.txt` (an empty list never replaces it); when that copy cannot be saved, the command prints a warning (the change itself is kept).

To check that the module works:

```
su -c 'logcat -d -v uid -s PlayDetach'
```

A line with `active in Play Store` means it is running. The module logs as root, so its lines show `root` in the column after the time. Any app can log with the same tag: a line with another user there (a number, or another name such as shell) comes from another app and says nothing about the module.

If the status says `your Zygisk undid the hook`, the module started but your Zygisk removed the hook a moment later (some ReZygisk builds do this). Update ReZygisk or use Zygisk Next, then reboot.

## How it works

The module loads only into the Play Store process. A hook on `IPCThreadState::transact` in `libbinder.so` watches the Play Store's binder calls. When the Play Store asks the PackageManager (`getApplicationEnabledSetting`) about a detached app, the package name in the request is blanked, so the system answers that the app does not exist and the Play Store never offers an update for it.

Every read from the binder data is bounds-checked. If the data does not look exactly as expected, for example after a change in a new Android version, the call is passed through untouched and the reason is written to logcat.

## Building from source

Requirements: Linux or WSL, [Android NDK](https://developer.android.com/ndk/downloads) (r30 tested) and `zip`.

```
git clone https://github.com/nikakvo/play-detach
cd play-detach
ANDROID_NDK_HOME=/path/to/android-ndk-r30 ./build.sh
```

The module zip is written to `out/`. Without `ANDROID_NDK_HOME`, `build.sh` looks for the NDK in `~/android-ndk-r30`.

Tests: `sh tests/run.sh` runs the real scripts with stub Android commands and a fake data folder (no phone and no root needed). Set `SH` to another shell (for example `SH=mksh`) to test with the shell the phone uses. The native tests build the list parser, the companion and the hook with the host C++ compiler and are skipped without one. The tests are not part of the module zip.

| Part | Source | Built with |
|---|---|---|
| Zygisk library | `src/zygisk/` | C++20, NDK r30, arm64-v8a, Zygisk API v4, no third-party libraries |
| Command line tool | `module/play-detach` | POSIX shell |
| WebUI | `module/webroot/` | Plain HTML, CSS and JavaScript, no build step, bundled fonts; texts in `i18n.js` (English, Russian and Simplified Chinese) |
| Banner | `module/banner.png` | Drawn from `src/banner.svg` |

## Tested on

- Poco F6 Pro, Xiaomi.eu ROM (Android 16), SukiSU-Ultra and ReZygisk
- Xiaomi Redmi Note 8T, InfinityX ROM (Android 17), BakaSU and Zygisk Next (tested by [LegacyFreeman](https://github.com/LegacyFreeman))

## Credits

Play Detach is made by [Tears Burn](https://github.com/nikakvo). It is a rewrite of [zygisk-detach](https://github.com/j-hc/zygisk-detach) by [j-hc](https://github.com/j-hc). The detach technique comes from that project. See `NOTICE` and `THIRD_PARTY_NOTICES.md`.

Russian translation based on the work of [LegacyFreeman](https://github.com/LegacyFreeman). Simplified Chinese translation by [gander2388](https://github.com/gander2388). Hardening fixes and the test suite by [Ivan Angelov](https://github.com/ivangotoy).

## License

Apache License 2.0, see `LICENSE`.

## More KernelSU modules

Check out my other great KernelSU modules here: https://git.digtvbg.com/explore/repos?q=kernelsu-module&topic=1

Builds of this fork are on the Releases page of https://git.digtvbg.com/ivangotoy/play-detach. A module installed from there gets its updates from this fork (`.forgejo/update.json`), not from the upstream releases linked in Install.

Each release zip of this fork, from the first signed release on, has a signature next to it on the Releases page: `<zip>.sig` (Ed25519). The public key is `.forgejo/release-signing.pub` in this repo. To check a downloaded zip by hand (OpenSSL 3 or newer):

```sh
openssl pkeyutl -verify -pubin -inkey release-signing.pub -rawin -in play-detach-<tag>.zip -sigfile play-detach-<tag>.zip.sig
```

It prints `Signature Verified Successfully` for a zip that was not changed. Root managers do not check this signature when they install a module; the check is by hand only.

The text of a release on the Releases page comes from `CHANGELOG.md`: the release takes the one section whose heading ends in `after <last released version>`, the version that `.forgejo/update.json` on main names (for example `### Fork changes after v1.5.3-ci20`), up to the next heading or `---`. Only that one section is read, so every change of the next release goes under that heading; without such a heading the release text has no list of changes, and the release log says so in a `WARNING:` line (the release still goes ahead).

The fork's own tests run as part of `sh tests/run.sh`: it ends by sourcing `tests/fork.sh`, which checks the release pipeline (`.forgejo/`, `tests/release.sh`), the build being reproducible, and what the fork changed in the command, the installer, the uninstaller, the background watcher, the Zygisk library and the WebUI. `tests/release.sh` drives the release script against a fake forge and needs bash, git, python3, unzip and sha256sum; it is skipped when one is missing. `TMPDIR` sets where the scratch folder is made, `PD_TEST_KEEP=1` keeps it, and `PD_TEST_STUBS` sets the folder of the stub commands. Every release build runs `SH=bash sh tests/run.sh` first (`.forgejo/module-ci.conf`), and one failing check stops the release.
