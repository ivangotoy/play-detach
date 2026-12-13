# Play Detach - fork-only tests, sourced by tests/run.sh at its end (uses its
# check/ok/no/skipped/have helpers and its ROOT, WORK, STUBS). They cover the
# fork's release pipeline (.forgejo/, tests/release.sh) and stay in this file
# so tests/run.sh keeps upstream's text. Checks that need bash, git, python3,
# unzip or sha256sum are skipped when the tool is missing.

# ---------------------------------------------------------------------------
# Declared checks of the fork's files
# ---------------------------------------------------------------------------

for f in .forgejo/module-ci.sh tests/release.sh; do
    if have bash; then check "bash -n $f" bash -n "$ROOT/$f"; else skipped "bash -n $f (no bash)"; fi
done
# Without python3 the "json check (no python3)" skip of tests/run.sh covers these
if have python3; then
    check "json .forgejo/update.json" python3 -I -c 'import json,sys;json.load(open(sys.argv[1]))' "$ROOT/.forgejo/update.json"
    if python3 -I -c 'import yaml' 2>/dev/null; then
        check "yaml .forgejo/workflows/module-release.yml" python3 -I -c 'import sys,yaml;yaml.safe_load(open(sys.argv[1]))' \
            "$ROOT/.forgejo/workflows/module-release.yml"
    else
        skipped "yaml .forgejo/workflows/module-release.yml (no python3 yaml)"
    fi
fi

# ---------------------------------------------------------------------------
# service.sh self-check after a Play Store start, started here and checked at
# the end of this file (the watcher's first scan comes 30 s after its start).
# Inotify: a status event runs `play-detach check` about 3 s later, again a
# few seconds later while the result of that start is not saved, then no
# more. Without inotifyd (3 s check): a changed status file runs `check`.
# The fake play-detach logs each call; its second check saves the result.
# ---------------------------------------------------------------------------

WS=$WORK/watch-check
mkdir -p "$WS/stubs" "$WS/ino/mod" "$WS/ino/data" "$WS/poll/mod" "$WS/poll/data"
# busybox inotifyd that sends one status event, then stays alive (no more
# events) while the fake module folder exists
cat >"$WS/stubs/busybox" <<'STUB'
#!/bin/sh
case "$1" in
    --list) echo inotifyd ;;
    inotifyd)
        printf 'y\t%s\tstatus\n' "${4%:*}"
        i=0
        while [ -d "$PD_TEST_MOD" ] && [ $i -lt 90 ]; do sleep 1; i=$((i + 1)); done
        ;;
    *) exit 1 ;;
esac
STUB
mkdir -p "$WS/noino"
printf '#!/bin/sh\nexit 1\n' >"$WS/noino/busybox"
printf '#!/bin/sh\nexit 1\n' >"$WS/noino/toybox"
chmod 755 "$WS/stubs/busybox" "$WS/noino/busybox" "$WS/noino/toybox"
for leg in ino poll; do
    cp "$ROOT/module/service.sh" "$WS/$leg/mod/service.sh"
    printf 'loaded=1700000000 packages=1\n' >"$WS/$leg/data/status"
    # the second check saves the self-check result of that start
    printf '#!/bin/sh\necho "$1" >>"%s"\n[ "$1" != check ] || [ "$(grep -cx check "%s")" -lt 2 ] || echo "hook=ok api=36 at=1700000000" >"%s"\n' \
        "$WS/$leg/cli.log" "$WS/$leg/cli.log" "$WS/$leg/data/hook" >"$WS/$leg/mod/play-detach"
    chmod 755 "$WS/$leg/mod/play-detach"
done
WATCH_INO=
if "$SH" -c 'read -t 1 x </dev/null' 2>/dev/null || [ $? = 1 ]; then
    PATH="$WS/stubs:$STUBS:$PATH" PD_DATA_DIR=$WS/ino/data PD_TEST_MOD=$WS/ino/mod \
        "$SH" "$WS/ino/mod/service.sh" </dev/null >/dev/null 2>&1
    WATCH_INO=1
fi
PATH="$WS/noino:$STUBS:$PATH" PD_DATA_DIR=$WS/poll/data "$SH" "$WS/poll/mod/service.sh" </dev/null >/dev/null 2>&1
WATCH_START=$(date +%s)

# ---------------------------------------------------------------------------
# .forgejo/module-ci.sh release step, offline (local bare repo, curl stub)
# ---------------------------------------------------------------------------

# The fork releases above the upstream build it replaces, so root managers
# offer it as an update: released versionCode = module.prop's + offset, and
# module-ci.sh raises it above the update.json on main and the newest
# published release when it is not (tests/release.sh)
off=$(sed -n 's/^VERSION_CODE_OFFSET=//p' "$ROOT/.forgejo/module-ci.conf")
# 5: the fork already released versionCode 17 (module.prop 13 + 4), so the
# next release of the same upstream version must be above that
check "module-ci.conf: release versionCode above the last fork release" [ "${off:-0}" -ge 5 ]

if have bash && have git && have python3 && have unzip && have sha256sum; then
    mkdir -p "$WORK/release" "$STUBS/release"
    bash "$ROOT/tests/release.sh" "$ROOT" "$WORK/release" "$STUBS/release"
    rc=$?
    n=$(grep -c "^ok " "$WORK/release/results" 2>/dev/null)
    pass=$((pass + ${n:-0}))
    n=$(grep -c "^FAIL " "$WORK/release/results" 2>/dev/null)
    fail=$((fail + ${n:-0}))
    # a run that ended early (status not 0 and no FAIL line) has lost checks
    [ $rc = 0 ] || grep -q '^FAIL ' "$WORK/release/results" 2>/dev/null || no "module-ci release harness (exit $rc)"
else
    skipped "module-ci release (needs bash, git, python3, unzip, sha256sum)"
fi

# the job builds the dispatched commit even when main has moved since: the steps whose run text
# clones or calls `module-ci.sh build` run against a local bare repo whose main has a commit after
# BASE_SHA. The fixture's .forgejo/module-ci.sh is a marker script that records which commit's copy
# ran; the real pipeline is never reachable from here. Run blocks are read without PyYAML.
wf_dispatched() {
  _wf=$WORK/workflow
  mkdir -p "$_wf/job" "$_wf/forge/owner" "$_wf/seed/.forgejo" || return 1
  git init -q --bare "$_wf/forge/owner/repo.git" && git init -q "$_wf/seed" || return 1
  for _c in dispatched later-on-main; do
    printf '#!/bin/sh\necho "%s $*" >> "$MARKER_LOG"\n' "$_c" > "$_wf/seed/.forgejo/module-ci.sh"
    (cd "$_wf/seed" && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm "$_c") || return 1
    [ "$_c" = dispatched ] && _base=$(git -C "$_wf/seed" rev-parse HEAD)
  done
  git -C "$_wf/seed" push -q "$_wf/forge/owner/repo.git" HEAD:refs/heads/main || return 1
  python3 -I - "$ROOT/.forgejo/workflows/module-release.yml" > "$_wf/steps.sh" <<'PY'
import re, sys
steps, cur = [], None
for l in open(sys.argv[1]).read().split("\n"):
    if re.match(r"^      - name:", l):
        cur = {"run": [], "in": False}; steps.append(cur); continue
    if cur is None:
        continue
    if re.match(r"^        run: \|\s*$", l):
        cur["in"] = True; continue
    m = re.match(r"^        run: (.+)$", l)
    if m:
        cur["run"].append(m.group(1)); continue
    if cur["in"]:
        if l.startswith("          ") or not l.strip():
            cur["run"].append(l[10:])
        else:
            cur["in"] = False
for st in steps:
    text = "\n".join(st["run"])
    if "git clone" in text or "module-ci.sh build" in text:
        print("(\n" + text + "\n)")
PY
  : > "$_wf/marker.log"
  (cd "$_wf/job" && env SERVER_URL="file://$_wf/forge" REPOSITORY=owner/repo BASE_SHA="$_base" \
    MARKER_LOG="$_wf/marker.log" sh "$_wf/steps.sh") > "$_wf/out.log" 2>&1 || { tail -n 2 "$_wf/out.log"; return 1; }
  [ "$(git -C "$_wf/job/src" rev-parse HEAD)" = "$_base" ] && [ "$(cat "$_wf/marker.log")" = "dispatched build src" ] \
    || { echo "     ran: $(tr '\n' ';' < "$_wf/marker.log")"; return 1; }
}
if command -v python3 >/dev/null 2>&1 && command -v git >/dev/null 2>&1; then
  check "workflow: checkout and build use the dispatched commit after main moved" wf_dispatched
else
  skipped "workflow dispatched-commit check (needs python3 and git)"
fi

# One release at a time: the workflow's top-level concurrency group, with a
# running release never cancelled (whether the forge honours the key is not
# testable here). Read with awk, so every shell leg runs it.
wf_concurrency() {
    awk '/^concurrency:/ { c = 1; next }
        c && /^[^ #]/ { c = 0 }
        c && /^  group: *[^ ]/ { g = 1 }
        c && /^  cancel-in-progress: *false *$/ { k = 1 }
        END { exit !(g && k) }' "$ROOT/.forgejo/workflows/module-release.yml"
}
check "workflow: concurrency group set, a running release not cancelled" wf_concurrency

# ---------------------------------------------------------------------------
# Hook undone after the self-check stored ok for this Play Store start
# (fake_proc, fp_sum, LOGSTUB and the logcat stub come from tests/run.sh)
# ---------------------------------------------------------------------------

fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
rm -rf "$C/proc"
fake_proc "$C/proc" hooked 7fd0600000
PD_PROC=$C/proc pd status
check "late undo: first read with the hook in place = ok" out_has "hook=ok"
rm -f "$LOGSTUB"
PD_PROC=$C/proc pd status
check "late undo: next read, hook still in place = ok (log not read again)" out_has "hook=ok"
rm -rf "$C/proc"
fake_proc "$C/proc" reverted 7fd0600000
PD_PROC=$C/proc pd status
check "late undo: hook undone later in the same start = reverted" out_has "hook=reverted"
check "late undo: reverted stored for this start" grep -q "^hook=reverted api=36 at=$now\$" "$PD_DATA_DIR/hook"
PD_PROC=$C/proc pd check
PD_PROC=$C/proc pd check
check "late undo: one Zygisk notification" [ "$(grep -c 'your Zygisk undid its hook' "$WORK/calls.log")" = 1 ]
rm -rf "$C/proc"
mkdir -p "$C/proc"
PD_PROC=$C/proc pd status
check "late undo: Play Store closed, stays reverted" out_has "hook=reverted"

# A Play Store process that ends while its memory is read: the first
# libbinder mapping gives bytes, the page with the hook pointer does not.
# That is a doubt, never "reverted": on the first read of a start and on a
# read with ok stored.
for base in 0 7fd0600000; do
    fresh
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
    rm -rf "$C/proc"
    fake_proc "$C/proc" hooked "$base"
    : >"$C/proc/1234/mem"
    dd if=/dev/zero of="$C/proc/1234/mem" bs=1 count=1 seek="$(fp_sum 0x11fff dec)" conv=notrunc 2>/dev/null
    PD_PROC=$C/proc pd status
    check "ended mid-read: first read of the start = ok (base $base)" out_has "hook=ok"
    rm -f "$LOGSTUB"
    PD_PROC=$C/proc pd status
    check "ended mid-read: read with ok stored = ok (base $base)" out_has "hook=ok"
done

# ---------------------------------------------------------------------------
# Lines and processes of other apps. Any app can log with the PlayDetach tag
# and give a process the Play Store's name; the self-check uses only lines
# of root (the module logs as root) or of the Play Store's uid, and only
# processes that run as the Play Store. The uid comes from scan (dumpsys).
# ---------------------------------------------------------------------------

# logcat: with "-v uid" the lines of $LOGSTUB_UID ("<time> <uid> <pid> <tid>
# <level> <tag>: <text>"), without it the same lines without the uid column;
# else $LOGSTUB as before
stub logcat <<EOF2
if [ -f "\$LOGSTUB_UID" ]; then
    case " \$* " in
        *" uid "*) cat "\$LOGSTUB_UID" ;;
        *) awk '{ \$2 = ""; sub(/  /, " "); print }' "\$LOGSTUB_UID" ;;
    esac
    exit 0
fi
[ -f "$LOGSTUB" ] && cat "$LOGSTUB"
EOF2
export LOGSTUB_UID="$WORK/logcat-uid"
# dumpsys: the Play Store's uid line when PD_TEST_STORE_UID is set
stub dumpsys <<'EOF2'
echo "    versionCode=84021 minSdk=29 targetSdk=35"
echo "    versionName=44.1.20-31"
[ -z "$PD_TEST_STORE_UID" ] || echo "    userId=$PD_TEST_STORE_UID"
EOF2
own_case() { # own_case <store file uid or ""> <log lines...>: a start now, its log
    fresh
    mkdir -p "$C/noproc"
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "code=84021 name=44.1.20-31 changed=0${1:+ uid=$1}" >"$PD_DATA_DIR/store"
    shift
    : >"$LOGSTUB_UID"
    for l; do echo "$now.$l" >>"$LOGSTUB_UID"; done
    PD_PROC=$C/noproc pd status
}
own_case 10123 "100  root  1234  1234 E PlayDetach: libbinder.so is not mapped" \
    "200 10999  6666  6666 I PlayDetach: active in Play Store, 1 package(s) detached, API 36"
check "other app's log line: a later 'active' line of another app hides no failure" out_has "hook=binder"
own_case 10123 "100  root  1234  1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" \
    "200 1010999 6666  6666 E PlayDetach: PLT hook on IPCThreadState::transact failed"
check "other app's log line: a later error line of another app makes no false failure" out_has "hook=ok"
PD_PROC=$C/noproc pd check
check "other app's log line: no 'does not work' notification" not grep -q 'does not work' "$WORK/calls.log"
own_case 10123 "100  root  1234  1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" \
    "200 1010123 6666  6666 E PlayDetach: PLT hook on IPCThreadState::transact failed"
check "log line of the Play Store's uid (other user) counts" out_has "hook=plt"
own_case "" "100  root  1234  1234 E PlayDetach: libbinder.so is not mapped" \
    "200 10999  6666  6666 I PlayDetach: active in Play Store, 1 package(s) detached, API 36"
check "log lines, Play Store uid not known yet: the last line decides, as before" out_has "hook=ok"
rm -f "$LOGSTUB_UID"

# A process of another app named com.android.vending, read before the real
# Play Store (whose hook was undone), must not hide the undo
fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "code=84021 name=44.1.20-31 changed=0 uid=10123" >"$PD_DATA_DIR/store"
echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
rm -rf "${C:?}/proc" "${C:?}/proc2"
fake_proc "$C/proc" reverted
printf 'Name:\tcom.android.vending\nUid:\t10123\t10123\t10123\t10123\n' >"$C/proc/1234/status"
fake_proc "$C/proc2" hooked
mv "$C/proc2/1234" "$C/proc/1111"
printf 'Name:\tcom.android.vending\nUid:\t10999\t10999\t10999\t10999\n' >"$C/proc/1111/status"
PD_PROC=$C/proc pd status
check "other app's process with the Play Store's name: the undone hook is found" out_has "hook=reverted"
rm -f "$LOGSTUB"
rm -rf "${C:?}/proc2"

# A process whose status cannot be read (gone, or not a file), Play Store
# uid known: it is taken as the Play Store, as before, so its undone hook
# is found
for how in missing folder; do
    fresh
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "code=84021 name=44.1.20-31 changed=0 uid=10123" >"$PD_DATA_DIR/store"
    echo "$now.100 1234 1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$LOGSTUB"
    rm -rf "${C:?}/proc"
    fake_proc "$C/proc" reverted
    [ "$how" = folder ] && mkdir "$C/proc/1234/status"
    PD_PROC=$C/proc pd status
    check "process status $how, Play Store uid known: the undone hook is found" out_has "hook=reverted"
    rm -f "$LOGSTUB"
done

# pidof names a process of another app: it is not the running Play Store
# (here the test's shell plays it, with its real uid from /proc)
stub pidof <<'EOF2'
[ -n "$PD_TEST_PIDOF" ] && { echo "$PD_TEST_PIDOF"; exit 0; }
exit 1
EOF2
my_uid=$(sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' /proc/$$/status)
fresh
pd add com.example.app
touch -t 200001010000 "$PD_DATA_DIR/detach.list"
echo "loaded=946000000 packages=1" >"$PD_DATA_DIR/status"
echo "hook=unknown api=0 at=946000000" >"$PD_DATA_DIR/hook"
echo "code=84021 name=44.1.20-31 changed=0 uid=$((my_uid % 100000 + 1))" >"$PD_DATA_DIR/store"
PD_TEST_PIDOF=$$ pd status
check "pidof names another app's process: not taken for the Play Store" grep -qx not_loaded=0 "$C/out"
echo "code=84021 name=44.1.20-31 changed=0 uid=$my_uid" >"$PD_DATA_DIR/store"
PD_TEST_PIDOF=$$ pd status
check "pidof names a process of the Play Store's uid: running without the module" grep -qx not_loaded=1 "$C/out"

# scan saves the Play Store's uid, also into a store file of an older
# version that has none (same version: nothing else changes)
fresh
echo "code=84021 name=44.1.20-31 changed=0" >"$PD_DATA_DIR/store"
PD_TEST_STORE_UID=10123 pd scan
check "scan: the Play Store's uid saved into an older store file" grep -qx "code=84021 name=44.1.20-31 changed=0 uid=10123" "$PD_DATA_DIR/store"
pd status
check "status: the Play Store's uid" grep -qx store_uid=10123 "$C/out"

# ---------------------------------------------------------------------------
# autodetach on: only apps installed from then on are detached automatically.
# The apps installed now are remembered under the scan lock before the flag
# is set (a scan running meanwhile would take them for new ones); when they
# cannot be remembered, nothing is turned on.
# ---------------------------------------------------------------------------

ad_apps() { # ad_apps <package...>: the user apps pm lists, sideloaded
    for p; do echo "package:$p  installer=com.google.android.packageinstaller"; done >"$PD_TEST_PM"
}
fresh
ad_apps com.example.old
pd scan
ad_apps com.example.old com.example.new
mkdir "$PD_DATA_DIR/scan.lock"
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autodetach on >"$C/ad.out" 2>&1 &
adpid=$!
sleep 1
check "autodetach on while a scan runs: not on before the scan ends" [ ! -e "$PD_DATA_DIR/auto-detach" ]
rmdir "$PD_DATA_DIR/scan.lock"
wait "$adpid"
check "autodetach on while a scan runs: on once the scan ended" \
    sh -c '[ "$1" = 0 ] && grep -qx "Auto-detach: on" "$2" && [ -e "$3" ]' sh $? "$C/ad.out" "$PD_DATA_DIR/auto-detach"
pd scan
check "autodetach on while a scan runs: an app installed before is not detached" list_is ""
check "autodetach on while a scan runs: no scan lock left" [ ! -e "$PD_DATA_DIR/scan.lock" ]

fresh
ad_apps com.example.old
pd scan
ad_apps com.example.old com.example.new
(PD_TEST_PM_FAIL=1; export PD_TEST_PM_FAIL; pd autodetach on)
check "autodetach on, installed apps unreadable: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
pd scan
check "autodetach on, installed apps unreadable: an app installed before is not detached" list_is ""
pd autodetach on
ad_apps com.example.old com.example.new com.example.newer
(PD_TEST_PM_FAIL=1; export PD_TEST_PM_FAIL; pd autodetach on)
check "autodetach on again, installed apps unreadable: exit 1, stays on" sh -c '[ "$1" = 1 ] && [ -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
# pm lists no user app (the package manager is not ready): no snapshot
fresh
"$REAL_RM" -f "$PD_TEST_PM"
pd autodetach on
check "autodetach on, no installed app listed: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
# the remembered apps cannot be renamed into place: no snapshot either, and
# the old one is kept
failing fail-mv mv
fresh
ad_apps com.example.old
pd scan
ad_apps com.example.old com.example.new
# (ahead of $STUBS, whose mv would come first through pd)
PATH="$STUBS/fail-mv:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autodetach on >"$C/out" 2>"$C/err"
check "autodetach on, remembered apps not saved: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
check "autodetach on, remembered apps not saved: old ones kept, no temporary file" \
    sh -c '[ "$(cat "$1/seen.list")" = com.example.old ] && [ -z "$(ls "$1" | grep "\.tmp\.")" ]' sh "$PD_DATA_DIR"

# A scan that does not end: autodetach on gives up, turns nothing on and
# leaves the scan's lock alone
fresh
ad_apps com.example.old
mkdir "$PD_DATA_DIR/scan.lock"
pd autodetach on
check "autodetach on, scan lock held: exit 1, not on" sh -c '[ "$1" = 1 ] && [ ! -e "$2" ]' sh $? "$PD_DATA_DIR/auto-detach"
check "autodetach on, scan lock held: the error says why" err_has "a scan is running, try again"
check "autodetach on, scan lock held: the lock left alone" [ -d "$PD_DATA_DIR/scan.lock" ]
rmdir "$PD_DATA_DIR/scan.lock"

# play-detach scan: a scan that stopped (the installed apps or seen.list
# cannot be read; the watcher tries again) exits 1 and never says done; a
# normal scan still says done
fresh
ad_apps com.example.old
pd autodetach on
PATH="$STUBS/fail-grepq:$PATH" pd scan
check "scan, seen.list unreadable: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"
(PD_TEST_PM_FAIL=1; export PD_TEST_PM_FAIL; pd scan)
check "scan, installed apps unreadable: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"
pd scan
check "scan after the stopped ones: exit 0, done" sh -c '[ "$1" = 0 ] && grep -q "Scan done" "$2"' sh $? "$C/out"
"$REAL_RM" -f "$PD_TEST_PM"
pd scan
check "scan, no installed app listed: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"

# ---------------------------------------------------------------------------
# A scan that cannot change the list (full, or busy for the whole wait)
# does not remember the new apps: they stay new, and a later scan detaches
# them once it can
# ---------------------------------------------------------------------------

fresh
ad_apps com.example.old
pd autodetach on
i=0
while [ $i -lt 2048 ]; do echo "com.example.f$i"; i=$((i + 1)); done >"$PD_DATA_DIR/detach.list"
ad_apps com.example.old com.example.new
pd scan
check "scan, list full: exit 1, not done" sh -c '[ "$1" = 1 ] && ! grep -q "Scan done" "$2"' sh $? "$C/out"
check "scan, list full: the new app not remembered, no temporary file" \
    sh -c '[ "$(cat "$1/seen.list")" = com.example.old ] && [ -z "$(ls "$1" | grep "\.tmp\.")" ]' sh "$PD_DATA_DIR"
grep -vx com.example.f0 "$PD_DATA_DIR/detach.list" >"$C/list"
cat "$C/list" >"$PD_DATA_DIR/detach.list"
pd scan
check "scan, list full: detached once there is room" sh -c '[ "$1" = 0 ] && grep -qx com.example.new "$2"' sh $? "$PD_DATA_DIR/detach.list"
# the list lock stays busy (its 10 s wait)
fresh
ad_apps com.example.old
pd autodetach on
ad_apps com.example.old com.example.new
mkdir "$PD_DATA_DIR/list.lock"
pd scan
check "scan, list busy: exit 1, the new app not remembered, no temporary file" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2/seen.list")" = com.example.old ] && [ -z "$(ls "$2" | grep "\.tmp\.")" ]' sh $? "$PD_DATA_DIR"
check "scan, list busy: the lock left alone" [ -d "$PD_DATA_DIR/list.lock" ]
rmdir "$PD_DATA_DIR/list.lock"
pd scan
check "scan, list busy: detached once the list is free" sh -c '[ "$1" = 0 ] && grep -qx com.example.new "$2"' sh $? "$PD_DATA_DIR/detach.list"

# ---------------------------------------------------------------------------
# src/zygisk/main.cpp detach core: the list parser (parseList, isDetached,
# countEntries) and the binder check (ParcelReader, maybeDetach), copied out
# of the real main.cpp with the constants and globals they use and built
# with the host C++ compiler (tests/native_detach.cpp); the module build is
# untouched
# ---------------------------------------------------------------------------

if have c++; then
    ND=$WORK/native-detach
    mkdir -p "$ND"
    awk '/^constexpr /; /^struct Pkg \{/, /^};/; /^char\* g_listBuf/, /^size_t g_pkgCount/
        /^bool isPkgChar\(/, /^}/; /^void parseList\(/, /^}/; /^bool isDetached\(/, /^}/
        /^size_t countEntries\(/, /^}/; /^struct RawParcel \{/, /^};/; /^class ParcelReader \{/, /^};/
        /^using TransactFn/, /^bool g_checkSyst/; /^void maybeDetach\(/, /^}/' \
        "$ROOT/src/zygisk/main.cpp" >"$ND/detach_functions.inc"
    if [ "$(grep -c -e '^void parseList(' -e '^bool isDetached(' -e '^size_t countEntries(' \
        -e '^class ParcelReader {' -e '^void maybeDetach(' "$ND/detach_functions.inc")" = 5 ] &&
        c++ -std=c++20 -Wall -Wextra -Wno-unused -I "$ND" -o "$ND/native_detach" "$ROOT/tests/native_detach.cpp" >"$ND/build.log" 2>&1; then
        "$ND/native_detach" >"$ND/out" 2>&1
        nrc=$?
        while read -r r n; do
            case "$r" in
                ok) ok "native detach: $n" ;;
                FAIL) no "native detach: $n" ;;
            esac
        done <"$ND/out"
        grep -q '^ok parcel API 30+: a detached app is blanked$' "$ND/out" || no "native detach: test ran"
        [ "$nrc" = 0 ] || grep -q '^FAIL' "$ND/out" || no "native detach: test ended with $nrc"
    else
        sed 's/^/    /' "$ND/build.log" 2>/dev/null
        no "native detach: the detach functions copied out of main.cpp and built"
    fi
else
    skipped "native detach (no c++)"
fi

# The companion (root) sends the list and writes the status only for the
# Play Store's own uid: any app can name a process com.android.vending.
# companionHandler and its helpers are copied out of the real main.cpp and
# built with the host C++ compiler (tests/native_companion.cpp)
if have c++; then
    NC=$WORK/native-companion
    mkdir -p "$NC/run"
    awk '/^bool readAll\(/, /^}/; /^bool writeAll\(/, /^}/; /^size_t countEntries\(/, /^}/
        /^void writeStatus\(/, /^}/; /^bool storeUid\(/, /^}/; /^void companionHandler\(/, /^}/' \
        "$ROOT/src/zygisk/main.cpp" >"$NC/companion_functions.inc"
    if [ "$(grep -c -e '^bool readAll(' -e '^bool writeAll(' -e '^size_t countEntries(' \
        -e '^void writeStatus(' -e '^void companionHandler(' "$NC/companion_functions.inc")" = 5 ] &&
        c++ -std=c++20 -Wall -Wextra -Wno-unused -I "$NC" -o "$NC/native_companion" "$ROOT/tests/native_companion.cpp" >"$NC/build.log" 2>&1; then
        "$NC/native_companion" "$NC/run" >"$NC/out" 2>&1
        nrc=$?
        while read -r r n; do
            case "$r" in
                ok) ok "native companion: $n" ;;
                FAIL) no "native companion: $n" ;;
            esac
        done <"$NC/out"
        grep -q '^ok the Play Store.s process gets the list$' "$NC/out" || no "native companion: test ran"
        [ "$nrc" = 0 ] || grep -q '^FAIL' "$NC/out" || no "native companion: test ended with $nrc"
    else
        sed 's/^/    /' "$NC/build.log" 2>/dev/null
        no "native companion: the companion functions copied out of main.cpp and built"
    fi
else
    skipped "native companion (no c++)"
fi

# ---------------------------------------------------------------------------
# Self-check and status: the step read from the module's log line, "unknown"
# once no line came for a minute, each status line, and the notification for
# a failed step (once per step, again after the module worked)
# ---------------------------------------------------------------------------

# pidof that prints $PD_TEST_PIDOF when set (a running Play Store)
stub pidof <<'EOF2'
[ -n "$PD_TEST_PIDOF" ] && { echo "$PD_TEST_PIDOF"; exit 0; }
exit 1
EOF2
for c in "api:E PlayDetach: unsupported Android API level 28" \
    "field:E PlayDetach: field TRANSACTION_getApplicationEnabledSetting not found" \
    "binder:E PlayDetach: libbinder.so is not mapped" \
    "plt:E PlayDetach: PLT hook on IPCThreadState::transact failed" \
    "list:E PlayDetach: could not read the detach list from the companion"; do
    fresh
    pd add com.example.app
    now=$(date +%s)
    echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
    echo "$now.100 1234 1234 ${c#*:}" >"$LOGSTUB"
    pd status
    check "status: log line '${c#*: }' = step ${c%%:*}" sh -c 'grep -qx "hook=$2" "$1" && grep -qx "Problem: the module could not start in the Play Store (step: $2)." "$1"' sh "$C/out" "${c%%:*}"
done
rm -f "$LOGSTUB"
# No module line: nothing is stored during the first minute after the
# start, then "unknown", so the log is not read again
fresh
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
pd status
check "status: no log line yet, nothing stored" sh -c 'grep -qx hook=unknown "$1" && [ ! -e "$2" ]' sh "$C/out" "$PD_DATA_DIR/hook"
echo "loaded=$((now - 100)) packages=1" >"$PD_DATA_DIR/status"
pd status
check "status: no log line after a minute, unknown stored" grep -qx "hook=unknown api=0 at=$((now - 100))" "$PD_DATA_DIR/hook"

# The status lines (the self-check result of the start is stored, no Play
# Store process in the fake /proc)
status_line() { # status_line <expected line>: pd status prints it
    PD_PROC=$C/noproc pd status && grep -qxF -- "$1" "$C/out"
}
fresh
mkdir -p "$C/noproc"
pd add com.example.app
pd status
check "status: no Play Store start yet" status_line "The Play Store has not loaded the list yet."
lt=$(stat -c %Y "$PD_DATA_DIR/detach.list")
echo "loaded=$lt packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=36 at=$lt" >"$PD_DATA_DIR/hook"
check "status: started after the list was saved = active" status_line "Active: the Play Store uses the current list."
echo "loaded=$((lt - 100)) packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=36 at=$((lt - 100))" >"$PD_DATA_DIR/hook"
check "status: list saved after the start = applies at the next start" status_line "The list changed, it applies when the Play Store opens."
echo "code=84021 name=44.1 changed=$((lt - 50))" >"$PD_DATA_DIR/store"
check "status: Play Store updated after the start" status_line "The Play Store was updated, the module is checked when it opens."
check "status: Play Store version and update time" sh -c 'grep -qx store_version=44.1 "$1" && grep -qx "store_changed=$2" "$1"' sh "$C/out" "$((lt - 50))"
# A Play Store that runs (here: this test's shell) and started after the
# list was saved, with no module report from that start: not loaded
fresh
pd add com.example.app
touch -t 200001010000 "$PD_DATA_DIR/detach.list"
echo "loaded=946000000 packages=1" >"$PD_DATA_DIR/status"
echo "hook=unknown api=0 at=946000000" >"$PD_DATA_DIR/hook"
PD_TEST_PIDOF=$$ pd status
check "status: Play Store running without the module = not loaded" sh -c 'grep -qx not_loaded=1 "$1" && grep -qxF "Problem: the module did not load in the running Play Store. Is Zygisk active?" "$1"' sh "$C/out"
pd status
check "status: no Play Store running = not_loaded 0" grep -qx not_loaded=0 "$C/out"

# The notification for a failed step: once per step, and again after the
# module worked in between
fresh
mkdir -p "$C/noproc"
pd add com.example.app
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
step_notes() { grep -c "^su 2000 -c cmd notification post.*(step: $1)" "$WORK/calls.log"; }
echo "hook=field api=0 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: a failed step is notified" [ "$(step_notes field)" = 1 ]
PD_PROC=$C/noproc pd check
check "check: the same step is not notified again" [ "$(step_notes field)" = 1 ]
echo "hook=plt api=0 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: another step is notified" [ "$(step_notes plt)" = 1 ]
echo "hook=ok api=36 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: working again clears the note" [ ! -e "$PD_DATA_DIR/notified" ]
echo "hook=plt api=0 at=$now" >"$PD_DATA_DIR/hook"
PD_PROC=$C/noproc pd check
check "check: the step after the module worked is notified again" [ "$(step_notes plt)" = 2 ]

# ---------------------------------------------------------------------------
# post-fs-data.sh: on Magisk the Play Store leaves the DenyList (Zygisk does
# not load modules into apps on it); KernelSU and APatch have none
# ---------------------------------------------------------------------------

for mgr in magisk KSU APATCH; do
    fresh
    case "$mgr" in
        magisk) (unset KSU APATCH; PATH="$STUBS:$PATH" "$SH" "$ROOT/module/post-fs-data.sh") ;;
        KSU) PATH="$STUBS:$PATH" KSU=true "$SH" "$ROOT/module/post-fs-data.sh" ;;
        APATCH) PATH="$STUBS:$PATH" APATCH=true "$SH" "$ROOT/module/post-fs-data.sh" ;;
    esac
    if [ "$mgr" = magisk ]; then
        check "post-fs-data: Magisk, Play Store removed from the DenyList" grep -qx 'magisk --denylist rm com.android.vending' "$WORK/calls.log"
    else
        check "post-fs-data: $mgr, Magisk not called" not grep -q '^magisk' "$WORK/calls.log"
    fi
done

# ---------------------------------------------------------------------------
# autobackup: show, off (no automatic backup after a change), on (back on
# and saved right away), a wrong argument
# ---------------------------------------------------------------------------

fresh
AB=$PD_STORAGE/Play-Detach/play-detach-auto.txt
pd autobackup
check "autobackup: on by default, names the file" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Automatic backup: on, $3" ]' sh $? "$C/out" "$AB"
pd autobackup off
check "autobackup off: exit 0, says off" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Automatic backup: off" ]' sh $? "$C/out"
pd add com.example.app
check "autobackup off: a change saves no automatic backup" [ ! -e "$AB" ]
pd autobackup
check "autobackup: off is remembered" grep -qx "Automatic backup: off" "$C/out"
pd autobackup on
check "autobackup on: exit 0, says on" sh -c '[ "$1" = 0 ] && grep -qx "Automatic backup: on, $3" "$2"' sh $? "$C/out" "$AB"
check "autobackup on: the list is saved right away" grep -qx com.example.app "$AB"
pd autobackup maybe
check "autobackup: a wrong argument is refused" sh -c '[ "$1" = 1 ] && grep -qF "use: autobackup [on|off]" "$2"' sh $? "$C/err"
# the setting cannot be changed: exit 1 with the setting named, and it
# stays as it was (the WebUI puts its switch back on exit 1)
failing fail-rm rm
failing fail-touch touch
pd autobackup off
PATH="$STUBS/fail-rm:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autobackup on >"$C/out" 2>"$C/err"
check "autobackup on, flag not removed: exit 1, stays off" \
    sh -c '[ "$1" = 1 ] && grep -qF "autobackup on: cannot remove" "$2" && [ -e "$3" ]' sh $? "$C/err" "$PD_DATA_DIR/no-auto-backup"
pd autobackup on
PATH="$STUBS/fail-touch:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autobackup off >"$C/out" 2>"$C/err"
check "autobackup off, flag not written: exit 1, stays on" \
    sh -c '[ "$1" = 1 ] && grep -qF "autobackup off: cannot write" "$2" && [ ! -e "$3" ]' sh $? "$C/err" "$PD_DATA_DIR/no-auto-backup"
: >"$PD_DATA_DIR/auto-detach"
PATH="$STUBS/fail-rm:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autodetach off >"$C/out" 2>"$C/err"
check "autodetach off, flag not removed: exit 1, stays on" \
    sh -c '[ "$1" = 1 ] && grep -qF "autodetach off: cannot remove" "$2" && [ -e "$3" ]' sh $? "$C/err" "$PD_DATA_DIR/auto-detach"
"$REAL_RM" -f "$PD_DATA_DIR/auto-detach"

# ---------------------------------------------------------------------------
# Installer language: the one chosen in the WebUI (lang file), else the
# phone's (system_locales, then persist.sys.locale); its messages and the
# module description in the root manager follow it, and the description is
# the one the WebUI writes (module_description in i18n.js)
# ---------------------------------------------------------------------------

# settings and getprop that answer a locale when asked to
stub settings <<'EOF2'
[ "$*" = "get system system_locales" ] && [ -n "$PD_TEST_LOCALES" ] && echo "$PD_TEST_LOCALES"
exit 0
EOF2
stub getprop <<'EOF2'
case "$1" in
    sys.boot_completed) echo 1 ;;
    persist.sys.locale) [ -z "$PD_TEST_PROP_LOCALE" ] || echo "$PD_TEST_PROP_LOCALE" ;;
esac
exit 0
EOF2
# lang_case <lang file or -> <system_locales> <persist.sys.locale> <expected en|ru|zh>
lang_case() {
    fresh
    [ "$1" = - ] || echo "$1" >"$PD_DATA_DIR/lang"
    (
        PD_TEST_LOCALES=${2#-} PD_TEST_PROP_LOCALE=${3#-}
        export PD_TEST_LOCALES PD_TEST_PROP_LOCALE
        install_module
    )
    case "$4" in
        en) line="Stops Play Store updates for the apps you choose" ;;
        ru) line="Не даёт Play Маркету обновлять выбранные приложения" ;;
        zh) line="阻止 Play 商店更新你选择的应用" ;;
    esac
    desc=$(sed -n 's/^description=//p' "$C/mp/module.prop")
    if [ "$4" = en ]; then want=$(sed -n 's/^description=//p' "$ROOT/module/module.prop"); else
        want=$(awk -v l="$4" '$0 ~ "^  const " l " = \\{" { in_l = 1 } in_l && /^    module_description: "/ { sub(/^    module_description: "/, ""); sub(/",$/, ""); print; exit }' "$ROOT/module/webroot/i18n.js")
    fi
    check "install language ($1, $2, $3): messages in $4" grep -qxF "  $line" "$C/install.log"
    check "install language ($1, $2, $3): description in $4" sh -c '[ -n "$1" ] && [ "$1" = "$2" ]' sh "$desc" "$want"
}
lang_case ru en-US - ru
lang_case zh - - zh
lang_case en zh-CN - en
lang_case - zh-CN,en-US - zh
lang_case - null ru-RU ru
lang_case xx en-US - en

# ---------------------------------------------------------------------------
# Messages of add, remove and import say what happened: an app already
# detached, one that was not on the list, import without a file (the exit
# status and the list change stay as before)
# ---------------------------------------------------------------------------

fresh
pd add com.example.a
pd add com.example.a com.example.b
check "add: already detached is said, the new one detached" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Already detached: com.example.a
Detached: com.example.b" ]' sh $? "$C/out"
check "add: list after an already detached app" list_is "com.example.a
com.example.b"
pd remove com.example.b com.example.x
check "remove: not on the list is said, the listed one re-attached" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Re-attached: com.example.b
Not on the list: com.example.x" ]' sh $? "$C/out"
check "remove: list after an app not on the list" list_is com.example.a
pd clear
pd remove com.example.a
check "remove from an empty list: not on the list" sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Not on the list: com.example.a" ]' sh $? "$C/out"
pd import
check "import without a file: usage, exit 1" sh -c '[ "$1" = 1 ] && grep -qxF "Error: use: import <file>" "$2"' sh $? "$C/err"

# ---------------------------------------------------------------------------
# The help page (module/webroot/help.html) shows an example of every command
# of `play-detach help`, in each language body (en, ru, zh)
# ---------------------------------------------------------------------------

fresh
pd help
help_cmds=$(awk '/^Commands:/ { on = 1; next } on && /^  [a-z]/ { print $1 }' "$C/out")
for l in en ru zh; do
    missing=$(awk -v l="$l" -v cmds="$help_cmds" '
        index($0, "data-body=\"" l "\"") { on = 1 }
        on { body = body "\n" $0 }
        on && /<\/main>/ { on = 0 }
        END {
            n = split(cmds, c, "\n")
            for (i = 1; i <= n; i++) if (c[i] != "" && index(body, "play-detach " c[i]) == 0) printf " %s", c[i]
        }' "$ROOT/module/webroot/help.html")
    check "help page ($l): every command of play-detach help has an example${missing:+ (missing$missing)}" \
        sh -c '[ -n "$1" ] && [ -z "$2" ]' sh "$help_cmds" "$missing"
done

# ---------------------------------------------------------------------------
# service.sh self-check (started at the top of this file): each wait ends as
# soon as its condition holds, or at its deadline
# ---------------------------------------------------------------------------

# wait_until <seconds since WATCH_START> <command...>
wait_until() {
    w_end=$1
    shift
    while ! "$@" && [ $(($(date +%s) - WATCH_START)) -lt "$w_end" ]; do sleep 1; done
}
checks_are() { [ "$(grep -cx check "$1" 2>/dev/null)" = "$2" ]; }
if [ -n "$WATCH_INO" ]; then
    wait_until 25 checks_are "$WS/ino/cli.log" 2
    check "service: a status event runs the self-check, again until its result is saved" checks_are "$WS/ino/cli.log" 2
    # the watcher's first scan (30 s after its start) comes after the time of a third check
    wait_until 60 grep -qx scan "$WS/ino/cli.log"
    check "service: the self-check stops once its result is saved" \
        sh -c 'grep -qx scan "$1" && [ "$(grep -cx check "$1")" = 2 ]' sh "$WS/ino/cli.log"
else
    skipped "service: self-check after a status event ($SH has no read -t)"
fi
wait_until 60 grep -qx check "$WS/poll/cli.log"
check "service without inotifyd: the status file runs the self-check" grep -qx check "$WS/poll/cli.log"
n_before=$(grep -cx check "$WS/poll/cli.log")
touch -d @1700000100 "$WS/poll/data/status"
wait_until 75 sh -c '[ "$(grep -cx check "$1")" -gt "$2" ]' sh "$WS/poll/cli.log" "$n_before"
check "service without inotifyd: a changed status file runs the self-check again" \
    sh -c '[ "$(grep -cx check "$1")" -gt "$2" ]' sh "$WS/poll/cli.log" "$n_before"
rm -rf "$WS/ino/mod" "$WS/poll/mod"
if have pgrep; then
    i=0
    while [ $i -lt 15 ] && pgrep -f "$WS/.*/mod/service.sh" >/dev/null; do
        sleep 1
        i=$((i + 1))
    done
    pkill -f "$WS/.*/mod/service.sh" 2>/dev/null
fi

# ---------------------------------------------------------------------------
# autoskip without an installer prints its usage (a bad name keeps its own
# error), and the usage names autoskip list
# ---------------------------------------------------------------------------

fresh
for a in add remove; do
    pd autoskip "$a"
    check "autoskip $a without an installer: usage, exit 1" \
        sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Error: use: autoskip [list|add|remove <installer>]" ]' sh $? "$C/err"
done
pd autoskip add 'bad name'
check "autoskip add with a bad name: its own error, exit 1" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Error: invalid installer name: '"'"'bad name'"'"'" ]' sh $? "$C/err"
pd autoskip frob
check "autoskip with a wrong argument: usage, exit 1" \
    sh -c '[ "$1" = 1 ] && grep -qxF "Error: use: autoskip [list|add|remove <installer>]" "$2"' sh $? "$C/err"
pd help
check "help: autoskip list is named" grep -qF 'autoskip [list|add|remove <installer>]' "$C/out"

# ---------------------------------------------------------------------------
# restore without a file and no play-detach-backup.txt: the error names the
# automatic backup when there is one (nothing is restored, the list stays)
# ---------------------------------------------------------------------------

fresh
pd add com.example.a
pd add com.example.b
AB=$PD_STORAGE/Play-Detach/play-detach-auto.txt
pd restore
check "restore without a file, only the automatic backup there: exit 1, list kept, the error names it" \
    sh -c '[ "$1" = 1 ] && grep -qF "(automatic backup: $3; restore it with: play-detach restore $3)" "$2"' sh $? "$C/err" "$AB"
check "restore without a file, only the automatic backup there: list kept" list_is "com.example.a
com.example.b"
rm -f "$AB"
pd restore
check "restore without a file, no backup at all: the plain error" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Error: backup not found: $3" ]' sh $? "$C/err" "$PD_STORAGE/Play-Detach/play-detach-backup.txt"
pd backup "$AB"
pd restore "$C/missing.txt"
check "restore of a named missing file: the plain error" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Error: backup not found: $3" ]' sh $? "$C/err" "$C/missing.txt"

# ---------------------------------------------------------------------------
# status: the active Zygisk (zygisk=), from the Zygisk modules, the SukiSU
# built-in Zygisk or Magisk's setting (PD_FS_ROOT stands for /, magisk is a stub)
# ---------------------------------------------------------------------------

FZ=$C/zroot
ZM=$FZ/data/adb/modules
mkdir -p "$C/zbin"
# (as pd, with the magisk stub of zbin before the one of the stubs)
zygisk_is() {
    PATH="$C/zbin:$STUBS:$PATH" PD_BB=1 PD_FS_ROOT=$FZ PD_PROC=$C/proc "$SH" "$ROOT/module/play-detach" status >"$C/out" 2>"$C/err"
    [ "$(sed -n 's/^zygisk=//p' "$C/out")" = "$1" ]
}
mkprop() { mkdir -p "$1" && printf '%b' "$2" >"$1/module.prop"; }
rm -rf "$FZ"
check "zygisk: nothing found = none" zygisk_is none
mkprop "$ZM/zygisksu" 'id=zygisksu\nname=Zygisk Next\nversion=9.0.1\n'
check "zygisk: zygisksu = the name and version of its module.prop" zygisk_is "Zygisk Next 9.0.1"
mkprop "$ZM/rezygisk" 'id=rezygisk\nname=ReZygisk\nversion=v9.0.2\nname=Other\n'
check "zygisk: rezygisk first, its first name and version" zygisk_is "ReZygisk v9.0.2"
touch "$ZM/rezygisk/disable"
check "zygisk: a disabled module is skipped" zygisk_is "Zygisk Next 9.0.1"
touch "$ZM/zygisksu/remove"
mkprop "$ZM/zygisknextsu" 'id=zygisknextsu\nversion=2\n'
check "zygisk: a module to be removed is skipped, one without a name = its id" zygisk_is zygisknextsu
rm -rf "$ZM"
mkdir -p "$FZ/data/adb/ksu"
touch "$FZ/data/adb/ksu/.builtin_zygisk"
check "zygisk: SukiSU built-in, no module.prop" zygisk_is "SukiSU built-in Zygisk"
mkprop "$FZ/data/system/nyazygisk" 'name=NeoZygisk\nversion=v9.0.3\n'
check "zygisk: SukiSU built-in, the nyazygisk module.prop" zygisk_is "SukiSU built-in Zygisk (NeoZygisk v9.0.3)"
mkprop "$FZ/data/adb/ksu/zygisk" 'name=ReZygisk\nversion=v9.0.4\n'
check "zygisk: SukiSU built-in, its staged module.prop first" zygisk_is "SukiSU built-in Zygisk (ReZygisk v9.0.4)"
rm -rf "$FZ"
printf '#!/bin/sh\n[ "$*" = "--sqlite SELECT value FROM settings WHERE key='"'"'zygisk'"'"'" ] && echo "value=$ZYGISK_SETTING"\n' >"$C/zbin/magisk"
chmod 755 "$C/zbin/magisk"
ZYGISK_SETTING=1
export ZYGISK_SETTING
check "zygisk: Magisk with Zygisk on" zygisk_is "Magisk Zygisk"
ZYGISK_SETTING=0
check "zygisk: Magisk with Zygisk off = none" zygisk_is none
unset ZYGISK_SETTING
rm -rf "$C/zbin"

# ---------------------------------------------------------------------------
# version: the version of the module.prop next to the command
# ---------------------------------------------------------------------------

pd version
check "version: exit 0, the version and versionCode of the module.prop next to it" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$(sed -n "s/^version=//p" "$3") (versionCode $(sed -n "s/^versionCode=//p" "$3"))" ]' \
    sh $? "$C/out" "$ROOT/module/module.prop"
mkdir -p "$C/noprop"
cp "$ROOT/module/play-detach" "$C/noprop/play-detach"
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$C/noprop/play-detach" version >"$C/out" 2>"$C/err"
check "version without a module.prop: exit 1 with an error naming it" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Error: cannot read the version from $3/module.prop" ]' sh $? "$C/err" "$C/noprop"

# ---------------------------------------------------------------------------
# build.sh: two builds of the same files give the same zip bytes, also with
# another umask and time zone (ndk-build is a stub that leaves a fixed library;
# the real library is not built here)
# ---------------------------------------------------------------------------

# (tests/release.sh runs this suite in a copy whose build.sh is a stub: skipped there)
if ! grep -q 'ndk-build' "$ROOT/build.sh"; then
    skipped "build.sh zip bytes (build.sh is a stub here)"
elif have bash && have zip && have python3; then
    mkdir -p "$C/rbndk"
    printf '#!/bin/sh\nfor a; do case "$a" in NDK_LIBS_OUT=*) o=${a#NDK_LIBS_OUT=} ;; esac; done\nmkdir -p "$o/arm64-v8a" && printf "library\\n" >"$o/arm64-v8a/libplay-detach.so"\n' >"$C/rbndk/ndk-build"
    chmod 755 "$C/rbndk/ndk-build"
    for n in 1 2; do
        rm -rf "$C/rb$n"
        mkdir -p "$C/rb$n"
        cp -R "$ROOT/module" "$ROOT/build.sh" "$ROOT/LICENSE" "$C/rb$n/"
        [ ! -f "$ROOT/NOTICE" ] || cp "$ROOT/NOTICE" "$C/rb$n/"
    done
    # the second build: group-writable files and a time zone 14 hours from UTC
    chmod -R g+w "$C/rb2/module"
    ANDROID_NDK_HOME="$C/rbndk" OUT_DIR="$C/rb1-out" bash "$C/rb1/build.sh" >"$C/rb1.log" 2>&1
    echo $? >"$C/rb1.rc"
    (umask 002 && ANDROID_NDK_HOME="$C/rbndk" OUT_DIR="$C/rb2-out" TZ=XYZ-14 bash "$C/rb2/build.sh") >"$C/rb2.log" 2>&1
    echo $? >"$C/rb2.rc"
    RBZ=$(cd "$C/rb1-out" 2>/dev/null && ls ./*.zip 2>/dev/null | head -n 1)
    check "build.sh: two builds pass" sh -c '[ "$(cat "$1/rb1.rc")" = 0 ] && [ "$(cat "$1/rb2.rc")" = 0 ] && [ -n "$2" ]' sh "$C" "$RBZ"
    check "build.sh: two builds of the same files give the same zip bytes" \
        python3 -I -c 'import sys;a,b=(open(p,"rb").read() for p in sys.argv[1:]);sys.exit(a!=b)' "$C/rb1-out/$RBZ" "$C/rb2-out/$RBZ"
    check "build.sh: entries in name order, one fixed time, modes 644 or 755, no extra attributes" \
        python3 -I -c '
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1]); i = z.infolist(); names = [x.filename for x in i]
ok = names == sorted(names, key=lambda n: n.encode()) and "module.prop" in names and "zygisk/arm64-v8a.so" in names
for x in i:
    mode = (x.external_attr >> 16) & 0o777
    ok = ok and x.date_time == (2000, 1, 1, 0, 0, 0) and not x.extra and mode in ((0o755,) if x.is_dir() else (0o644, 0o755))
sys.exit(not ok)' "$C/rb2-out/$RBZ"
    rm -rf "$C/rbndk" "$C/rb1" "$C/rb2" "$C/rb1-out" "$C/rb2-out"
else
    skipped "build.sh zip bytes (needs bash, zip and python3)"
fi
