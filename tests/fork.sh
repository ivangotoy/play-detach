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
# status: a file it reads that exists but cannot be read gives exit 1 with
# the error, every key is still printed; a saved self-check result that
# cannot be read is not written over
# (cat is built into mksh: a cat on PATH cannot fail there)
# ---------------------------------------------------------------------------

status_keys() { [ "$(grep -c '^[a-z_]*=' "$C/out")" = 16 ] && grep -qx detached=0 "$C/out"; }
fresh
rm -f "$LOGSTUB"
pd add com.example.app
echo "loaded=946000000 packages=1" >"$PD_DATA_DIR/status"
echo "hook=plt api=0 at=946000000" >"$PD_DATA_DIR/hook"
failing fail-listtr tr
PATH="$STUBS/fail-listtr:$PATH" PD_PROC=$C/noproc pd status
check "status, unreadable list: exit 1, the error" \
    sh -c '[ "$1" = 1 ] && grep -qxF "Error: cannot read $2/detach.list" "$3"' sh $? "$PD_DATA_DIR" "$C/err"
check "status, unreadable list: every key, detached=0" status_keys
PD_PROC=$C/noproc pd status
check "status, all files readable: exit 0" [ $? = 0 ]
failing fail-hookcat cat "$PD_DATA_DIR/hook"
failing fail-statuscat cat "$PD_DATA_DIR/status"
case "$("$SH" -c 'command -v cat')" in
    /*)
        PATH="$STUBS/fail-hookcat:$PATH" PD_PROC=$C/noproc pd status
        check "status, unreadable hook file: exit 1, the error" \
            sh -c '[ "$1" = 1 ] && grep -qxF "Error: cannot read $2/hook" "$3"' sh $? "$PD_DATA_DIR" "$C/err"
        check "status, unreadable hook file: hook=unknown" grep -qx hook=unknown "$C/out"
        check "status, unreadable hook file: the saved result stays" grep -qx "hook=plt api=0 at=946000000" "$PD_DATA_DIR/hook"
        PATH="$STUBS/fail-statuscat:$PATH" PD_PROC=$C/noproc pd status
        check "status, unreadable status file: exit 1, the error" \
            sh -c '[ "$1" = 1 ] && grep -qxF "Error: cannot read $2/status" "$3"' sh $? "$PD_DATA_DIR" "$C/err"
        check "status, unreadable status file: loaded=0" grep -qx loaded=0 "$C/out"
        ;;
    *) skipped "status, unreadable hook or status file (cat is a shell builtin)" ;;
esac

# ---------------------------------------------------------------------------
# autoskip: an auto-skip file that exists but cannot be read gives exit 1 with
# the error (a missing one is an empty list); add and remove print the new
# list from the staged file, and a failed change keeps the old list
# (cat is built into mksh: a cat on PATH cannot fail there)
# ---------------------------------------------------------------------------

fresh
pd autoskip
check "autoskip without a file: empty, exit 0" sh -c '[ "$1" = 0 ] && [ ! -s "$2" ] && [ ! -s "$3" ]' sh $? "$C/out" "$C/err"
printf 'com.example.inst\n' >"$PD_DATA_DIR/auto-skip"
failing fail-mv mv
# (ahead of $STUBS, whose mv would come first through pd)
PATH="$STUBS/fail-mv:$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" autoskip add com.example.more >"$C/out" 2>"$C/err"
check "autoskip add, failed rename: exit 1, nothing printed, list kept" \
    sh -c '[ "$1" = 1 ] && [ ! -s "$2" ] && [ "$(cat "$3")" = com.example.inst ]' sh $? "$C/out" "$PD_DATA_DIR/auto-skip"
failing fail-skipcat cat "$PD_DATA_DIR/auto-skip"
case "$("$SH" -c 'command -v cat')" in
    /*)
        for a in '' list; do
            PATH="$STUBS/fail-skipcat:$PATH" pd autoskip $a
            check "autoskip${a:+ $a}, unreadable file: the error, exit 1" \
                sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Error: cannot read $3/auto-skip" ]' sh $? "$C/err" "$PD_DATA_DIR"
        done
        PATH="$STUBS/fail-skipcat:$PATH" pd autoskip add com.example.more
        check "autoskip add, unreadable old list: cannot read, exit 1, list kept" \
            sh -c '[ "$1" = 1 ] && grep -qxF "Error: cannot read $2/auto-skip" "$3" && [ "$(cat "$2/auto-skip")" = com.example.inst ]' \
            sh $? "$PD_DATA_DIR" "$C/err"
        rm -f "$PD_DATA_DIR/auto-skip"
        PATH="$STUBS/fail-skipcat:$PATH" pd autoskip add com.example.more
        check "autoskip add, the list cannot be read back: the new list printed from the staged file" \
            sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = com.example.more ] && [ "$(cat "$3")" = com.example.more ]' \
            sh $? "$C/out" "$PD_DATA_DIR/auto-skip"
        ;;
    *) skipped "autoskip, unreadable file (cat is a shell builtin)" ;;
esac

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
# A change whose automatic backup cannot be saved (here a folder has its
# name): the change is kept, exit 0, and a warning names the file; once it
# can be saved again, no warning
# ---------------------------------------------------------------------------

fresh
AB=$PD_STORAGE/Play-Detach/play-detach-auto.txt
mkdir "$AB"
pd add com.example.app
check "automatic backup not saved: exit 0, the list changed, a warning names the file" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = com.example.app ] && [ "$(cat "$3")" = "Warning: the automatic backup could not be saved to $4" ]' \
    sh $? "$PD_DATA_DIR/detach.list" "$C/err" "$AB"
pd autobackup on
check "autobackup on, the backup not saved: exit 0, on, a warning names the file" \
    sh -c '[ "$1" = 0 ] && grep -qx "Automatic backup: on, $4" "$2" && [ "$(cat "$3")" = "Warning: the automatic backup could not be saved to $4" ]' \
    sh $? "$C/out" "$C/err" "$AB"
rmdir "$AB"
pd add com.example.two
check "automatic backup saved again: no warning, the copy has the list" \
    sh -c '[ "$1" = 0 ] && [ ! -s "$2" ] && grep -qx com.example.two "$3"' sh $? "$C/err" "$AB"

# ---------------------------------------------------------------------------
# set and import count each name once: a name given twice, or twice in the
# file, is detached once and counted once; import counts the file's names,
# not the list it was merged into
# ---------------------------------------------------------------------------

fresh
pd set com.example.b com.example.a com.example.b
check "set with a name given twice: the count is of the names detached" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Detached 2 package(s)" ]' sh $? "$C/out"
fresh
printf 'com.example.a\ncom.example.b\ncom.example.a\n' >"$C/dup.txt"
pd import "$C/dup.txt"
check "import of a file with a name twice: the count is of the names imported" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Imported 2 package(s)" ]' sh $? "$C/out"
fresh
pd add com.example.z
printf 'com.example.a\ncom.example.b\ncom.example.a\n' >"$C/dup.txt"
pd import "$C/dup.txt"
check "import onto a list with another app: the count is of the file's names, not the list" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Imported 2 package(s)" ]' sh $? "$C/out"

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
# The Termux command passes each argument as it was given. su (Magisk,
# KernelSU, APatch) joins the words after -c with spaces into one command
# line for root's sh, so a space, quote, $ or ; in an argument must reach
# that sh quoted. The su here does the same, with a command that prints its
# arguments in place of the module's; the command runs under sh, as in
# Termux (dash there and in the release build, whatever $SH is).
# ---------------------------------------------------------------------------

fresh
mkdir -p "$C/termux/bin" "$C/sujoin"
install_module
printf '#!/bin/sh\nfor a in "$@"; do printf "[%%s]\\n" "$a"; done\n' >"$C/sujoin/argv"
printf '#!/bin/sh\n[ "$1" = -c ] || exit 9\nshift\nc="$*"\ncase "$c" in /data/adb/modules/play-detach/play-detach*) ;; *) exit 9 ;; esac\nexec sh -c "'"'"'%s'"'"'${c#/data/adb/modules/play-detach/play-detach}"\n' \
    "$C/sujoin/argv" >"$C/sujoin/su"
"$REAL_CHMOD" 755 "$C/sujoin/argv" "$C/sujoin/su"
termux_pd() { PATH="$C/sujoin:$PATH" sh "$C/termux/bin/play-detach" "$@" >"$C/out" 2>"$C/err"; }
termux_pd backup "/sdcard/My list.txt"
check "Termux command: an argument with a space stays one argument" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$(printf "[backup]\n[/sdcard/My list.txt]")" ]' sh $? "$C/out"
termux_pd import "it's here.txt" '$HOME;*' '' 'a\b'
check "Termux command: quotes, \$, ;, *, a backslash and an empty argument reach the command as given" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$3" ]' sh $? "$C/out" "$(printf '[import]\n[%s]\n[%s]\n[]\n[%s]' "it's here.txt" '$HOME;*' 'a\b')"
termux_pd
check "Termux command without arguments: the command runs with none" sh -c '[ "$1" = 0 ] && [ ! -s "$2" ]' sh $? "$C/out"

# ---------------------------------------------------------------------------
# A command that leaves the list as it is (add of a listed app, remove of an
# unlisted one, set, import or restore of the same list, clear of an empty
# list) writes no list file and no history, makes no automatic backup and
# does not restart the Play Store; a real change still does all of that.
# (restart_store runs am in the background: each check waits a second first)
# ---------------------------------------------------------------------------

fresh
list_id() { stat -c %i.%Y "$PD_DATA_DIR/detach.list"; }
pd add com.example.app com.example.two
printf 'com.example.app\ncom.example.two\n' >"$C/same.txt"
sleep 1
id_before=$(list_id)
hist_before=$(wc -l <"$PD_DATA_DIR/history.log")
rm -f "$PD_STORAGE/Play-Detach/play-detach-auto.txt"
: >"$WORK/calls.log"
pd add com.example.app
check "add of a listed app: exit 0, Already detached" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Already detached: com.example.app" ]' sh $? "$C/out"
pd remove com.example.other
check "remove of an unlisted app: exit 0, Not on the list" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Not on the list: com.example.other" ]' sh $? "$C/out"
pd set com.example.two com.example.app
check "set of the same list: exit 0" [ $? = 0 ]
pd import "$C/same.txt"
check "import of listed apps only: exit 0" [ $? = 0 ]
pd restore "$C/same.txt"
check "restore of the same list: exit 0, Restored 2" sh -c '[ "$1" = 0 ] && grep -q "^Restored 2 package(s)" "$2"' sh $? "$C/out"
sleep 1
check "unchanged list: the list file is not written again" [ "$(list_id)" = "$id_before" ]
check "unchanged list: no history line" [ "$(wc -l <"$PD_DATA_DIR/history.log")" = "$hist_before" ]
check "unchanged list: no automatic backup written" [ ! -e "$PD_STORAGE/Play-Detach/play-detach-auto.txt" ]
check "unchanged list: the Play Store is not restarted" not grep -q '^am force-stop' "$WORK/calls.log"
pd add com.example.new
sleep 1
check "a real change after them: written, backed up, the Play Store restarted" \
    sh -c '[ "$(cat "$1")" != "$2" ] && [ -s "$3" ] && grep -q "^am force-stop com.android.vending" "$4"' \
    sh "$PD_DATA_DIR/detach.list" "com.example.app
com.example.two" "$PD_STORAGE/Play-Detach/play-detach-auto.txt" "$WORK/calls.log"
fresh
: >"$PD_DATA_DIR/detach.list"
: >"$WORK/calls.log"
pd clear
rc=$?
sleep 1
check "clear of an empty list: exit 0, no restart" \
    sh -c '[ "$1" = 0 ] && grep -qx "All apps re-attached" "$2" && ! grep -q "^am force-stop" "$3"' sh $rc "$C/out" "$WORK/calls.log"
echo com.example.app >"$PD_DATA_DIR/detach.list"
: >"$WORK/calls.log"
pd clear
rc=$?
sleep 1
check "clear of a non-empty list: exit 0, emptied, the Play Store restarted" \
    sh -c '[ "$1" = 0 ] && [ ! -s "$2" ] && grep -q "^am force-stop com.android.vending" "$3"' sh $rc "$PD_DATA_DIR/detach.list" "$WORK/calls.log"
# A scan that detaches a new app backs up and restarts the Play Store. When
# another command puts the same app on the list after the scan read it (here
# a tr that runs for the auto-skip read, between that read and the list
# lock), the list comes out the same: the app is remembered, no restart.
fresh
printf 'package:com.example.old  installer=com.android.vending\n' >"$PD_TEST_PM"
pd autodetach on
printf 'package:com.example.old  installer=com.android.vending\npackage:com.example.side  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
: >"$WORK/calls.log"
pd scan
rc=$?
sleep 1
check "scan that detaches a new app: exit 0, backed up, the Play Store restarted" \
    sh -c '[ "$1" = 0 ] && grep -qx com.example.side "$2" && grep -q "^am force-stop com.android.vending" "$3"' \
    sh $rc "$PD_STORAGE/Play-Detach/play-detach-auto.txt" "$WORK/calls.log"
fresh
printf 'package:com.example.old  installer=com.android.vending\n' >"$PD_TEST_PM"
pd autodetach on
pd autoskip add com.example.inst
printf 'package:com.example.old  installer=com.android.vending\npackage:com.example.side  installer=com.google.android.packageinstaller\n' >"$PD_TEST_PM"
mkdir -p "$STUBS/race-tr"
printf '#!/bin/sh\nif [ "$1" != -d ] && ! %s -qx com.example.side "$PD_DATA_DIR/detach.list" 2>/dev/null; then echo com.example.side >>"$PD_DATA_DIR/detach.list"; fi\nexec %s "$@"\n' \
    "$(command -v grep)" "$(command -v tr)" >"$STUBS/race-tr/tr"
"$REAL_CHMOD" 755 "$STUBS/race-tr/tr"
: >"$WORK/calls.log"
PATH="$STUBS/race-tr:$PATH" pd scan
rc=$?
sleep 1
check "scan, the new app put on the list meanwhile: exit 0, remembered, no restart" \
    sh -c '[ "$1" = 0 ] && grep -qx com.example.side "$2" && [ "$(cat "$3")" = com.example.side ] && ! grep -q "^am force-stop" "$4"' \
    sh $rc "$PD_DATA_DIR/seen.list" "$PD_DATA_DIR/detach.list" "$WORK/calls.log"

# ---------------------------------------------------------------------------
# The list the WebUI copies as text (listText, written by tests/webui.js)
# reads back with play-detach import
# ---------------------------------------------------------------------------

if have node; then
    fresh
    pd import "$WORK/webui/list-copy.txt"
    check "webui: the copied list imports back with play-detach import" \
        sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$(printf "com.android.sys\ncom.example.beta\ncom.example.gone")" ]' sh $? "$PD_DATA_DIR/detach.list"
else
    skipped "webui: the copied list imports back (no node)"
fi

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
