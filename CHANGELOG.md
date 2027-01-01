# Changelog

## v1.5.3

- New: the app menu (long-press an app) shows the installed version, the one a detached app stays on; it is read again each time the menu opens
- Only the Play Store's own processes get your list of detached apps: another app that names a process after the Play Store no longer receives it
- The self-check trusts only the Play Store's own processes and the module's own log lines, so another app can no longer hide a failure, show a false one (with its notification) or make the status say "Active"
- When your Zygisk undoes the hook later in a Play Store start that already showed "Active", the status line now turns red too; a Play Store process that closes during the check no longer turns it red by mistake
- Turning on the automatic detach no longer detaches apps that were already installed; a new sideloaded app that could not be detached at once (list full or busy) is detached by a later scan instead of being skipped
- `play-detach scan`, `autobackup on|off` and `autodetach on|off` report an error when they cannot finish or save the change, and the WebUI puts the switch back; `add` says "Already detached", `remove` says "Not on the list" and `import` without a file shows how to use it
- When the status, the list, the history or a restored list cannot be read, the WebUI shows the error and keeps what it showed before, instead of "Active" from an old log line, all apps as attached, an empty Recent changes or "Restored 0 package(s)"
- The installer relabels the backups of an existing Play-Detach folder from inside that folder, so a link put at its name is never followed
- Thanks to Ivan Angelov (ivangotoy) for finding and fixing all of the above

### Fork changes after v1.5.3-ci24

- The README and the help page name the Magisk version the installer needs (v26.1 or newer); the Chinese help page quotes the status line as the WebUI shows it
- The README and `play-detach help` say that an empty list never replaces the automatic backup
- The README and the help page say what the `status` file holds, that a full check runs once an hour, which backup apps the automatic detach leaves alone, and what to do when Zygisk could not pass the list
- WebUI: Status and settings says when the Play Store last loaded the list; it called that its last start
- Coming from zygisk-detach: once it is switched off or removed, its list is taken over once, so updates no longer detach apps again that you re-attached since (the first update after a move made with an earlier version, or after you switched zygisk-detach off yourself, still copies it one last time; while you keep it switched on, every update copies it again); an entry that is no package name is left out and named instead of stopping the whole list; the old module and its files are removed only when its list was copied; the automatic backup of the move lies in Play-Detach
- The Play Store restart after a change also happens when the terminal closes as the command ends, or when the command is stopped while the automatic backup is saved
- A list or auto-skip file edited by hand without a line end at its end keeps its last name when another one is added
- `play-detach restore` refuses a backup file that is empty or was cut off with apps missing, and warns when it holds fewer packages than its first line says or when its last name may be cut off
- Commands that change something refuse arguments they would drop: `play-detach clear com.example.app` no longer re-attaches every app
- After a reboot the status no longer says "Active" because of a report from before it: until the Play Store opens again it says that the list is not loaded yet
- The list is forced to storage before it replaces the old one, so a power loss right after a change no longer leaves an empty list
- With the automatic detach on, apps on an adopted SD card that was away for a while are no longer taken for new ones and detached, and they stay in the log of automatically detached apps
- WebUI: installed system apps are no longer shown as "Not installed" when the root manager was just started and names no apps yet
- WebUI: a switch keeps its new state when the app list is drawn again while the change is saved
- WebUI: a change of the list from the command line shows up also when the number of detached apps stays the same
- An old release run that is started again after a newer release stops instead of offering older code as an update
- `restore` without a file names a backup that lies in Download because the folder Play-Detach was missing when it was made
- List files, backups and the skip list that a PC editor saved with a byte order mark are read as they are meant, and so is a skip list with Windows line ends
- A package name with a dot at its end is refused; `remove` still takes one off the list, and older backups that hold one can still be restored
- WebUI: the save window also warns when a backup with the same name in another case would be replaced
- A release run gets over a forge that does not answer for a moment, and tries update.json again when a fetch fails
- The status is not left on "was updated" when the Play Store started again right after its own update
- `status` says that no app is detached instead of waiting for a start of the Play Store
- A command whose output is cut off (`add ... | head -n 1`) no longer leaves the list locked for up to 30 seconds
- `backup` takes a folder of the internal storage in upper or lower case (`/sdcard/download`)
- A module update no longer replaces the automatic backup when the list holds comments or empty lines only
- After the module is removed, the command in Termux removes itself at its next use when the uninstaller could not
- WebUI: the switches for automatic detach and the installers no longer jump back for a moment
- Apps installed while the module was switched off are looked for as soon as it is switched on again
- WebUI: "Detached on" is right after a failed read of the history and after two changes in one second
- WebUI: a new app no longer stays "Not installed" when `pm` fails once
- WebUI: apps that are only in the work profile are listed on Android 10 to 12
- WebUI: the message about a missing root manager follows a change of the language
- `build.sh` takes a relative `OUT_DIR`, and an older zip there stays when the packing fails
- A command killed while the clock was ahead no longer blocks every later change and scan until that date
- A hook that was undone is also reported when logging is switched off in the developer options
- `autodetach on` given again no longer takes a just installed app for an old one
- `autobackup on` in the same moment as a change no longer saves the list without that change
- The Play Store no longer crashes at its start when the hook of another Zygisk module fails
- WebUI: "Save here" no longer replaces a backup with an empty list when the list was emptied meanwhile
- Auto-detach also finds an app that was removed and at once installed again from a file
- A start of the Play Store in which the module got no list is now reported, not only written to the log
- The status stays right when the clock is set after the Play Store started, or when the list was changed while the clock was ahead
- WebUI: when an SD card comes back, the next scan also makes an open page show its apps as installed again
- WebUI: log lines of other apps can no longer make the status say "Active", show a false error or hide a real one
- WebUI: the folder window shows names with a backslash as they are and leaves out names with a line break, so a folder made by another app can no longer hide a backup or make up an entry
- Clearing up after a backup or an install never deletes what another app put in place of the module's temporary folder in shared storage

### Fork changes after v1.5.3-ci23

- The Zygisk library is built with Android NDK r30 (was r29); `build.sh`, the README and the help page name r30

### Fork changes after v1.5.3-ci22

- The `play-detach` command in Termux passes each argument as it was given: a file name with a space (`play-detach backup "/sdcard/My list.txt"`) is no longer split in two, and a quote, `$` or `;` in an argument is no longer read as shell syntax by root's shell (su joins the words after `-c` into one command line)

### Fork changes after v1.5.3-ci21

- `play-detach set` and `play-detach import` count each app once: an app named twice (in the command or in the file) no longer makes "Detached N" or "Imported N" say one more than was detached

### Fork changes after v1.5.3-ci20

- When the automatic backup (`Play-Detach/play-detach-auto.txt`) cannot be saved after a change, the command prints a warning instead of nothing; the change itself is kept and the exit status stays 0
- The WebUI reads the module version shown at the top with `play-detach version` instead of reading `module.prop` itself; the text shown stays the same

### Fork additions

- `play-detach autoskip add` or `remove` without an installer shows how to use it, and the help names `autoskip list`
- `play-detach restore` without a file, when there is no play-detach-backup.txt, names the automatic backup and how to restore it
- The help page and the README check the module log with `logcat -v uid`, and say that only lines of `root` come from the module (any app can log with its tag)
- Release zips of this fork are signed: each has a `<zip>.sig` (Ed25519) that checks against `.forgejo/release-signing.pub`; the README shows the command
- Restore in the WebUI can also add the apps of a backup to your list instead of replacing it (Add to list, as `play-detach import` does)
- New command `play-detach version` shows the installed version of the module
- `build.sh` packs the same files into the same zip bytes (fixed times and modes, names in order); the Zygisk library itself can still differ between build folders
- A command that leaves the list as it is (`add` of an app that is already detached, `remove` of one that is not on the list, `set`, `import` or `restore` of the same list, `clear` of an empty list) no longer restarts the Play Store or rewrites the list, so the status line stays as it was instead of turning orange

### Fork fixes

- When the log of automatically detached apps cannot be read, the WebUI keeps what it showed instead of emptying "Detached automatically"; after Clear, nothing of a cleared log stays on screen
- When the saved self-check result cannot be read, `play-detach status` no longer writes "unknown" over it, so a stored failure is not lost
- `play-detach status` exits 1 with "Error: cannot read <file>" when the list, the status file or the saved self-check result exists but cannot be read; it still prints every key, and the WebUI shows that error
- `play-detach autoskip` and `autoskip list` exit 1 with "Error: cannot read <file>" when the auto-skip file exists but cannot be read, instead of printing an empty list (the WebUI then hides the installer switches instead of showing them all off); `autoskip add`/`remove` print the new list from the staged file, so exit 0 always means changed and printed, and a failed read of the old list says "cannot read"

## v1.5.2

- The self-check now notices when your Zygisk undoes the module's hook in the Play Store a moment after it was placed (some ReZygisk builds do this). The status line turns red with "your Zygisk undid the hook" instead of showing a false "Active", and you get the usual notification
- New Clear buttons in Status and settings for "Recent changes" and "Detached automatically"; they empty only the log, your list of detached apps stays as it is
- New commands: "history clear" clears the history of changes, "autolog" shows the log of automatically detached apps and "autolog clear" empties it
- The phone's back button now closes an open sheet (Status and settings, app menu, file picker, confirm) first; only the next press leaves the WebUI
- Opening the WebUI no longer rewrites the language file and the module description each time
- The help page and the README warn about detaching apps that check Play Integrity (banking apps, Discord)

### Fork fixes

- When your Zygisk undoes the hook after the status was first read as "Active" for this Play Store start, the status line now turns red too; the hook is checked again on each status read
- A Play Store process that closes while the self-check reads it no longer turns the status line red with "your Zygisk undid the hook"
- Turning on the automatic detach no longer detaches apps that were already installed at that moment: it now waits for a scan that is running and turns on only after the installed apps are remembered. When they cannot be read or saved, or the scan does not end, it reports an error and the setting stays as it was
- `play-detach scan` reports an error instead of "Scan done" when the scan could not finish (for example when the package manager fails)
- A new sideloaded app is no longer left out of the automatic detach when a scan cannot change the list (the list is full, or busy with another change): the app is not remembered as seen until it is detached, so a later scan detaches it
- The self-check uses only the Play Store's own processes: another app that gives a process the Play Store's name can no longer hide an undone hook or make the status say the module did not load. The Play Store's uid is saved by the background scan (`store_uid=` in `play-detach status`)
- The self-check and the status line read only the module's own log lines: a line another app logs with the PlayDetach tag can no longer hide a failure or show a false one (with its notification)
- Releases of this fork are built only from what is already in its main branch: when the upstream project has new commits that were not merged (and reviewed) there first, the release stops instead of merging them on its own
- The app menu reads the app's version again when it opens, so an app updated while the WebUI is open no longer shows its old version
- When the list of detached apps cannot be read after an app is installed or removed, the WebUI keeps showing the detached apps instead of showing them all as attached
- After a restore whose list then cannot be read, the WebUI shows only the read error, no longer followed by "Restored 0 package(s)"
- When the history of changes cannot be read, Recent changes keeps the entries it showed instead of going empty
- When the status cannot be read, Status and settings no longer says the Play Store has not started since the module was installed
- When `play-detach status` fails, the status line turns red with the error instead of showing "Active" from an old log line, and the WebUI keeps the values of the last status it could read
- When the command line cannot run at all, the WebUI shows the error instead of "No apps detached"
- `play-detach autobackup on|off` and `autodetach off` exit with an error naming the setting when the change cannot be saved, instead of exit 0; the WebUI then puts the switch back and shows the error
- Only the Play Store's own processes get the list of detached apps: another app that names a process after the Play Store no longer receives your list, and can no longer make the self-check say "Active" for it

### Fork additions

- The app menu (long-press an app) shows the installed version, the one a detached app stays on
- `play-detach add` says "Already detached" for an app that was already on the list, `remove` says "Not on the list" for one that was not, and `import` without a file shows how to use it

## v1.5.1

- Safer list changes: when a step fails (for example a full storage), the list of detached apps, the auto-skip list and the remembered app list are kept and the command reports the error instead of success
- The background scan does nothing when the package manager fails, so apps it could not list are never taken for new ones
- Backups never follow a link in internal storage: they are written in a private folder first and then moved in place, and a Play-Detach folder that is a link is not used (backups go to Download instead)
- A backup path given as /sdcard/..., a relative path or Termux's ~/storage/shared now works and is written in the real internal storage folder
- Restore now names the file it restored from (it named the automatic backup before), and a folder given as the backup file is refused
- A command stopped early (Ctrl-C or a signal) removes its temporary files and locks and reports a failure; "history" no longer fails when nothing was changed yet
- The installer never follows a link when it installs the Termux command or makes the backup folder
- The background check falls back to the 3 s check when inotifyd keeps ending at once
- The Zygisk status temporary file is removed when its rename fails
- The backup folder, the backup files and the Termux command get the right SELinux label again (they lost the categories of their folder because the root manager's busybox cannot read labels); an existing Play-Detach folder is fixed on install
- Thanks to Ivan Angelov (ivangotoy) for finding and fixing all of the above

### Fork fixes

- When the installer fixes the label of an existing Play-Detach folder, it relabels the backup files from inside that folder, so a link put at the folder's name in the meantime is never followed to other files

## v1.5.0

- New: Simplified Chinese, translated by gander2388. It covers the WebUI, the help page, the installer, the notifications and the module description
- The language is chosen from a small box next to Help: a tap opens a menu with every language
- In Chinese the WebUI uses the phone's own font, so Latin and Chinese letters match
- The links on the help page (GitHub) open in your browser instead of inside the WebUI, where a website could reach the root manager

## v1.4.1

- Status and settings now recognises the built-in Zygisk of SukiSU-Ultra instead of saying that no Zygisk was found. Detaching itself already worked with it

## v1.4.0

- Much lighter in the background: the check for new apps and Play Store starts no longer wakes up every 3 seconds. It sleeps until Android reports a change (an app installed or removed, the Play Store started). Measured on a Poco F6 Pro over 10 idle minutes: 0 s of CPU and no wake-ups, before: 3.2 s and about 600 small helper programs
- The WebUI no longer reads the whole system log every 3 seconds while it is open (that took up to 2 seconds each time on a full log)
- Detach and re-attach are about 3 times faster (about 50 ms instead of 150 ms)
- Fixed: two changes at almost the same moment (an automatic detach while you flip a switch, or two switches tapped very quickly) could lose one of them
- Fixed: when the list could not be saved, the command still reported success
- Fixed: a line with `*` in a backup or import file was accepted as an app
- A list longer than the module can read in the Play Store (2048 apps) is refused with a clear message, and the self-check now reports a list that is too big instead of doing nothing
- The self-check could miss a Play Store start when the module's log line came a moment late; it now tries again
- New: the status line says when Zygisk did not load the module in the Play Store at all, and Status and settings shows which Zygisk was found
- New: Recent changes in Status and settings, and the app menu shows when a detached app was detached and how (by you, automatically, from a backup or imported). `play-detach history` shows the same
- New: choose installers whose apps are never detached automatically, for example Aurora Store or F-Droid, with a switch for each installer in Status and settings (or `play-detach autoskip add <installer>`)
- New: Copy list and Share in the Back up window send the list as text, for example to another phone
- The module's files in /data/adb are now readable by root only
- The module description in the root manager lists the main features

## v1.3.1

- Fixed: with the newest ReZygisk (from commit 2c1d0df, November 2026) the module stopped working. The status line showed "Not working: Android changed (the hook could not be placed)" and the Play Store could offer updates for detached apps again. The module now sets up its hook a moment earlier, while the Play Store process is still starting, so this ReZygisk change no longer affects it

## v1.3.0

- Detach new sideloaded apps automatically: an optional switch in the new Status and settings window. Every app you install from then on from an APK file, another store or as a patched app is detached right away, with a notification and a note in the app. Apps from the Play Store and apps restored by Xiaomi Backup, Swift Backup or Neo Backup are left alone, and when many apps appear at once (a backup being restored) nothing is detached. `play-detach autodetach on` / `off` does the same
- Self-check: right after each Play Store start the result of the module is read and saved, so the status line stays right even hours later, when the system log no longer has it
- After a Play Store update the status line says so until the Play Store has started again and the module was checked. If the module stops working, the status line turns red with the reason and you get a notification once
- Tap the status line for Status and settings: Play Store version and last update, last Play Store start, self-check result, both automatic switches and the apps detached automatically
- Apps that are no longer installed are listed at the top. When you install one of them again it stays detached and you get a notification
- Long app names no longer hide the Sideloaded / Not installed badge
- New `play-detach scan` command to look for new apps right away
- The status line and the app list update by themselves while the WebUI is open, no need to close and reopen it
- The help page starts with numbered contents: tap a topic to jump straight to it, and the arrow at the bottom right takes you back to the top

## v1.2.0

- Russian language: an EN / RU switch next to Help changes the whole module - the app, every window and message, the help page and the module description in the root manager. The choice is remembered; the first time the language follows the phone. Russian translation based on the work of LegacyFreeman
- The installer shows its messages in the chosen language (or the phone's language)
- Tested on Android 17 too: Xiaomi Redmi Note 8T with the InfinityX ROM, BakaSU and Zygisk Next (thanks to LegacyFreeman)
- Clearer text in the Detach all confirmation when the search box is used

## v1.1.1

- Automatic backup switch in the Back up and Restore windows, so it can be turned off without the command line
- Long-press an app to see which app installed it (Play Store, package installer for APK files, Xiaomi Backup, SAI, another store, or unknown), so it is clear why an app is marked Sideloaded
- The help page explains how Sideloaded is detected

## v1.1.0

- New look for the WebUI: the User apps, Detached and System apps tabs are coloured cards that always fit the screen, and the status line no longer overlaps the list when you scroll
- Back up, Restore and Re-attach all now sit right under the tabs in the Detached tab, no more scrolling to the bottom
- Own backup folder: the installer creates Play-Detach in internal storage and Back up / Restore open it directly. If you delete it, Download is used instead
- Automatic backup: after every change the list is saved to Play-Detach/play-detach-auto.txt and shown first in Restore. An empty list never replaces it. `play-detach autobackup off` turns it off
- Sideloaded apps (APK files, other stores, patched apps) are marked, and a Sideloaded filter in User apps shows only them
- Detach all detaches every app in the list you see, for example all sideloaded apps or all search results, after you confirm
- Select several apps and detach or re-attach them at once: tap Select, or long-press an app
- Long-press an app for its menu: open it in the Play Store, start selecting, or copy the package name
- A note in the Detached tab tells you when apps on the list are no longer installed, with a button to remove them
- The help button now says Help

## v1.0.3

- The WebUI opens reliably on a quick reopen: the app list, the status line and the version no longer stay stuck on "Loading..." until the page is opened again

## v1.0.2

- Backup and restore: save your detached apps to any folder in internal storage and restore them later, from the Detached tab in the WebUI or with `play-detach backup` / `play-detach restore`
- When zygisk-detach is installed, Play Detach now copies its detached apps and asks what to do with it: Vol+ removes it together with the files it leaves behind, Vol- keeps it, and with no key press in 15 seconds it is disabled so the two modules do not conflict
- `import` and `detach.txt` now reject a line that holds more than one package name instead of splitting it

## v1.0.1

- The status line now stays green after the phone sleeps. It used to turn orange when Android dropped old log lines, even though the module was working
- The status line turns orange right after you change the list, until the Play Store opens again and loads the new list
- New `play-detach status` command shows whether the Play Store uses the current list

## v1.0.0

First release.

- Stops the Play Store from offering or installing updates for the apps you choose
- WebUI with app icons and names, search, and tabs for user, system and detached apps
- One switch per app, changes apply right away without a reboot
- Status line that shows whether the module is active in the Play Store
- Command line tool for terminals, with a short `play-detach` command in Termux
- Optional `detach.txt` in the module zip to detach apps at install time
- Help page inside the WebUI
