# Play Detach - fork-only tests, sourced by tests/run.sh at its end (uses its
# check/ok/no/skipped/have helpers and its ROOT, WORK, STUBS). They cover the
# fork's release pipeline (.forgejo/, tests/release.sh), build.sh and what the
# fork changed in the module, and stay in this file so tests/run.sh keeps
# nearly all of upstream's text. Checks that need a tool that is missing (bash,
# git, python3, unzip, sha256sum, zip, node, c++, setsid, unshare, pgrep) are
# skipped.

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
# service.sh self-check after a Play Store start, started here and checked
# after the help page rows (the watcher's first scan comes 30 s after its start).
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

status_keys() {
    for k in loaded loaded_packages list_changed detached hook api store_version store_changed store_uid \
        autodetach apps_changed history_changed boot store_started not_loaded zygisk; do
        [ "$(grep -c "^$k=" "$C/out")" = 1 ] || return 1
    done
    # list_loaded came later
    [ "$(grep '^[a-z_]*=' "$C/out" | grep -vc '^list_loaded=')" = 16 ] && grep -qx detached=0 "$C/out"
}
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

# ---------------------------------------------------------------------------
# The move from zygisk-detach: its list is taken over once, one bad entry
# does not stop the others, its files go only when the list has arrived, and
# the automatic backup lies in Play-Detach. The real customize.sh runs from a
# copy of module/ in which only the fixed folders /data/adb and /data/data
# point into the case folder.
# ---------------------------------------------------------------------------

# (move_phone runs in a pipeline: the folders of the case are named here)
fresh
MV_ROOT=$WORK/move
mkdir -p "$MV_ROOT"
cp -R "$ROOT/module" "$MV_ROOT/module"
for f in customize.sh play-detach; do
    sed -e "s|/data/adb|$WORK/case/adb|g" -e "s|/data/data|$WORK/case/dd|g" "$ROOT/module/$f" >"$MV_ROOT/module/$f"
done
# reached only when the script neither ended the installer nor set -e in it
printf '%s\n' 'case $- in *e*) ;; *) ui_print "the installer goes on" ;; esac' >>"$MV_ROOT/module/customize.sh"
MV_OLD=$WORK/case/adb/modules/zygisk-detach
MV_FILES=$WORK/case/adb/zygisk-detach
MV_AUTO=play-detach-auto.txt

# getevent -lq while a volume key is pressed and released (PD_TEST_KEY: up or
# down), or with no key at all; PD_TEST_KEY=end: the installer is killed while
# it waits for the key
stub getevent <<'STUB'
ev() { printf '/dev/input/event2: %-12.12s %-20.20s %-20.20s\n' "$@"; }
case "$PD_TEST_KEY" in
    up) k=KEY_VOLUMEUP ;;
    down) k=KEY_VOLUMEDOWN ;;
    end) kill -9 "$(cat "$PD_TEST_INSTALLER")"; exit 0 ;;
    *) exit 0 ;;
esac
ev EV_KEY "$k" DOWN
ev EV_SYN SYN_REPORT 00000000
ev EV_KEY "$k" UP
ev EV_SYN SYN_REPORT 00000000
STUB

# A phone with zygisk-detach and the list on stdin. Its command here keeps the
# names as text; like the real one, `detach list` makes its folder when it is
# missing, prints one name a line, prints nothing with status 0 when there is
# no list or an empty one, and only an error with status 1 for a damaged one.
move_phone() {
    fresh
    mkdir -p "$C/tmp" "$MV_OLD" "$MV_FILES"
    cat >"$MV_FILES/detach.bin"
    cat >"$MV_OLD/detach" <<STUB
#!/bin/sh
[ -d "$MV_FILES" ] || mkdir "$MV_FILES" || exit 101
[ "\$1" = list ] || { echo "Unexpected command: \$1" >&2; exit 1; }
[ -z "\$PD_TEST_LISTED" ] || rm -f "\$PD_TEST_LISTED"
[ -e "$MV_FILES/detach.bin" ] || exit 0
if [ "\$(cat "$MV_FILES/detach.bin")" = damaged ]; then
    echo "Corrupted detach.bin. Reset and try again." >&2
    exit 1
fi
cat "$MV_FILES/detach.bin"
STUB
    "$REAL_CHMOD" 755 "$MV_OLD/detach"
}
# move_install [up|down|end]: installs Play Detach, with that key when asked
move_install() {
    rm -f "$C/installer.pid"
    (
        # the first chmod comes from the installer's own shell
        chmod() {
            [ -s "$C/installer.pid" ] || sh -c 'echo "$PPID"' >"$C/installer.pid"
            command chmod "$@"
        }
        ROOT=$MV_ROOT TMPDIR=${MV_TMP:-$C/tmp} PD_TEST_KEY=$1 PD_TEST_INSTALLER=$C/installer.pid
        export TMPDIR PD_TEST_KEY PD_TEST_INSTALLER
        install_module
    ) 2>/dev/null
}
# What the root manager does at a restart: a module marked for removal goes
move_restart() { [ ! -e "$MV_OLD/remove" ] || rm -rf "$MV_OLD"; }
move_ended() { ! grep -q ABORT "$C/install.log" && grep -q 'Manage apps from' "$C/install.log" && grep -qx 'the installer goes on' "$C/install.log"; }
move_list() { move_ended && list_is "$1"; }
move_has() { grep -qx -- "$1" "$PD_DATA_DIR/detach.list"; }
move_names() { for w; do grep -qF -- "$w" "$C/install.log" || return 1; done; }
MV_TWO="com.example.keep
com.example.more"

# --- a first move, for each answer ---

printf '%s\n' "$MV_TWO" com.example.keep | move_phone
mkdir -p "$C/dd/com.termux/files/usr/bin"
echo 'su -c /data/adb/modules/zygisk-detach/detach "$@"' >"$C/dd/com.termux/files/usr/bin/detach"
pd add com.example.own com.example.keep
move_install up
check "move, Vol+: the list is merged into the own one" move_list "com.example.keep
com.example.more
com.example.own"
check "move, Vol+: the old module is marked for removal, its files and its Termux command are gone" \
    sh -c '[ -e "$1/remove" ] && [ ! -e "$2" ] && [ ! -e "$3" ]' sh "$MV_OLD" "$MV_FILES" "$C/dd/com.termux/files/usr/bin/detach"
pd remove com.example.more
move_install
check "move, Vol+, installed again before the restart: nothing comes back" move_list "com.example.keep
com.example.own"

echo "$MV_TWO" | move_phone
mkdir -p "$C/dd/com.termux/files/usr/bin"
echo 'echo another command' >"$C/dd/com.termux/files/usr/bin/detach"
pd add com.example.keep com.example.more com.example.own
move_install up
check "move, Vol+, every app already on the own list: list as before, marked for removal, the old files gone" \
    sh -c '[ "$(cat "$1")" = "$2" ] && [ -e "$3/remove" ] && [ ! -e "$4" ]' sh "$PD_DATA_DIR/detach.list" "$MV_TWO
com.example.own" "$MV_OLD" "$MV_FILES"
check "move, Vol+: a Termux command detach of something else stays" [ -e "$C/dd/com.termux/files/usr/bin/detach" ]

echo "$MV_TWO" | move_phone
move_install down
check "move, Vol-: the list is copied" move_list "$MV_TWO"
check "move, Vol-: the old module stays switched on, with its files" \
    sh -c '[ ! -e "$1/remove" ] && [ ! -e "$1/disable" ] && [ -s "$2/detach.bin" ]' sh "$MV_OLD" "$MV_FILES"
echo com.example.later >>"$MV_FILES/detach.bin"
move_install down
check "move, Vol-, the old module used on: the next install copies its list again" move_has com.example.later

# The longest name zygisk-detach can hold (its length byte counts two for each
# letter but the last)
MV_LONG=com.example.$(printf '%0116d' 0 | tr 0 x)
printf '%s\n' com.example.keep "$MV_LONG" | move_phone
move_install
check "move, no key: the list is copied, the longest name too" move_list "com.example.keep
$MV_LONG"
check "move, no key: the old module is switched off, not removed, with its files" \
    sh -c '[ -e "$1/disable" ] && [ ! -e "$1/remove" ] && [ -s "$2/detach.bin" ]' sh "$MV_OLD" "$MV_FILES"

# --- taken over once ---

for how in "switched off by the move" "switched off before the move" "marked for removal before the move"; do
    echo "$MV_TWO" | move_phone
    case "$how" in
        *off\ before*) : >"$MV_OLD/disable" ;;
        *removal*) : >"$MV_OLD/remove" ;;
    esac
    move_install
    check "move, old module $how: the list is copied" move_list "$MV_TWO"
    pd remove com.example.more
    move_install
    check "update after the move, old module $how: a re-attached app stays re-attached" move_list com.example.keep
    pd clear
    move_install
    check "one more update, old module $how: an emptied list stays empty" move_list ""
done

echo "$MV_TWO" | move_phone
move_install
pd remove com.example.more
: >"$MV_OLD/remove"
move_install
check "update after the move, the old module marked for removal since: a re-attached app stays re-attached" move_list com.example.keep

# A move made by an older version left an empty file disable and nothing else.
# One last copy is allowed at the first update, none after it.
echo "$MV_TWO" | move_phone
: >"$MV_OLD/disable"
printf 'com.example.keep\ncom.example.own\n' >"$PD_DATA_DIR/detach.list"
move_install
check "first update after a move by an older version: no app of the own list is lost, the old files stay" \
    sh -c 'grep -qx com.example.keep "$1" && grep -qx com.example.own "$1" && [ -s "$2/detach.bin" ]' sh "$PD_DATA_DIR/detach.list" "$MV_FILES"
pd remove com.example.more
move_install
check "second update after a move by an older version: a re-attached app stays re-attached" move_list "com.example.keep
com.example.own"

# Switched on again and used: a new move (the pause: the list is written in a
# later second than the move, as in real use)
echo "$MV_TWO" | move_phone
move_install
pd remove com.example.more
sleep 1
rm -f "$MV_OLD/disable"
echo com.example.later >>"$MV_FILES/detach.bin"
move_install
check "old module switched on again and used: its list is copied again, own apps stay" \
    sh -c '[ "$(grep -cx -e com.example.keep -e com.example.later "$1")" = 2 ] && [ -e "$2/disable" ]' sh "$PD_DATA_DIR/detach.list" "$MV_OLD"
pd remove com.example.later
move_install
check "update after that second move: a re-attached app stays re-attached" not move_has com.example.later

# Switched on again with the list it had: it works again, so this is a new
# move too, whatever was taken over before
echo "$MV_TWO" | move_phone
move_install
pd remove com.example.more
rm -f "$MV_OLD/disable"
move_install
check "old module switched on again, its list as before: it is copied again" move_list "$MV_TWO"

echo "$MV_TWO" | move_phone
move_install
sleep 1
rm -f "$MV_OLD/disable"
echo com.example.later >>"$MV_FILES/detach.bin"
: >"$MV_OLD/disable"
move_install
check "old module switched on again, used and switched off by hand: its list is copied again" move_has com.example.later

# Play Detach removed (its data folder goes) and installed anew: a first move
echo "$MV_TWO" | move_phone
move_install
rm -rf "$PD_DATA_DIR"
move_install
check "Play Detach removed and installed for the first time again: the list of the switched off module is copied" move_list "$MV_TWO"

# --- entries that are no package name ---

printf '%s\n' 'package:com.example.first' com.example.keep 'com.example.two com.example.three' com.example.more 'com.example.last # note' | move_phone
move_install
check "move, entries that are no package name: the valid ones come over, no part of the others" move_list "$MV_TWO"
check "move, entries that are no package name: each one left out is named" \
    move_names package:com.example.first 'com.example.two com.example.three' 'com.example.last # note'
# Only letters, digits, dots and _ are not enough for a package name, and a
# name needs no dot
printf '%s\n' com.example.keep com..example.dots android .com.example.dot com.example.more | move_phone
move_install
check "move, names with a dot too many: the valid ones come over, one without a dot too" move_list "android
$MV_TWO"
check "move, names with a dot too many: each one left out is named" move_names com..example.dots .com.example.dot
printf '%s\n' com.example.keep 'package:com.example.first' com.example.more | move_phone
pd add com.example.own
move_install up
check "move, Vol+, an entry that is no package name: the valid ones come over, own apps stay" move_list "$MV_TWO
com.example.own"
printf '%s\n' 'package:com.example.first' | move_phone
move_install up
check "move, Vol+, no entry is a package name: the old files stay" [ -s "$MV_FILES/detach.bin" ]
check "move, Vol+, no entry is a package name: the installer ends well and names it" \
    sh -c 'grep -qx "the installer goes on" "$1" && grep -qF package:com.example.first "$1"' sh "$C/install.log"

# play-detach import itself still takes a file whole or not at all, and so
# does detach.txt of the zip
printf 'com.example.a\npackage:com.example.b\n' >"$C/bad.txt"
pd add com.example.own
pd import "$C/bad.txt"
check "import of a file with an invalid name: exit 1, the error names it, nothing on standard output" \
    sh -c '[ "$1" = 1 ] && [ ! -s "$2" ] && grep -qF "invalid package name" "$3" && grep -qF package:com.example.b "$3"' sh $? "$C/out" "$C/err"
check "import of a file with an invalid name: the list stays" list_is com.example.own
echo "$MV_TWO" | move_phone
printf 'com.example.a\npackage:com.example.b\n' >"$C/detach.txt"
move_install
check "move with a detach.txt that has an invalid name: the old list comes over, detach.txt is refused whole" move_list "$MV_TWO"
printf 'com.example.zip\n' >"$C/detach.txt"
move_install
check "update after the move with a detach.txt: its apps are detached, it is removed" \
    sh -c 'grep -qx com.example.zip "$1" && [ ! -e "$2" ]' sh "$PD_DATA_DIR/detach.list" "$C/mp/detach.txt"

# --- the old list did not arrive ---

# move_again: after a restart, one more install without the fault
move_again() {
    move_restart
    move_install
    move_ended && move_has com.example.keep && move_has com.example.more
}

# An empty old list and one that is missing: nothing can be lost
: | move_phone
move_install up
check "move, Vol+, the old list is empty: marked for removal, the old files gone, list empty" \
    sh -c '[ -e "$1/remove" ] && [ ! -e "$2" ] && [ ! -s "$3" ]' sh "$MV_OLD" "$MV_FILES" "$PD_DATA_DIR/detach.list"
check "move, Vol+, the old list is empty: the installer ends well" move_ended
cp "$C/install.log" "$MV_ROOT/empty.log"
: | move_phone
rm -f "$MV_FILES/detach.bin"
pd add com.example.own
move_install
check "move, no old list there: the own list stays, the installer ends well" move_list com.example.own

echo damaged | move_phone
move_install up
check "move, Vol+, the old list is damaged: the old files stay" [ -s "$MV_FILES/detach.bin" ]
check "move, Vol+, the old list is damaged: the user is told (not the messages of an empty list)" \
    not cmp -s "$C/install.log" "$MV_ROOT/empty.log"
check "move, Vol+, the old list is damaged: the installer ends well" move_ended

# The old command cannot be started (its interpreter is missing)
echo "$MV_TWO" | move_phone
cp "$MV_OLD/detach" "$C/detach.good"
printf '#!%s/nowhere/sh\n' "$C" >"$MV_OLD/detach"
move_install up
check "move, Vol+, the old command does not start: the old files stay" [ -s "$MV_FILES/detach.bin" ]
check "move, Vol+, the old command does not start: the user is told" not cmp -s "$C/install.log" "$MV_ROOT/empty.log"
check "move, Vol+, the old command does not start: the installer ends well" move_ended
cp "$C/detach.good" "$MV_OLD/detach"
check "move, Vol+, the old command does not start: once it works, after a restart, the next install brings the apps" move_again
echo "$MV_TWO" | move_phone
rm -f "$MV_OLD/detach"
move_install up
check "move, Vol+, the old command is missing: the old files stay" [ -s "$MV_FILES/detach.bin" ]
check "move, Vol+, the old command is missing: the installer ends well" move_ended

# The list cannot be written (sort fails, as with a full memory)
echo "$MV_TWO" | move_phone
pd add com.example.own
(
    PD_TEST_SORT_FAIL=1
    export PD_TEST_SORT_FAIL
    move_install up
)
check "move, Vol+, the list cannot be written: the old files stay" [ -s "$MV_FILES/detach.bin" ]
check "move, Vol+, the list cannot be written: the own list stays, the installer ends well" move_list com.example.own
check "move, Vol+, the list cannot be written: after a restart the next install brings the apps" move_again
echo "$MV_TWO" | move_phone
(
    PD_TEST_SORT_FAIL=1
    export PD_TEST_SORT_FAIL
    move_install
)
check "move, no key, the list cannot be written: the old files stay" [ -s "$MV_FILES/detach.bin" ]
check "move, no key, the list cannot be written: after a restart the next install brings the apps" move_again

# No folder for temporary files: the apps arrive or the old files stay
echo "$MV_TWO" | move_phone
MV_TMP=$C/nowhere move_install up
MV_TMP=
check "move, Vol+, no folder for temporary files: no app is lost" \
    sh -c '[ "$(cat "$1")" = "$2" ] || [ "$(cat "$3" 2>/dev/null)" = "$2" ]' sh "$PD_DATA_DIR/detach.list" "$MV_TWO" "$MV_FILES/detach.bin"

# As many packages as a list may have (own and old ones together), and one more
move_own() { awk -v n="$1" 'BEGIN { for (i = 0; i < n; i++) printf "com.a%04d\n", i }' >"$PD_DATA_DIR/detach.list"; }
echo "$MV_TWO" | move_phone
move_own 2046
move_install up
check "move, Vol+, the list is full to the last place: every app arrives, the old files are gone" \
    sh -c '[ "$(wc -l <"$1")" -eq 2048 ] && grep -qx com.example.more "$1" && [ ! -e "$2" ]' sh "$PD_DATA_DIR/detach.list" "$MV_FILES"
echo "$MV_TWO" | move_phone
move_own 2047
move_install up
check "move, Vol+, one app too many for the list: the old files stay" [ -s "$MV_FILES/detach.bin" ]
check "move, Vol+, one app too many for the list: no own app is lost, the installer ends well" \
    sh -c '[ "$(grep -c "^com\.a" "$1")" -eq 2047 ] && [ "$(wc -l <"$1")" -le 2048 ] && grep -qx "the installer goes on" "$2"' sh "$PD_DATA_DIR/detach.list" "$C/install.log"

# The installer is killed while it waits for the key
echo "$MV_TWO" | move_phone
move_install end
check "move, installer killed at the question: the old files stay" [ -s "$MV_FILES/detach.bin" ]
move_install up
check "move, installer killed at the question: the next install brings the apps" move_list "$MV_TWO"

# Another command changes the list in the same moment: it holds the lock of
# the list until the installer has asked zygisk-detach for its list
echo "$MV_TWO" | move_phone
: >"$C/now.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_SORT_FLAG=$C/now "$SH" "$ROOT/module/play-detach" add com.example.now >/dev/null 2>&1 &
mvpid=$!
i=0
while [ ! -e "$C/now.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
(
    PD_TEST_LISTED=$C/now.wait
    export PD_TEST_LISTED
    move_install up
)
rm -f "$C/now.wait"
wait $mvpid
check "move while another command changes the list: both changes are in it" move_list "$MV_TWO
com.example.now"

# --- the automatic backup made during the move ---

# move_backup <app...>: the backup has these apps, and Download has none
move_backup() {
    [ ! -e "$PD_STORAGE/Download/$MV_AUTO" ] || return 1
    for w; do grep -qx -- "$w" "$PD_STORAGE/Play-Detach/$MV_AUTO" || return 1; done
}
echo "$MV_TWO" | move_phone
rmdir "$PD_STORAGE/Play-Detach"
move_install
check "move, no Play-Detach folder yet: it is made and has the automatic backup" \
    grep -qx com.example.more "$PD_STORAGE/Play-Detach/$MV_AUTO"
check "move, no Play-Detach folder yet: no automatic backup is left in Download" [ ! -e "$PD_STORAGE/Download/$MV_AUTO" ]
echo "$MV_TWO" | move_phone
rmdir "$PD_STORAGE/Play-Detach"
"$REAL_CHMOD" 771 "$PD_STORAGE/Download"
move_install
check "move, no Play-Detach folder yet: it is made with the mode of Download" [ "$(stat -c %a "$PD_STORAGE/Play-Detach")" = 771 ]
echo "$MV_TWO" | move_phone
rmdir "$PD_STORAGE/Play-Detach"
echo com.example.zip >"$C/detach.txt"
move_install up
check "move with a detach.txt, no Play-Detach folder yet: one automatic backup, with the apps of both" \
    move_backup com.example.keep com.example.more com.example.zip
echo "$MV_TWO" | move_phone
echo com.example.before >"$PD_STORAGE/Download/$MV_AUTO"
move_install
check "move, Play-Detach folder there: the backup is in it, an older one in Download is not touched" \
    sh -c '[ "$(cat "$1")" = com.example.before ] && grep -qx com.example.more "$2"' sh "$PD_STORAGE/Download/$MV_AUTO" "$PD_STORAGE/Play-Detach/$MV_AUTO"
echo "$MV_TWO" | move_phone
rmdir "$PD_STORAGE/Play-Detach"
: >"$PD_DATA_DIR/no-auto-backup"
move_install
check "move with the automatic backup off: the list is copied, no backup is made" \
    sh -c '[ "$(cat "$1")" = "$2" ] && [ ! -e "$3/Download/$4" ] && [ ! -e "$3/Play-Detach/$4" ]' sh "$PD_DATA_DIR/detach.list" "$MV_TWO" "$PD_STORAGE" "$MV_AUTO"
echo "$MV_TWO" | move_phone
rm -rf "$PD_STORAGE"
move_install up
check "move without shared storage: the list is copied, the installer ends well" move_list "$MV_TWO"
check "move without shared storage: nothing is made in its place, the old files are gone" \
    sh -c '[ ! -e "$1" ] && [ ! -e "$2" ]' sh "$PD_STORAGE" "$MV_FILES"

stub getevent </dev/null
rm -rf "$MV_ROOT"

# ---------------------------------------------------------------------------
# A detach.list or auto-skip file edited by hand can lack the line end after
# its last line (tr, sed and cat hand such a line on as it is). That name
# stays a name of its own when another one is added, by add, import, the
# automatic detach or autoskip add; everything else reads such a file as it
# reads any other
# ---------------------------------------------------------------------------

# hand_list <text>: detach.list as an editor could leave it (printf %b), with
# a copy to compare it with
hand_list() {
    printf '%b' "$1" >"$PD_DATA_DIR/detach.list"
    cp "$PD_DATA_DIR/detach.list" "$C/as-edited"
}
# the list file is still that one, byte for byte
as_edited() { cmp -s "$C/as-edited" "$PD_DATA_DIR/detach.list"; }
# the file has exactly these lines, each with its line end
lines_are() { printf '%s\n' "$2" | cmp -s - "$1"; }
list_lines_are() { lines_are "$PD_DATA_DIR/detach.list" "$1"; }
# the names in the list file, however they are written there
names_are() {
    [ "$(awk '{ gsub(/\r/, ""); gsub(/^[ \t]+|[ \t]+$/, "") } $0 != "" && !/^#/' "$PD_DATA_DIR/detach.list" | "$REAL_SORT")" = "$1" ]
}
# the history without its times
history_is() { [ "$(sed 's/^[0-9]* //' "$PD_DATA_DIR/history.log" 2>/dev/null | "$REAL_SORT")" = "$1" ]; }
# nothing in the data folder but the files that stay there, whatever name a
# temporary file or a lock has
no_leftovers() { [ -z "$(ls -A "$PD_DATA_DIR" | grep -vx -e 'detach\.list' -e 'auto-skip' -e 'history\.log')" ]; }
rc_is() { [ "$rc" = "$1" ]; }
out_is() { [ "$(cat "$C/out")" = "$1" ]; }
all() { # all <command line>...: every one of them is true
    for a; do eval "$a" || return 1; done
}
# restart_store runs am in the background: wait for its call (at most 5 s)
store_restarted() {
    i=0
    while ! grep -q '^am force-stop com.android.vending' "$WORK/calls.log" && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    [ $i -lt 50 ]
}
# as pd, in the background, stopped at its sort while <flag>.wait is there
pd_held() {
    flag=$1
    shift
    : >"$flag.wait"
    PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_SORT_FLAG=$flag "$SH" "$ROOT/module/play-detach" "$@" >"$flag.out" 2>&1 &
    held=$!
    i=0
    while [ ! -s "$flag.reached" ] && kill -0 "$held" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
}
BANK_OLD="com.example.bank
com.example.old"
BANK_OLD_ZOO="$BANK_OLD
com.example.zoo"

# add
for e in "no line end=" "a CR and no line end=\\r" "spaces and no line end=  \\t"; do
    fresh
    hand_list "com.example.bank\\ncom.example.old${e#*=}"
    pd add com.example.zoo
    rc=$?
    check "add to a list that ends with ${e%%=*}: the last name and the new one are both on it" \
        all 'rc_is 0' 'out_is "Detached: com.example.zoo"' 'list_lines_are "$BANK_OLD_ZOO"'
done
check "add to a list without a line end at its end: the history names the new app only" history_is "detach user com.example.zoo"
check "add to a list without a line end at its end: the automatic backup has every name" \
    sh -c '[ "$(grep -v "^#" "$1")" = "$2" ] && grep -qF "3 package(s)" "$1"' sh "$PD_STORAGE/Play-Detach/play-detach-auto.txt" "$BANK_OLD_ZOO"
pd list
check "add to a list without a line end at its end: list prints every name" out_is "$BANK_OLD_ZOO"
fresh
hand_list 'com.example.old'
pd add com.example.zoo com.example.bank
rc=$?
check "add of two apps to a list of one name without a line end: all three on it" \
    all 'rc_is 0' 'list_lines_are "$BANK_OLD_ZOO"' 'history_is "detach user com.example.bank
detach user com.example.zoo"'
fresh
hand_list 'com.example.bank\ncom.example.old'
pd add com.example.old
rc=$?
check "add of the last name of a list without a line end: already detached, the names stay, no history line" \
    all 'rc_is 0' 'out_is "Already detached: com.example.old"' 'names_are "$BANK_OLD"' 'history_is ""'
check "add of the last name of a list without a line end: written anew, backed up, the Play Store restarted" \
    all 'list_lines_are "$BANK_OLD"' '[ -s "$PD_STORAGE/Play-Detach/play-detach-auto.txt" ]' store_restarted

# import, also the one of the installer
fresh
hand_list 'com.example.bank\ncom.example.old'
printf 'com.example.zoo' >"$C/in.txt"
pd import "$C/in.txt"
rc=$?
check "import into a list without a line end at its end: every name on it, the history names the new app only" \
    all 'rc_is 0' 'out_is "Imported 1 package(s)"' 'list_lines_are "$BANK_OLD_ZOO"' 'history_is "detach import com.example.zoo"'
fresh
mkdir -p "$C/termux/bin"
hand_list 'com.example.bank\ncom.example.old'
printf 'com.example.zoo\n' >"$C/detach.txt"
install_module
check "install with a detach.txt over a list without a line end at its end: every name on it" list_lines_are "$BANK_OLD_ZOO"

# the automatic detach
fresh
ad_apps com.example.bank com.example.old
pd autodetach on
hand_list 'com.example.bank\ncom.example.old'
ad_apps com.example.bank com.example.old com.example.zoo
pd scan
rc=$?
check "automatic detach with a list without a line end at its end: every name on it, the history names the new app only" \
    all 'rc_is 0' 'list_lines_are "$BANK_OLD_ZOO"' 'history_is "detach auto com.example.zoo"' 'grep -qx com.example.zoo "$PD_DATA_DIR/seen.list"'

# autoskip add
fresh
SKIPS=$PD_DATA_DIR/auto-skip
printf 'com.example.bank\ncom.example.old' >"$SKIPS"
pd autoskip add com.example.zoo
rc=$?
check "autoskip add to a file without a line end at its end: every installer kept and printed" \
    all 'rc_is 0' 'out_is "$BANK_OLD_ZOO"' 'lines_are "$SKIPS" "$BANK_OLD_ZOO"'
ad_apps com.example.app
pd autodetach on
printf 'package:com.example.app  installer=com.google.android.packageinstaller\npackage:com.example.x  installer=com.example.old\npackage:com.example.y  installer=com.example.zoo\n' >"$PD_TEST_PM"
pd scan
rc=$?
check "autoskip add to a file without a line end at its end: apps of the old and the new installer are not detached" \
    all 'rc_is 0' '[ ! -s "$PD_DATA_DIR/detach.list" ]'
printf 'com.example.bank\ncom.example.old' >"$SKIPS"
pd autoskip add com.example.old
rc=$?
check "autoskip add of the last installer of a file without a line end: the installers stay as they are" \
    all 'rc_is 0' 'out_is "$BANK_OLD"' 'lines_are "$SKIPS" "$BANK_OLD"'

# two commands at the same moment (the first holds the lock, stopped in its
# change; the result is the same whichever comes first)
fresh
hand_list 'com.example.bank\ncom.example.old'
pd_held "$C/one" add com.example.zoo
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.zulu >"$C/two.out" 2>&1 &
two=$!
sleep 0.3
"$REAL_RM" -f "$C/one.wait"
wait "$held"
rc=$?
wait "$two"
rc2=$?
check "two adds at the same moment to a list without a line end at its end: every name on it" \
    all 'rc_is 0' '[ "$rc2" = 0 ]' 'no_leftovers' 'list_lines_are "$BANK_OLD_ZOO
com.example.zulu"'
fresh
hand_list 'com.example.bank\ncom.example.old'
pd_held "$C/one" remove com.example.bank
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.zoo >"$C/two.out" 2>&1 &
two=$!
sleep 0.3
"$REAL_RM" -f "$C/one.wait"
wait "$held"
rc=$?
wait "$two"
rc2=$?
check "remove, and an add at the same moment, with a list without a line end at its end: both changes made" \
    all 'rc_is 0' '[ "$rc2" = 0 ]' 'no_leftovers' 'list_lines_are "com.example.old
com.example.zoo"'

# an add ended by a signal in its change (made or not made, never a part of
# it), then another one
BANK_GONE_OLD="com.example.bank
com.example.gone
com.example.old"
for e in "with a line end at its end=\\n" "without a line end at its end="; do
    fresh
    hand_list "com.example.bank\\ncom.example.old${e#*=}"
    pd_held "$C/one" add com.example.gone
    kill -TERM "$held" 2>/dev/null
    "$REAL_RM" -f "$C/one.wait"
    wait "$held"
    check "add ended by a signal, a list ${e%%=*}: no name lost, nothing left behind" \
        all '[ -e "$C/one.reached" ]' 'names_are "$BANK_OLD" || names_are "$BANK_GONE_OLD"' no_leftovers
    pd add com.example.zoo
    rc=$?
    check "add after an add ended by a signal, a list ${e%%=*}: every name on it" \
        all 'rc_is 0' 'names_are "$BANK_OLD_ZOO" || names_are "$BANK_GONE_OLD
com.example.zoo"'
done

# The same signal to every process of the command, as Ctrl-C or a terminal
# that is closed sends it: the part that writes the file ends at once and
# cannot tidy up, only the command's own cleanup can
family() { # family <pid>: that process and all it started
    echo "$1"
    for kid in $(grep -lx "PPid:[[:space:]]*$1" /proc/[0-9]*/status 2>/dev/null); do
        kid=${kid#/proc/}
        family "${kid%/status}"
    done
}
for cmd in "add" "import" "autoskip add"; do
    fresh
    hand_list 'com.example.bank\ncom.example.old'
    cp "$C/as-edited" "$PD_DATA_DIR/auto-skip"
    echo com.example.zoo >"$C/in.txt"
    case "$cmd" in import) what=$C/in.txt ;; *) what=com.example.zoo ;; esac
    # shellcheck disable=SC2086 # one or two words
    pd_held "$C/one" $cmd "$what"
    # shellcheck disable=SC2046 # a list of numbers
    kill -TERM $(family "$held") 2>/dev/null
    "$REAL_RM" -f "$C/one.wait"
    wait "$held" 2>/dev/null
    check "$cmd ended with all its processes, a file without a line end at its end: the file stays as it was, nothing left behind" \
        all '[ -e "$C/one.reached" ]' as_edited 'cmp -s "$C/as-edited" "$PD_DATA_DIR/auto-skip"' 'history_is ""' no_leftovers
done

# The limits, 2048 names and 65536 bytes, count the names as they are written
# after the change: just below, on and just above
many_names() { awk -v n="$1" 'BEGIN { for (i = 1; i <= n; i++) printf "com.example.n%04d\n", i }'; }
# 1023 lines of 64 bytes: 65472
many_bytes() { awk 'BEGIN { for (i = 1; i <= 1023; i++) printf "com.example.n%050d\n", i }'; }
cut_end() { awk 'NR > 1 { printf "\n" } { printf "%s", $0 }'; }
# at_limit <names in the list> <line end at the end: yes|no> <expected exit status>
at_limit() {
    fresh
    many_names "$1" >"$C/full"
    if [ "$2" = yes ]; then cat "$C/full"; else cut_end <"$C/full"; fi >"$PD_DATA_DIR/detach.list"
    cp "$PD_DATA_DIR/detach.list" "$C/as-edited"
    [ "$3" != 0 ] || echo com.example.zoo >>"$C/full"
    pd add com.example.zoo
    rc=$?
    rc_is "$3" && names_are "$(cat "$C/full")" && no_leftovers && { rc_is 0 || { as_edited && err_has "too many packages: $(($1 + 1)) "; }; }
}
# at_bytes <digits of the new name> <line end at the end: yes|no> <expected exit status>
at_bytes() {
    fresh
    many_bytes >"$C/full"
    if [ "$2" = yes ]; then cat "$C/full"; else cut_end <"$C/full"; fi >"$PD_DATA_DIR/detach.list"
    cp "$PD_DATA_DIR/detach.list" "$C/as-edited"
    new=$(printf "com.example.z%0$1d" 0)
    [ "$3" != 0 ] || echo "$new" >>"$C/full"
    pd add "$new"
    rc=$?
    rc_is "$3" && names_are "$(cat "$C/full")" && no_leftovers && { rc_is 0 || { as_edited && err_has "too many packages: 1024 "; }; }
}
check "add of the 2048th name to a list without a line end at its end: every name on it" at_limit 2047 no 0
check "add of a name to a full list without a line end at its end: refused, the file stays as it was" at_limit 2048 no 1
check "add up to 65536 bytes, a list without a line end at its end: every name on it" at_bytes 50 no 0
check "add over 65536 bytes, a list without a line end at its end: refused, the file stays as it was" at_bytes 51 no 1
check "add of the 2047th name: every name on the list" at_limit 2046 yes 0
check "add of the 2048th name: every name on the list" at_limit 2047 yes 0
check "add of the 2049th name: refused, the file stays as it was" at_limit 2048 yes 1
pd add com.example.n0001 com.example.n2048
rc=$?
check "add of listed names to a full list: exit 0, the names stay" all 'rc_is 0' 'list_lines_are "$(many_names 2048)"'
check "add up to 65535 bytes: every name on the list" at_bytes 49 yes 0
check "add up to 65536 bytes: every name on the list" at_bytes 50 yes 0
check "add over 65536 bytes: refused, the file stays as it was" at_bytes 51 yes 1

# What only reads the list reads the last name too, and leaves the file alone
fresh
ad_apps com.example.bank com.example.old
pd autodetach on
hand_list '# by hand\n\n  com.example.bank \r\ncom.example.old'
pd list
rc=$?
check "list, a file edited by hand without a line end at its end: the names only" all 'rc_is 0' 'out_is "$BANK_OLD"'
PD_PROC=$C/noproc pd status
rc=$?
check "status, a list without a line end at its end: the last name counted" all 'rc_is 0' 'grep -qx detached=2 "$C/out"'
pd backup "$C/saved.txt"
rc=$?
check "backup of a list without a line end at its end: every name saved" \
    all 'rc_is 0' '[ "$(grep -v "^#" "$C/saved.txt")" = "$BANK_OLD" ]'
pd scan
rc=$?
check "scan without a new app, a list without a line end at its end: exit 0" rc_is 0
ad_apps com.example.bank
pd scan
ad_apps com.example.bank com.example.old
pd scan
rc=$?
check "scan, the last app of a list without a line end installed again: still detached, no history line" \
    all 'rc_is 0' 'out_has "Still detached: com.example.old"' 'history_is ""'
check "list, status, backup and scan leave a list edited by hand as it is" as_edited

# What takes names off or replaces the list
pd remove com.example.bank
rc=$?
check "remove of the first name, a list without a line end at its end: the last one stays" \
    all 'rc_is 0' 'out_is "Re-attached: com.example.bank"' 'list_lines_are com.example.old' 'history_is "reattach user com.example.bank"'
fresh
hand_list 'com.example.bank\ncom.example.old'
pd remove com.example.old
rc=$?
check "remove of the last name, a list without a line end at its end: only that one is taken off" \
    all 'rc_is 0' 'out_is "Re-attached: com.example.old"' 'list_lines_are com.example.bank' 'history_is "reattach user com.example.old"'
fresh
hand_list 'com.example.bank\ncom.example.old'
pd set com.example.old com.example.zoo
rc=$?
check "set over a list without a line end at its end: the history names what changed" \
    all 'rc_is 0' 'list_lines_are "com.example.old
com.example.zoo"' 'history_is "detach user com.example.zoo
reattach user com.example.bank"'
fresh
hand_list 'com.example.bank\ncom.example.old'
printf '# saved\ncom.example.old\ncom.example.zoo' >"$C/in.txt"
pd restore "$C/in.txt"
rc=$?
check "restore of a file without a line end over a list without one: the file's names, the history names what changed" \
    all 'rc_is 0' 'out_has "Restored 2 package(s)"' 'list_lines_are "com.example.old
com.example.zoo"' 'history_is "detach restore com.example.zoo
reattach restore com.example.bank"'
fresh
hand_list 'com.example.bank\ncom.example.old'
pd clear
rc=$?
check "clear of a list without a line end at its end: empty, every name in the history" \
    all 'rc_is 0' '[ ! -s "$PD_DATA_DIR/detach.list" ]' 'history_is "reattach user com.example.bank
reattach user com.example.old"'

# The same names in a file that is written differently: the file is written
# anew, with a backup and a restart, and nothing is in the history
fresh
hand_list 'com.example.bank\ncom.example.old'
pd set com.example.old com.example.bank
rc=$?
check "set of the same names over a list without a line end at its end: written anew, backed up, the Play Store restarted, no history line" \
    all 'rc_is 0' 'list_lines_are "$BANK_OLD"' 'history_is ""' '[ -s "$PD_STORAGE/Play-Detach/play-detach-auto.txt" ]' store_restarted
fresh
hand_list '# by hand\r\n com.example.old \r\n\ncom.example.bank\n'
pd add com.example.old
rc=$?
check "add of a listed name to a list with comments and spaces: written anew, backed up, the Play Store restarted, no history line" \
    all 'rc_is 0' 'out_is "Already detached: com.example.old"' 'list_lines_are "$BANK_OLD"' 'history_is ""' \
    '[ -s "$PD_STORAGE/Play-Detach/play-detach-auto.txt" ]' store_restarted

# A last line that is no name, and lists without any name (older versions
# wrote an empty list as one blank line): no blank line gets on the list
for e in "a comment without a line end=com.example.old\\n# com.example.no" "spaces without a line end=com.example.old\\n  " \
    "blank lines=com.example.old\\n\\n\\n"; do
    fresh
    hand_list "${e#*=}"
    pd add com.example.zoo
    rc=$?
    check "add to a list that ends with ${e%%=*}: both names, nothing else" \
        all 'rc_is 0' 'list_lines_are "com.example.old
com.example.zoo"' 'history_is "detach user com.example.zoo"'
done
for e in "an empty list=" "a list of one blank line=\\n" "a list of one comment without a line end=# none"; do
    fresh
    hand_list "${e#*=}"
    pd add com.example.zoo
    rc=$?
    check "add to ${e%%=*}: the new name only" \
        all 'rc_is 0' 'list_lines_are com.example.zoo' 'history_is "detach user com.example.zoo"'
done

# autoskip: the rest of what it does with such a file
fresh
SKIPS=$PD_DATA_DIR/auto-skip
printf 'com.example.bank\ncom.example.old' >"$SKIPS"
pd autoskip list
rc=$?
check "autoskip list, a file without a line end at its end: every installer" all 'rc_is 0' 'out_is "$BANK_OLD"'
ad_apps com.example.app
pd autodetach on
printf 'package:com.example.app  installer=com.google.android.packageinstaller\npackage:com.example.x  installer=com.example.old\n' >"$PD_TEST_PM"
pd scan
rc=$?
check "scan, an auto-skip file without a line end at its end: an app of the last installer is not detached" \
    all 'rc_is 0' '[ ! -s "$PD_DATA_DIR/detach.list" ]'
pd autoskip remove com.example.bank
rc=$?
check "autoskip remove of the first installer, a file without a line end at its end: the last one stays" \
    all 'rc_is 0' 'out_is com.example.old' 'lines_are "$SKIPS" com.example.old'
printf 'com.example.bank\ncom.example.old' >"$SKIPS"
pd autoskip remove com.example.old
rc=$?
check "autoskip remove of the last installer, a file without a line end at its end: the first one stays" \
    all 'rc_is 0' 'out_is com.example.bank' 'lines_are "$SKIPS" com.example.bank'
for e in "an empty auto-skip file=" "an auto-skip file with blank lines=\\n\\n"; do
    printf '%b' "${e#*=}" >"$SKIPS"
    pd autoskip add com.example.zoo
    rc=$?
    check "autoskip add to ${e%%=*}: the new installer only" all 'rc_is 0' 'out_is com.example.zoo' 'lines_are "$SKIPS" com.example.zoo'
done

# A failed read or write is noticed with such a file too: the names stay.
# tr_cut: the call of tr with that number prints a part of its input and ends
# as tr does after a read error (message, status 1); the others run the real
# tr. add and import read the list more than once, so each read can be cut
mkdir -p "$STUBS/tr_cut"
cat >"$STUBS/tr_cut/tr" <<STUB
#!/bin/sh
echo call >>"\$PD_TEST_TR_CALLS"
if [ "\$(grep -c call "\$PD_TEST_TR_CALLS")" = "\$PD_TEST_TR_CUT" ]; then
    head -c 25
    echo "tr: read error: Input/output error" >&2
    exit 1
fi
exec $(command -v tr) "\$@"
STUB
"$REAL_CHMOD" 755 "$STUBS/tr_cut/tr"
# never less than the old names: a command that failed changed nothing (the
# file is the same byte for byte: no line end added on the way), one
# that went on without the cut read has every name
cut_read() { # cut_read <number of the call> <command...>
    fresh
    hand_list 'com.example.bank\ncom.example.old'
    printf 'com.example.zoo\n' >"$C/in.txt"
    n=$1
    shift
    (
        PD_TEST_TR_CALLS=$C/tr.calls PD_TEST_TR_CUT=$n
        export PD_TEST_TR_CALLS PD_TEST_TR_CUT
        PATH="$STUBS/tr_cut:$PATH" pd "$@"
    )
    rc=$?
    if rc_is 0; then names_are "$BANK_OLD_ZOO"; else as_edited && history_is "" && no_leftovers && [ -s "$C/err" ]; fi
}
for n in 1 2; do
    check "add, read $n cut off, a list without a line end at its end: no name lost" cut_read "$n" add com.example.zoo
    check "import, read $n cut off, a list without a line end at its end: no name lost" cut_read "$n" import "$C/in.txt"
done
fresh
hand_list 'com.example.bank\ncom.example.old'
cp "$PD_DATA_DIR/detach.list" "$PD_DATA_DIR/auto-skip"
PD_TEST_SORT_FAIL=1 pd add com.example.zoo
rc=$?
check "add, failed sort, a list without a line end at its end: exit 1, the file stays as it was" \
    all 'rc_is 1' as_edited 'history_is ""' no_leftovers
PD_TEST_SORT_FAIL=1 pd autoskip add com.example.zoo
rc=$?
check "autoskip add, failed sort, a file without a line end at its end: exit 1, the file stays as it was" \
    all 'rc_is 1' 'cmp -s "$C/as-edited" "$PD_DATA_DIR/auto-skip"' no_leftovers
if (trap '' XFSZ && ulimit -f 0) 2>/dev/null; then
    # (a full /data; output to /dev/null, where it can still be written)
    full_data() {
        (trap '' XFSZ && ulimit -f 0 && PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" "$@" >/dev/null 2>&1)
    }
    full_data add com.example.zoo
    rc=$?
    check "add, no space, a list without a line end at its end: exit 1, the names stay" all 'rc_is 1' 'names_are "$BANK_OLD"' no_leftovers
    full_data autoskip add com.example.zoo
    rc=$?
    check "autoskip add, no space, a file without a line end at its end: exit 1, the installers stay" \
        all 'rc_is 1' '[ "$(cat "$PD_DATA_DIR/auto-skip")" = "$BANK_OLD" ]' no_leftovers
else
    skipped "add and autoskip add, no space, no line end at the end (no ulimit -f or trap XFSZ)"
fi
# files that cannot be opened (root opens them all the same)
"$REAL_CHMOD" 000 "$PD_DATA_DIR/detach.list" "$PD_DATA_DIR/auto-skip"
if ! cat "$PD_DATA_DIR/detach.list" >/dev/null 2>&1; then
    pd add com.example.zoo
    rc=$?
    check "add, the list cannot be opened: exit 1, the error" all 'rc_is 1' 'err_has "Error: cannot read $PD_DATA_DIR/detach.list"'
    printf 'com.example.zoo\n' >"$C/in.txt"
    pd import "$C/in.txt"
    rc=$?
    check "import, the list cannot be opened: exit 1, the error" all 'rc_is 1' 'err_has "Error: cannot read $PD_DATA_DIR/detach.list"'
    pd autoskip add com.example.zoo
    rc=$?
    check "autoskip add, the file cannot be opened: exit 1, the error" all 'rc_is 1' 'err_has "Error: cannot read $PD_DATA_DIR/auto-skip"'
    "$REAL_CHMOD" 600 "$PD_DATA_DIR/detach.list" "$PD_DATA_DIR/auto-skip"
    check "add, import and autoskip add, files that cannot be opened: both kept as they were" \
        all 'names_are "$BANK_OLD"' '[ "$(cat "$PD_DATA_DIR/auto-skip")" = "$BANK_OLD" ]' no_leftovers
else
    skipped "add, import and autoskip add, files that cannot be opened (runs as root)"
fi
"$REAL_CHMOD" 600 "$PD_DATA_DIR/detach.list" "$PD_DATA_DIR/auto-skip"

# ---------------------------------------------------------------------------
# More arguments than a command takes: a command that changes something ends
# with exit 1 and its usage line on stderr, before it reads, locks, changes or
# restarts anything. Each command starts from the same state, whose files and
# folders all have an old time: a write, or a lock made and removed again,
# leaves a new time, inode or size behind.
# ---------------------------------------------------------------------------

fresh
rm -f "$LOGSTUB"
extra_state() {
    rm -rf "$C/data" "$C/storage" "$C/in"
    mkdir -p "$C/data" "$C/storage/Download" "$C/storage/Play-Detach" "$C/in"
    printf 'com.example.a\ncom.example.b\n' >"$C/data/detach.list"
    printf '1700000000 detach user com.example.a\n1700000001 detach user com.example.b\n' >"$C/data/history.log"
    echo '1700000001 com.example.b' >"$C/data/auto.log"
    echo com.example.inst >"$C/data/auto-skip"
    echo com.example.a >"$C/data/seen.list"
    : >"$C/data/auto-detach"
    echo com.example.saved >"$C/storage/Play-Detach/play-detach-backup.txt"
    echo com.example.saved >"$C/storage/Play-Detach/play-detach-auto.txt"
    echo com.example.apps >"$C/storage/Download/apps.txt"
    echo com.example.one >"$C/in/one.txt"
    echo com.example.two >"$C/in/two.txt"
    echo com.example.my >"$C/in/My"
    for x_p in com.example.a com.example.new; do
        echo "package:$x_p  installer=com.google.android.packageinstaller"
    done >"$PD_TEST_PM"
    find "$C/data" "$C/storage" "$C/in" -exec touch -t 202001010000 {} +
}
extra_files() { find "$C/data" "$C/storage" "$C/in" -exec stat -c '%n %i %s %Y' {} + | sort; }
# extra_usage <command>: exit 1, the usage line of that command (not one that
# only names the word, as "history [count|clear]" does for clear), no output
extra_usage() {
    [ "$x_rc" = 1 ] && [ ! -s "$C/out" ] && grep -qE "^Error: use: (play-detach )?$1" "$C/err" && return 0
    echo "     came: exit $x_rc, $(head -n 1 "$C/out") $(head -n 1 "$C/err")"
    return 1
}
extra_same() {
    [ "$(extra_files)" = "$x_before" ] && return 0
    echo "     files changed"
    return 1
}
extra_ok() { extra_usage "$1" && extra_same; }
# extra_refused <row name> <command> <arguments...>
extra_refused() {
    x_name=$1
    shift
    extra_state
    x_before=$(extra_files)
    pd "$@"
    x_rc=$?
    check "$x_name: usage, exit 1, nothing changed" extra_ok "$1"
}

# (the am of an earlier command runs in the background: a second first)
sleep 1
: >"$WORK/calls.log"
extra_refused "clear with an app name" clear com.example.a
extra_refused "clear with an empty argument and an app name" clear "" com.example.a
extra_refused "import with two files" import "$C/in/one.txt" "$C/in/two.txt"
extra_refused "import with two files, the first one missing" import "$C/in/missing.txt" "$C/in/two.txt"
extra_refused "import of a name with a space given as two words" import "$C/in/My" list.txt
extra_refused "restore with two files" restore "$C/in/one.txt" "$C/in/two.txt"
extra_refused "restore with two files, the first one missing" restore "$C/in/missing.txt" "$C/in/two.txt"
extra_refused "restore with an empty argument and a file" restore "" "$C/in/two.txt"
extra_refused "backup with two files" backup "$C/storage/Download/one.txt" "$C/storage/Download/two.txt"
extra_refused "backup to a name with a space given as two words" backup "$C/storage/Download/My" list.txt
extra_refused "backup with an empty argument and a file" backup "" "$C/storage/Download/two.txt"
extra_refused "autobackup on with another word" autobackup on off
extra_refused "autobackup off with another word" autobackup off now
extra_refused "autodetach on with another word" autodetach on com.example.a
extra_refused "autodetach off with another word" autodetach off now
extra_refused "autoskip add with two installers" autoskip add com.example.store1 com.example.store2
extra_refused "autoskip remove with two installers" autoskip remove com.example.inst com.example.store2
extra_refused "autoskip list with another word" autoskip list com.example.inst
extra_refused "history with two counts" history 5 6
extra_refused "history clear with another word" history clear all
extra_refused "autolog clear with another word" autolog clear all
extra_refused "scan with an app name" scan com.example.new
# an empty argument counts: the words after it are not dropped either
extra_refused "clear with two empty arguments and an app name" clear "" "" com.example.a
extra_refused "import with an empty argument between two files" import "$C/in/one.txt" "" "$C/in/two.txt"
extra_refused "restore with an empty argument between two files" restore "$C/in/one.txt" "" "$C/in/two.txt"
extra_refused "backup with an empty argument between two files" backup "$C/storage/Download/one.txt" "" "$C/storage/Download/two.txt"
extra_refused "autoskip add with an empty argument between two installers" autoskip add com.example.store1 "" com.example.store2
extra_refused "autoskip with an empty argument before add" autoskip "" add com.example.store1
extra_refused "autobackup with an empty argument before off" autobackup "" off
extra_refused "autodetach with an empty argument before off" autodetach "" off
extra_refused "history with an empty argument before clear" history "" clear
extra_refused "autolog with an empty argument before clear" autolog "" clear
extra_refused "scan with two empty arguments and an app name" scan "" "" com.example.new

# (restart_store runs am in the background: a second first)
extra_quiet() {
    sleep 1
    x_calls=$(grep -E '^(am|cmd|su|pm|dumpsys|magisk) ' "$WORK/calls.log" | sort -u)
    [ -z "$x_calls" ] || { echo "     called: $(echo "$x_calls" | head -n 3 | tr '\n' ';')"; return 1; }
}
check "commands with too many arguments: no app list read, no Play Store restart, no notification" extra_quiet

extra_state
mkdir "$C/data/scan.lock"
x_before=$(extra_files)
pd scan now
x_rc=$?
check "scan with another word while a scan runs: usage, exit 1, the lock of that scan stays" extra_ok scan

extra_nofolder() {
    for x_c in "clear all" "scan now" "autobackup off now" "autodetach on now" "autoskip add com.example.a com.example.b"; do
        rm -rf "$C/data"
        # shellcheck disable=SC2086 # words of the command
        pd $x_c
        x_rc=$?
        extra_usage "${x_c%% *}" || return 1
        [ ! -e "$C/data" ] || { echo "     data folder made by: $x_c"; return 1; }
    done
}
check "commands with too many arguments and no data folder: usage, exit 1, no data folder made" extra_nofolder

# The Termux command hands every argument on, and its caller sees the exit
# status and the error. The su here joins the words after -c into one line for
# sh, as su of the root managers does; the real play-detach runs in it.
extra_state
mkdir -p "$C/termux/bin" "$C/sureal"
install_module
{
    echo '#!/bin/sh'
    echo "PATH=\"$STUBS:\$PATH\" PD_BB=1 exec $SH \"$ROOT/module/play-detach\" \"\$@\""
} >"$C/sureal/real"
printf '#!/bin/sh\n[ "$1" = -c ] || exit 9\nshift\nc="$*"\ncase "$c" in /data/adb/modules/play-detach/play-detach*) ;; *) exit 9 ;; esac\nexec sh -c "'"'"'%s'"'"'${c#/data/adb/modules/play-detach/play-detach}"\n' \
    "$C/sureal/real" >"$C/sureal/su"
"$REAL_CHMOD" 755 "$C/sureal/real" "$C/sureal/su"
extra_termux() { PATH="$C/sureal:$PATH" sh "$C/termux/bin/play-detach" "$@" >"$C/out" 2>"$C/err"; }
for x_c in "clear com.example.a" "import $C/in/one.txt $C/in/two.txt"; do
    extra_state
    x_before=$(extra_files)
    # shellcheck disable=SC2086 # words of the command
    extra_termux $x_c
    x_rc=$?
    check "Termux command, ${x_c%% *} with too many arguments: usage, exit 1, nothing changed" extra_ok "${x_c%% *}"
done

# ---------------------------------------------------------------------------
# The calls that take as many arguments as given, an empty argument that
# means none, and the usage texts stay as they are
# ---------------------------------------------------------------------------

extra_state
extra_termux add com.example.c com.example.d
check "Termux command, add with two apps: both detached" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$3" ]' sh $? "$C/data/detach.list" "com.example.a
com.example.b
com.example.c
com.example.d"
echo com.example.spaced >"$C/in/My list.txt"
extra_termux import "$C/in/My list.txt"
check "Termux command, import of a file name with a space: imported" \
    sh -c '[ "$1" = 0 ] && grep -qx com.example.spaced "$2"' sh $? "$C/data/detach.list"
extra_termux restore ""
check "Termux command, restore with an empty argument: the default backup" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = com.example.saved ]' sh $? "$C/data/detach.list"
extra_termux set
check "Termux command, set without an app: the list is emptied" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Detached 0 package(s)" ] && [ ! -s "$3" ]' sh $? "$C/out" "$C/data/detach.list"

extra_state
set --
x_i=10
while [ $x_i -lt 50 ]; do
    set -- "$@" "com.example.n$x_i"
    x_i=$((x_i + 1))
done
pd set "$@"
check "set with forty apps: all of them, nothing else" \
    sh -c '[ "$1" = 0 ] && [ "$(wc -l <"$2")" -eq 40 ] && [ "$(grep -c "^com.example.n" "$2")" = 40 ]' sh $? "$C/data/detach.list"
pd remove "$@"
check "remove with forty apps: all of them" sh -c '[ "$1" = 0 ] && [ ! -s "$2" ]' sh $? "$C/data/detach.list"
pd add "$@"
check "add with forty apps: all of them" sh -c '[ "$1" = 0 ] && [ "$(wc -l <"$2")" -eq 40 ]' sh $? "$C/data/detach.list"
set --
pd set
check "set without an app: the list is emptied" sh -c '[ "$1" = 0 ] && [ ! -s "$2" ]' sh $? "$C/data/detach.list"
extra_state
pd set ""
check "set with an empty name: refused, the list stays" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "$3" ]' sh $? "$C/data/detach.list" "com.example.a
com.example.b"

extra_state
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.c com.example.d >/dev/null 2>&1 &
x_p1=$!
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.e com.example.f >/dev/null 2>&1 &
x_p2=$!
wait $x_p1
x_rc=$?
wait $x_p2
check "two adds with two apps each at the same moment: all four detached" \
    sh -c '[ "$1$2" = 00 ] && [ "$(tr "\n" " " <"$3")" = "com.example.a com.example.b com.example.c com.example.d com.example.e com.example.f " ]' \
    sh $x_rc $? "$C/data/detach.list"

extra_state
pd import "$C/in/one.txt" "$C/in/two.txt"
pd import "$C/in/one.txt"
x_rc=$?
pd import "$C/in/two.txt"
check "import of two files one after the other, after both at once: both imported" \
    sh -c '[ "$1$2" = 00 ] && grep -qx com.example.one "$3" && grep -qx com.example.two "$3" && [ ! -e "$4" ]' \
    sh $x_rc $? "$C/data/detach.list" "$C/data/list.lock"

# a file name with spaces is one argument
extra_state
x_file="$C/storage/Download/My saved list.txt"
pd backup "$x_file"
x_rc=$?
pd clear
pd restore "$x_file"
check "backup to and restore from a file name with spaces" \
    sh -c '[ "$1$2" = 00 ] && [ "$(cat "$3")" = "$4" ]' sh $x_rc $? "$C/data/detach.list" "com.example.a
com.example.b"
pd clear
pd import "$x_file"
check "import of a file name with spaces" sh -c '[ "$1" = 0 ] && [ "$(wc -l <"$2")" -eq 2 ]' sh $? "$C/data/detach.list"

# an empty argument means none given
extra_state
printf 'com.example.old\r\n\r\n# note\r\ncom.example.older\r\n' >"$C/storage/Play-Detach/play-detach-backup.txt"
pd restore ""
check "restore with an empty argument: the default backup, also one without a header and with CR line ends" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$3" ]' sh $? "$C/data/detach.list" "com.example.old
com.example.older"
pd backup ""
check "backup with an empty argument: the default backup is written" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Saved 2 package(s) to $3" ] && grep -q "^# Play Detach backup" "$3"' \
    sh $? "$C/out" "$C/storage/Play-Detach/play-detach-backup.txt"
extra_state
x_i=10
while [ $x_i -lt 31 ]; do
    echo "17000000$x_i detach user com.example.n$x_i"
    x_i=$((x_i + 1))
done >"$C/data/history.log"
for x_c in none empty; do
    if [ $x_c = none ]; then pd history; else pd history ""; fi
    check "history, count $x_c: the last twenty of twenty-one lines" \
        sh -c '[ "$1" = 0 ] && [ "$(wc -l <"$2")" -eq 20 ] && [ "$(head -n 1 "$2")" = "1700000011 detach user com.example.n11" ]' sh $? "$C/out"
done
for x_c in 1 20 21 22; do
    pd history $x_c
    x_rc=$?
    x_want=$x_c
    [ $x_c -lt 22 ] || x_want=21
    check "history $x_c of twenty-one lines: $x_want" sh -c '[ "$1" = 0 ] && [ "$(wc -l <"$2")" -eq "$3" ]' sh $x_rc "$C/out" $x_want
done
extra_state
x_before=$(extra_files)
extra_shows() { # extra_shows <command> <output>: with an empty argument it only shows
    pd "$1" ""
    x_rc=$?
    [ $x_rc = 0 ] && [ "$(cat "$C/out")" = "$2" ] && extra_same
}
check "autobackup with an empty argument: shown, nothing changed" extra_shows autobackup \
    "Automatic backup: on, $C/storage/Play-Detach/play-detach-auto.txt"
check "autodetach with an empty argument: shown, nothing changed" extra_shows autodetach "Auto-detach: on"
check "autoskip with an empty argument: shown, nothing changed" extra_shows autoskip com.example.inst
check "autolog with an empty argument: shown, nothing changed" extra_shows autolog "1700000001 com.example.b"

# the usage texts, for a wrong or missing argument
extra_text() { # extra_text <usage> <command and arguments...>
    x_want=$1
    shift
    pd "$@"
    x_rc=$?
    [ $x_rc = 1 ] && [ ! -s "$C/out" ] && grep -qxF "Error: use: $x_want" "$C/err" && extra_same
}
check "usage text of import, with an empty argument" extra_text "import <file>" import ""
check "usage text of autobackup" extra_text "autobackup [on|off]" autobackup maybe
check "usage text of autodetach" extra_text "autodetach [on|off]" autodetach maybe
check "usage text of history" extra_text "history [count|clear]" history many
check "usage text of autolog" extra_text "autolog [clear]" autolog frob
check "usage text of autoskip, with an empty installer" \
    extra_text "autoskip [list|add|remove <installer>]" autoskip add ""

# a command that does not exist is named, however many words follow it
extra_unknown() {
    for x_c in "frob" "frob com.example.a" "frob com.example.a com.example.b"; do
        # shellcheck disable=SC2086 # words of the command
        pd $x_c
        x_rc=$?
        [ $x_rc = 1 ] && [ ! -s "$C/out" ] && grep -q '^Usage: play-detach' "$C/err" &&
            grep -qxF "Error: unknown command: frob" "$C/err" && extra_same && continue
        echo "     came for $x_c: exit $x_rc, $(tail -n 1 "$C/err")"
        return 1
    done
}
check "unknown command with no, one and two words after it: the help and its name, exit 1" extra_unknown

# with as many arguments as they take, the commands work
extra_state
pd autoskip add com.example.store
x_rc=$?
pd autoskip remove com.example.inst
check "autoskip add and remove with one installer each" \
    sh -c '[ "$1$2" = 00 ] && [ "$(cat "$3")" = com.example.store ]' sh $x_rc $? "$C/data/auto-skip"
pd scan
x_rc=$?
pd check
check "scan and check without an argument, as the background watcher calls them: exit 0, the new app detached" \
    sh -c '[ "$1$2" = 00 ] && grep -qx com.example.new "$3"' sh $x_rc $? "$C/data/detach.list"
extra_state
rm -f "$C/storage/Play-Detach/play-detach-auto.txt"
echo com.example.zip >"$C/detach.txt"
install_module
rm -f "$C/detach.txt"
check "install over a list with a detach.txt: imported, and the list saved as the automatic backup" \
    sh -c 'for p in a b zip; do grep -qx "com.example.$p" "$1" && grep -qx "com.example.$p" "$2" || exit 1; done' \
    sh "$C/data/detach.list" "$C/storage/Play-Detach/play-detach-auto.txt"

# every command line that README.md and the help page show
if [ -f "$ROOT/README.md" ]; then
    sed -n "s/.*su -c '\/data\/adb\/modules\/play-detach\/play-detach \([^']*\)'.*/\1/p" \
        "$ROOT/README.md" "$ROOT/module/webroot/help.html" | sort -u >"$C/shown.txt"
    extra_shown() {
        [ "$(wc -l <"$C/shown.txt")" -ge 15 ] || { echo "     command lines not found"; return 1; }
        while read -r x_c; do
            extra_state
            # shellcheck disable=SC2046 # words of the command
            pd $(echo "$x_c" | sed "s#/sdcard/#$C/storage/#") </dev/null || { echo "     failed: $x_c"; return 1; }
        done <"$C/shown.txt"
    }
    check "every command line shown in README.md and the help page: exit 0" extra_shown
else
    skipped "command lines shown in README.md (no README.md)"
fi

# ---------------------------------------------------------------------------
# The Play Store restart after a change of the list, seen from the caller:
# `am force-stop` runs to its end also when the terminal or the session of the
# command is closed the moment the command ends (su of some root managers runs
# a command as the first process of a new session with its own terminal: when
# it ends, the kernel sends a hangup to what is left in its process group). The
# command does not wait for am, keeps no output open, leaves no lock, and
# restarts the Play Store once for each change.
# ---------------------------------------------------------------------------

# am with PD_TEST_AM_FLAG set runs until <flag>.go exists (at most 10 s): it
# makes <flag>.started, and at its end adds its arguments to <flag>.done. Like
# the real one it prints nothing when it worked; PD_TEST_AM_FAIL: no activity
# service, the error and status of Android's cmd
stub am <<'EOF2'
if [ -n "$PD_TEST_AM_FLAG" ]; then
    : >"$PD_TEST_AM_FLAG.started"
    i=0
    while [ ! -e "$PD_TEST_AM_FLAG.go" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
    echo "$*" >>"$PD_TEST_AM_FLAG.done"
fi
[ -z "$PD_TEST_AM_FAIL" ] || { echo "cmd: Can't find service: activity" >&2; exit 20; }
exit 0
EOF2

# until_ok <command...>: waits until the command succeeds, at most 10 s
until_ok() {
    u=0
    until "$@"; do
        [ $u -lt 100 ] || return 1
        sleep 0.1
        u=$((u + 1))
    done
}
am_calls() { grep -c '^am force-stop com\.android\.vending$' "$WORK/calls.log"; }
am_calls_from() { [ "$(am_calls)" -ge "$1" ]; }
done_lines() { [ "$(cat "$C/r.done" 2>/dev/null)" = "$1" ]; }
no_leftover() { [ -z "$(ls -A "$PD_DATA_DIR" "$PD_STORAGE/Play-Detach" "$PD_STORAGE/Download" | grep -e lock -e '\.tmp\.' -e '^\.play-detach')" ]; }

# hangup.py <terminal|group|session|early> <flag> <command...> runs the command
# as the first process of a new session and closes that session as soon as the
# command has ended, while am still runs; then it lets am go on and waits for
# its end. Prints the output of the command, ends with its status.
#   terminal  the session has a terminal: the kernel sends the hangup
#   group     hangup to the process group of the command, am has started
#   session   hangup to each process of the session, am has started
#   early     as group, without waiting for am to start
# <flag>.left: the locks and temporary files there when the command had ended;
# <flag>.free: the output (or terminal) was closed while am still ran
cat >"$WORK/hangup.py" <<'EOF2'
import os, pty, select, signal, sys, time
mode, flag, cmd = sys.argv[1], sys.argv[2], sys.argv[3:]
mark = ("PD_TEST_AM_FLAG=" + flag).encode()

def run():
    signal.signal(signal.SIGHUP, signal.SIG_DFL)
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    os.environ["PD_TEST_AM_FLAG"] = flag
    try:
        os.execvp(cmd[0], cmd)
    finally:
        os._exit(127)

def processes():
    # what is left of the command (known by its environment)
    n = 0
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                with open("/proc/%s/environ" % p, "rb") as f:
                    n += mark in f.read().split(b"\0")
            except OSError:
                pass
    return n

def session(sid):
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                if os.getsid(int(p)) == sid:
                    yield int(p)
            except OSError:
                pass

if mode == "terminal":
    pid, fd = pty.fork()
    if pid == 0:
        run()
else:
    fd, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.setsid()
        null = os.open("/dev/null", os.O_RDONLY)
        os.dup2(null, 0)
        os.dup2(w, 1)
        os.dup2(w, 2)
        run()
    os.close(w)
status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])

left = [n for n in os.listdir(os.environ["PD_DATA_DIR"]) if "lock" in n or ".tmp." in n]
with open(flag + ".left", "w") as f:
    f.write("\n".join(left))
if mode in ("group", "session"):
    end = time.time() + 3
    while not os.path.exists(flag + ".started") and time.time() < end:
        time.sleep(0.02)
if mode != "terminal":
    try:
        if mode == "session":
            for p in list(session(pid)):
                os.kill(p, signal.SIGHUP)
        else:
            os.killpg(pid, signal.SIGHUP)
    except ProcessLookupError:
        pass

out = b""
end = time.time() + 3
while select.select([fd], [], [], max(0, end - time.time()))[0]:
    try:
        b = os.read(fd, 4096)
    except OSError:  # a terminal nobody has open any more
        b = b""
    if not b:
        open(flag + ".free", "w").close()
        break
    out += b
os.close(fd)

open(flag + ".go", "w").close()
end = time.time() + 10
gone = 0
while not os.path.exists(flag + ".done") and gone < 5 and time.time() < end:
    gone = 0 if processes() else gone + 1
    time.sleep(0.05)
sys.stdout.write(out.decode().replace("\r\n", "\n"))
sys.stdout.flush()
sys.exit(status & 255)
EOF2

# hangup_case <mode> <command...>: that command in hangup.py, called from an
# empty folder; its output in $C/out, its status in $hrc
hangup_case() {
    hmode=$1
    shift
    mkdir -p "$C/cwd"
    (cd "$C/cwd" && PATH="$STUBS:$PATH" PD_BB=1 python3 -I "$WORK/hangup.py" "$hmode" "$C/r" "$SH" "$ROOT/module/play-detach" "$@") >"$C/out" 2>"$C/err"
    hrc=$?
}
# list_change <command>: a phone with com.example.old on its list; sets $change
# to a call of that command that changes it, $says to what it prints
list_change() {
    fresh
    printf 'com.example.old\n' >"$PD_DATA_DIR/detach.list"
    printf 'com.example.new\n' >"$C/in.txt"
    case "$1" in
        add) change="add com.example.new" says="Detached: com.example.new" ;;
        remove) change="remove com.example.old" says="Re-attached: com.example.old" ;;
        set) change="set com.example.new" says="Detached 1 package(s)" ;;
        clear) change=clear says="All apps re-attached" ;;
        import) change="import $C/in.txt" says="Imported 1 package(s)" ;;
        restore) change="restore $C/in.txt" says="Restored 1 package(s) from $C/in.txt" ;;
        scan)
            ad_apps com.example.one
            pd autodetach on
            ad_apps com.example.one com.example.new
            change=scan says="Detached automatically: com.example.new
Scan done, auto-detach is on"
            ;;
    esac
}

if have python3; then
    for c in add remove set clear import restore scan; do
        list_change $c
        # shellcheck disable=SC2086 # no space in the scratch folder's names
        hangup_case terminal $change
        check "$c in a terminal that closes when the command ends: the Play Store restart runs to its end" \
            done_lines "force-stop com.android.vending"
        check "$c in a terminal that closes when the command ends: exit 0, its own messages only" \
            sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$3" ] && [ ! -s "$4" ]' sh $hrc "$C/out" "$says" "$C/err"
        check "$c in a terminal: at its end no lock or temporary file is left, the terminal is free, no file in the current folder" \
            sh -c '[ -e "$1.left" ] && [ ! -s "$1.left" ] && [ -e "$1.free" ] && [ -z "$(ls -A "$2")" ]' sh "$C/r" "$C/cwd"
    done
    for m in group session; do
        list_change add
        # shellcheck disable=SC2086
        hangup_case $m $change
        check "hangup to the $m of an ended command: the running Play Store restart goes on to its end" \
            sh -c '[ "$1" = 0 ] && [ "$(cat "$2" 2>/dev/null)" = "force-stop com.android.vending" ]' sh $hrc "$C/r.done"
        check "hangup to the $m of an ended command: its messages, its output closed before the restart ends" \
            sh -c '[ "$(cat "$1")" = "$2" ] && [ -e "$3.free" ] && [ ! -s "$3.left" ]' sh "$C/out" "$says" "$C/r"
    done
    # On a busy phone a helper program can need a moment to start: the hangup
    # comes before it has done anything
    mkdir -p "$STUBS/slow-start"
    for t in setsid nohup; do
        have $t || continue
        # (mksh has an alias nohup: the path is wanted)
        printf '#!/bin/sh\nsleep 0.5\nexec %s "$@"\n' "$(unalias -a; command -v $t)" >"$STUBS/slow-start/$t"
        "$REAL_CHMOD" 755 "$STUBS/slow-start/$t"
    done
    list_change add
    # shellcheck disable=SC2086
    PATH="$STUBS/slow-start:$PATH" hangup_case early $change
    check "hangup right at the end of the command, on a slow phone: the Play Store restart runs to its end" \
        sh -c '[ "$1" = 0 ] && [ "$(cat "$2" 2>/dev/null)" = "force-stop com.android.vending" ]' sh $hrc "$C/r.done"
else
    skipped "Play Store restart after a hangup (needs python3)"
fi

# am that does not end (a busy system server): the command returns, and its
# output is closed, while am still runs (the WebUI and the installer read until
# then). Nothing is locked meanwhile: the next change works and has its own
# restart. A lock another command makes is not removed when am ends.
held() { PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_AM_FLAG=$C/r "$SH" "$ROOT/module/play-detach" "$@"; }
for c in add remove set clear import restore scan; do
    list_change $c
    # shellcheck disable=SC2086
    got=$(held $change 2>&1)
    rc=$?
    check "$c while am hangs: returns with its output closed, exit 0, its own messages only" \
        sh -c '[ "$1" = 0 ] && [ "$2" = "$3" ] && [ ! -e "$4" ]' sh $rc "$got" "$says" "$C/r.done"
    check "$c while am hangs: no lock or temporary file left" no_leftover
    # it ends before the next case empties the folder
    [ $c = scan ] || { : >"$C/r.go"; until_ok done_lines "force-stop com.android.vending"; }
done
# (the am of the scan above still hangs)
got=$(held add com.example.next 2>&1)
check "a change while the am of the last one hangs: works" \
    sh -c '[ "$1" = 0 ] && [ "$2" = "Detached: com.example.next" ] && [ ! -e "$3" ]' sh $? "$got" "$C/r.done"
got=$(held scan 2>&1)
check "scan while the am of the last one hangs: works" sh -c '[ "$1" = 0 ] && [ "$2" = "Scan done, auto-detach is on" ]' sh $? "$got"
mkdir "$PD_DATA_DIR/list.lock" "$PD_DATA_DIR/scan.lock"
: >"$C/r.go"
until_ok done_lines "force-stop com.android.vending
force-stop com.android.vending"
check "two changes, am hanging: one restart each, both run to their end" [ $? = 0 ]
sleep 0.5
check "am ends after its command: the locks of other commands are left alone" \
    sh -c '[ -d "$1/list.lock" ] && [ -d "$1/scan.lock" ]' sh "$PD_DATA_DIR"
rmdir "$PD_DATA_DIR/list.lock" "$PD_DATA_DIR/scan.lock"

# am that fails: the change is made, nothing of it is shown
fresh
(PD_TEST_AM_FAIL=1; export PD_TEST_AM_FAIL; pd add com.example.a)
check "am fails: exit 0, the list changed, its error is not shown" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Detached: com.example.a" ] && [ ! -s "$3" ] && [ "$(cat "$4")" = com.example.a ]' \
    sh $? "$C/out" "$C/err" "$PD_DATA_DIR/detach.list"
until_ok am_calls_from 1
sleep 0.5
check "am fails: it is not called a second time" [ "$(am_calls)" = 1 ]

# setsid and nohup of a phone: busybox and toybox know no option -f (busybox
# setsid has only -c, which takes the terminal), so a call with one does not
# start am there, also when the setsid of this computer would
mkdir -p "$STUBS/phone-tools"
for t in setsid nohup; do
    have $t || continue
    # (mksh has an alias nohup: the path is wanted)
    printf '#!/bin/sh\ncase "$1" in -*) echo "%s: unknown option $1" >&2; exit 1 ;; esac\nexec %s "$@"\n' \
        $t "$(unalias -a; command -v $t)" >"$STUBS/phone-tools/$t"
    "$REAL_CHMOD" 755 "$STUBS/phone-tools/$t"
done
fresh
PATH="$STUBS/phone-tools:$PATH" pd add com.example.a
rc=$?
until_ok am_calls_from 1
check "add with the setsid and nohup of a phone: exit 0, its message, the Play Store restarted" \
    sh -c '[ "$1$2" = 00 ] && [ "$(cat "$3")" = "Detached: com.example.a" ] && [ ! -s "$4" ]' sh $rc $? "$C/out" "$C/err"

# Exactly one restart for each change (a second one would come within the
# second waited at the end), none for the same list
fresh
ad_apps com.example.one
pd autodetach on
: >"$WORK/calls.log"
printf 'com.example.c\n' >"$C/in.txt"
n=0
missing=
for c in "add com.example.a com.example.b" "remove com.example.a" "set com.example.d" "import $C/in.txt" \
    "restore $C/in.txt" clear scan; do
    ad_apps com.example.one com.example.new
    # shellcheck disable=SC2086
    pd $c || missing="$missing exit:${c%% *}"
    n=$((n + 1))
    until_ok am_calls_from $n || { missing="$missing ${c%% *}"; break; }
done
check "add, remove, set, import, restore, clear, scan: each restarts the Play Store${missing:+ (not:$missing)}" [ -z "$missing" ]
pd set com.example.new
pd scan
sleep 1
check "seven changes, then the same list again: seven restarts, no other call of am" \
    sh -c '[ "$1" = 7 ] && [ "$(grep -c "^am " "$2")" = 7 ]' sh "$(am_calls)" "$WORK/calls.log"

# Two changes at the same moment: none is lost, one restart each
fresh
for p in a b; do
    PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.$p >"$C/$p.out" 2>&1 &
    eval "${p}pid=\$!"
done
wait "$apid"
arc=$?
wait "$bpid"
check "two changes at the same moment: both exit 0 with their own message" \
    sh -c '[ "$1$2" = 00 ] && [ "$(cat "$3/a.out" "$3/b.out")" = "$(printf "Detached: com.example.a\nDetached: com.example.b")" ]' sh $arc $? "$C"
check "two changes at the same moment: none lost" list_is "com.example.a
com.example.b"
until_ok am_calls_from 2
sleep 0.5
check "two changes at the same moment: two restarts" [ "$(am_calls)" = 2 ]

# The scan as the background watcher starts it: in the background, no input,
# no output
list_change scan
(
    PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" scan >/dev/null 2>&1
    echo $? >"$C/rc"
) </dev/null &
wait $!
until_ok am_calls_from 1
check "scan started by the background watcher: exit 0, the app detached, the Play Store restarted" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = 0 ] && grep -qx com.example.new "$3"' sh $? "$C/rc" "$PD_DATA_DIR/detach.list"

# A hangup still ends a command that is not finished: exit 1 from its own
# handling of the signal (bash cleans up without it too, the shells of a phone
# do not), no lock and no temporary file left, and the next one works. Before
# the restart (in the sort of the new list) and after it (in the notification
# of a scan).
"$SH" -c 'trap "exit 7" HUP; kill -HUP $$; exit 0'
if [ $? = 7 ]; then
    fresh
    : >"$C/h.wait"
    PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_SORT_FLAG=$C/h "$SH" "$ROOT/module/play-detach" add com.example.a >"$C/h.out" 2>&1 &
    echo $! >"$C/h.pid"
    kill_at "$C/h" HUP "$C/h.pid"
    killer=$!
    wait "$(cat "$C/h.pid")"
    src=$?
    wait "$killer"
    check "add ended by a hangup in its change: exit 1, no lock or temporary file left" \
        sh -c '[ "$1" = 1 ] && [ -e "$2" ] && [ "$3" = 0 ]' sh $src "$C/h.reached" "$(no_leftover; echo $?)"
    pd add com.example.b
    check "add ended by a hangup in its change: the next change works" \
        sh -c '[ "$1" = 0 ] && grep -qx com.example.b "$2"' sh $? "$PD_DATA_DIR/detach.list"

    mkdir -p "$STUBS/hold-su"
    {
        echo '#!/bin/sh'
        hold | sed 's/\$1/$PD_TEST_SU_FLAG/g'
    } >"$STUBS/hold-su/su"
    "$REAL_CHMOD" 755 "$STUBS/hold-su/su"
    list_change scan
    : >"$C/h.wait"
    PATH="$STUBS/hold-su:$STUBS:$PATH" PD_BB=1 PD_TEST_SU_FLAG=$C/h "$SH" "$ROOT/module/play-detach" scan >"$C/h.out" 2>&1 &
    echo $! >"$C/h.pid"
    kill_at "$C/h" HUP "$C/h.pid"
    killer=$!
    wait "$(cat "$C/h.pid")"
    src=$?
    wait "$killer"
    check "scan ended by a hangup after its restart: exit 1, no lock or temporary file left" \
        sh -c '[ "$1" = 1 ] && [ -e "$2" ] && [ "$3" = 0 ]' sh $src "$C/h.reached" "$(no_leftover; echo $?)"
    until_ok am_calls_from 1
    check "scan ended by a hangup after its restart: the app detached, the Play Store restarted" \
        sh -c '[ "$1" = 0 ] && grep -qx com.example.new "$2"' sh $? "$PD_DATA_DIR/detach.list"
else
    skipped "a command ended by a hangup (HUP is ignored here)"
fi

# Started with hangups ignored (nohup): works as always
fresh
(trap '' HUP; pd add com.example.a)
rc=$?
until_ok am_calls_from 1
check "add started with hangups ignored: exit 0, its message, the Play Store restarted" \
    sh -c '[ "$1$2" = 00 ] && [ "$(cat "$3")" = "Detached: com.example.a" ] && [ ! -s "$4" ]' sh $rc $? "$C/out" "$C/err"

# ---------------------------------------------------------------------------
# restore of a file that was cut off. The first line of a backup says how many
# packages it holds. A file with 0 bytes, or one that holds fewer and whose
# last line has no line end, is refused: exit 1, an error, the list, the
# history, the automatic backup and the Play Store left alone. A file that
# holds fewer but ends with a whole line is restored, with a warning that
# names both numbers. Every other file is restored as it always was.
# ---------------------------------------------------------------------------

# bk_line <n>: the first line of a backup of n packages, without its line end
bk_line() { printf '# Play Detach backup, 2001-02-03 04:05, %s package(s)' "$1"; }
# bk_names <n>: n package names in sorted order, one per line
bk_names() { awk -v n="$1" 'BEGIN { for (i = 1; i <= n; i++) printf "com.example.n%04d\n", i }'; }
# bk_state: the list, the history and the automatic backup, with the list
# file's inode and time; bk_reset: a list of two apps and its automatic
# backup, made without a restart of the Play Store
bk_state() {
    stat -c %i.%Y "$PD_DATA_DIR/detach.list"
    for bk_f in "$PD_DATA_DIR/detach.list" "$PD_DATA_DIR/history.log" "$AB"; do
        echo "== $bk_f"
        cat "$bk_f" 2>/dev/null
    done
}
bk_reset() {
    printf 'com.example.keep\ncom.example.stay\n' >"$PD_DATA_DIR/detach.list"
    { bk_line 2 && printf '\ncom.example.keep\ncom.example.stay\n'; } >"$AB"
    "$REAL_RM" -f "$PD_DATA_DIR/history.log"
}
# bk_refused <what the file is> [file]: restores it and checks the refusal
bk_refused() {
    bk_what=$1
    shift
    bk_before=$(bk_state)
    pd restore "$@"
    check "restore of $bk_what: exit 1 with an error, nothing restored" \
        sh -c '[ "$1" = 1 ] && grep -q "^Error: ." "$2" && ! grep -q "^Restored" "$3"' sh $? "$C/err" "$C/out"
    check "restore of $bk_what: list, history and automatic backup untouched" [ "$(bk_state)" = "$bk_before" ]
    bk_reset
}
# bk_restored <what> <file> <list wanted> [quiet]: exit 0, the list and the
# line as always; with quiet also nothing on stderr
bk_restored() {
    pd restore "$2"
    bk_rc=$?
    bk_n=0
    [ -z "$3" ] || bk_n=$(printf '%s\n' "$3" | wc -l)
    if [ $bk_rc = 0 ] && list_is "$3" && [ "$(cat "$C/out")" = "Restored $((bk_n)) package(s) from $2" ] &&
        { [ "$4" != quiet ] || [ ! -s "$C/err" ]; }; then
        ok "restore of $1"
    else
        no "restore of $1"
    fi
}
# bk_warned <said> <held>: stderr names both numbers (the scratch path left out)
bk_warned() {
    for bk_n in "$1" "$2"; do
        sed "s|$C||g" "$C/err" | grep -Eq "(^|[^0-9A-Za-z])$bk_n([^0-9A-Za-z]|\$)" || return 1
    done
}

# Refused
fresh
AB=$PD_STORAGE/Play-Detach/play-detach-auto.txt
F=$PD_STORAGE/Download/copy.txt
bk_reset
: >"$F"
bk_refused "an empty file" "$F"
{ bk_line 4 && printf '\ncom.example.a\ncom.example.b\ncom.exa'; } >"$F"
bk_refused "a backup cut off inside a name" "$F"
{ bk_line 4 && printf '\ncom.example.a\ncom.example.b\ncom.example.c'; } >"$F"
bk_refused "a backup cut off right after a name, before its line end" "$F"
{ bk_line 10 && echo && bk_names 8 && printf com.example.n0009; } >"$F"
bk_refused "a backup of ten apps cut off in the ninth" "$F"
{ bk_line 4 && printf '\r\ncom.example.a\r\ncom.example.b\r\ncom.exa'; } >"$F"
bk_refused "a backup with CR line ends cut off inside a name" "$F"
{ bk_line 4 && printf '\r\ncom.example.a\r\ncom.example.b\r'; } >"$F"
bk_refused "a backup with CR line ends cut off between a CR and its line feed" "$F"
{ bk_line 4 && printf '\n\n# my apps\ncom.example.a\n\n# more\ncom.example.b\ncom.exa'; } >"$F"
bk_refused "a cut off backup with blank lines and comments" "$F"
bk_line 4 >"$F"
bk_refused "a backup cut off at the end of its first line" "$F"
printf '# Play Detach backup, 2001-02-03 04:05, 1' >"$F"
bk_refused "a backup cut off inside the number of its first line" "$F"
printf '# Play Detach backup, 2001-02-03 04:05, 0 pack' >"$F"
bk_refused "a backup of no app cut off after the number of its first line" "$F"
printf '# Play Detach backup, 2001-0' >"$F"
bk_refused "a backup cut off inside the date of its first line" "$F"
printf '# Play Det' >"$F"
bk_refused "a backup cut off inside the name in its first line" "$F"
{ bk_line 4 && printf '\ncom.example.a\ncom.exa'; } >"$PD_STORAGE/Play-Detach/play-detach-backup.txt"
bk_refused "the default backup, cut off"
{ bk_line 4 && printf '\ncom.example.a\ncom.exa'; } >"$AB"
bk_refused "the automatic backup, cut off" "$AB"
# (restart_store runs am in the background)
sleep 1
check "restore of a file that was cut off: the Play Store is not restarted" not grep -q '^am force-stop' "$WORK/calls.log"

# Fewer names than the first line says, whole lines: restored, with a warning
{ bk_line 12 && echo && bk_names 11; } >"$F"
bk_restored "a backup with one line taken out: the names it holds" "$F" "$(bk_names 11)"
check "restore of a backup with one line taken out: a warning names both numbers" bk_warned 12 11
{ bk_line 14 && echo && bk_names 9; } | sed "s/\$/$(printf '\r')/" >"$F"
bk_restored "a backup with CR line ends and lines taken out: the names it holds" "$F" "$(bk_names 9)"
check "restore of a backup with CR line ends and lines taken out: a warning names both numbers" bk_warned 14 9
bk_reset
{ bk_line 12 && echo; } >"$F"
bk_restored "a backup cut off right after its first line: the list is emptied" "$F" ""
check "restore of a backup cut off right after its first line: a warning names both numbers" bk_warned 12 0
check "restore of a backup cut off right after its first line: the automatic backup is kept" grep -qx com.example.keep "$AB"

# Restored in full, as always, without a warning
fresh
AB=$PD_STORAGE/Play-Detach/play-detach-auto.txt
F=$PD_STORAGE/Download/copy.txt
bk_reset
abc="com.example.a
com.example.b
com.example.c"
: >"$WORK/calls.log"
{ bk_line 3 && printf '\n%s\n' "$abc"; } >"$F"
bk_restored "a whole backup of an earlier version: all names, no warning" "$F" "$abc" quiet
sleep 1
check "restore of a whole backup: history, automatic backup and Play Store restart" \
    sh -c 'grep -q " detach restore com.example.c\$" "$1" && [ "$(grep -v "^#" "$2")" = "$3" ] && grep -q "^am force-stop com.android.vending" "$4"' \
    sh "$PD_DATA_DIR/history.log" "$AB" "$abc" "$WORK/calls.log"
bk_restored "a whole backup when the list is the same already: no warning" "$F" "$abc" quiet
{ bk_line 1 && printf '\ncom.example.a\n'; } >"$F"
bk_restored "a backup of one app: no warning" "$F" com.example.a quiet
{ bk_line 0 && echo; } >"$F"
bk_restored "a backup of no app: the list is emptied, no warning" "$F" "" quiet
check "restore of a backup of no app: the automatic backup is kept" grep -qx com.example.a "$AB"
bk_restored "the automatic backup after the list was emptied: no warning" "$AB" com.example.a quiet
bk_names 2048 >"$PD_DATA_DIR/detach.list"
pd backup "$F"
pd clear
bk_restored "a backup of as many apps as the list can hold: all names, no warning" "$F" "$(bk_names 2048)" quiet
bk_reset
{ bk_line 2049 && echo && bk_names 2049; } >"$F"
pd restore "$F"
check "restore of a backup of one app too many: its own error, exit 1, list kept" \
    sh -c '[ "$1" = 1 ] && grep -q "^Error: too many packages: 2049 " "$2" && grep -qx com.example.keep "$3"' sh $? "$C/err" "$PD_DATA_DIR/detach.list"
{ bk_line 3 && printf '\ncom.example.a\ncom.example.b com.example.c\ncom.example.d\n'; } >"$F"
pd restore "$F"
check "restore of a backup with two names on a line: its own error, exit 1, list kept" \
    sh -c '[ "$1" = 1 ] && grep -qF "invalid package name" "$2" && grep -qx com.example.keep "$3"' sh $? "$C/err" "$PD_DATA_DIR/detach.list"

# Edited by hand, or through another program
{ bk_line 2 && printf '\n%s\n' "$abc"; } >"$F"
bk_restored "a backup with a name added by hand: no warning" "$F" "$abc" quiet
{ bk_line 2 && printf '\n%s' "$abc"; } >"$F"
bk_restored "a backup with a name added by hand without a line end: no warning" "$F" "$abc" quiet
{ bk_line 9 && echo && bk_names 10; } >"$F"
bk_restored "a backup of nine apps with a tenth added by hand: no warning" "$F" "$(bk_names 10)" quiet
{ bk_line 3 && printf '\n%s' "$abc"; } >"$F"
bk_restored "a backup with all names whose last line end is gone" "$F" "$abc"
check "restore of a backup with all names whose last line end is gone: a warning names the last one" grep -q '^Warning: .*com\.example\.c$' "$C/err"
{ bk_line 1 && printf '\ncom.example.sing'; } >"$F"
bk_restored "a backup of one app cut off inside its name" "$F" com.example.sing
check "restore of a backup of one app cut off inside its name: a warning names it" grep -q '^Warning: .*com\.example\.sing$' "$C/err"
{ bk_line 3 && printf '\n%s\n  ' "$abc"; } >"$F"
bk_restored "a whole backup with spaces after its last line: no warning" "$F" "$abc" quiet
{ bk_line 3 && printf '\ncom.example.a\ncom.example.b\ncom.example.b\n'; } >"$F"
bk_restored "a backup with a name twice" "$F" "com.example.a
com.example.b"
{ bk_line 3 && printf '\ncom.example.a\ncom.example.b\ncom.example.b'; } >"$F"
bk_restored "a backup with a name twice whose last line end is gone" "$F" "com.example.a
com.example.b"
{ bk_line 3 && printf '\n%s\n' "$abc"; } | sed "s/\$/$(printf '\r')/" >"$F"
bk_restored "a whole backup with CR line ends: no warning" "$F" "$abc" quiet
{ bk_line 3 && printf '\n\n# my apps\n  com.example.a  \n\ncom.example.b\n\tcom.example.c\n\n# the end'; } >"$F"
bk_restored "a whole backup with blank lines, spaces and comments: no warning" "$F" "$abc" quiet
{ echo '# from my old phone' && bk_line 3 && printf '\n%s\n' "$abc"; } >"$F"
bk_restored "a whole backup with a comment above its first line: no warning" "$F" "$abc" quiet
F2="$PD_STORAGE/Download/my list (copy).txt"
{ bk_line 3 && printf '\n%s\n' "$abc"; } >"$F2"
bk_restored "a whole backup whose file name has spaces: no warning" "$F2" "$abc" quiet
bk_reset
cp "$F2" "$PD_STORAGE/Download/-copy.txt"
bk_here=$(pwd)
cd "$PD_STORAGE/Download" || exit 2
bk_restored "a whole backup whose file name starts with a dash: no warning" -copy.txt "$abc" quiet
cd "$bk_here" || exit 2

# Files without the first line of a backup
bk_reset
printf '%s\n' "$abc" >"$F"
bk_restored "a plain list: no warning" "$F" "$abc" quiet
bk_reset
printf '%s' "$abc" >"$F"
bk_restored "a plain list without a line end at its end: no warning" "$F" "$abc" quiet
printf com.example.a >"$F"
bk_restored "a single name without a line end: no warning" "$F" com.example.a quiet
printf '# Play Detach backup of my old phone\n%s\n' "$abc" >"$F"
bk_restored "a plain list whose comment only looks like a first line: no warning" "$F" "$abc" quiet
printf '# Play Detach list, 3 package(s)\n%s\n' "$abc" >"$F"
bk_restored "a list copied from the WebUI: no warning" "$F" "$abc" quiet
bk_reset
printf '# Play Detach list, 3 package(s)\n%s' "$abc" >"$F"
bk_restored "a list copied from the WebUI, saved without a line end: no warning" "$F" "$abc" quiet
echo >"$F"
bk_restored "a file with only a line end: the list is emptied, no warning" "$F" "" quiet
bk_reset
echo '# no apps' >"$F"
bk_restored "a file with only a comment: the list is emptied, no warning" "$F" "" quiet
bk_reset
printf '# no apps' >"$F"
bk_restored "a file with only a comment and no line end: the list is emptied, no warning" "$F" "" quiet

# A list edited by hand, backed up and restored: its comments, blank lines,
# repeated names or missing last line end never make the backup look cut off
printf '# my apps\r\n\r\n  com.example.a\r\ncom.example.b\n\n# more\ncom.example.c\ncom.example.c\n' >"$PD_DATA_DIR/detach.list"
pd backup "$F"
pd clear
bk_restored "the backup of a list with comments, blank lines and a name twice" "$F" "$abc"
printf '# my apps\n\ncom.example.a\n\n# more\ncom.example.b\ncom.example.c\n' >"$PD_DATA_DIR/detach.list"
pd backup "$F"
pd clear
bk_restored "the backup of a list with comments and blank lines: no warning" "$F" "$abc" quiet
printf '%s' "$abc" >"$PD_DATA_DIR/detach.list"
pd backup "$F"
pd clear
bk_restored "the backup of a list without a line end at its end: no warning" "$F" "$abc" quiet
printf com.example.a >"$PD_DATA_DIR/detach.list"
pd backup "$F"
pd clear
bk_restored "the backup of a single name without a line end: no warning" "$F" com.example.a quiet

# import adds the names a file holds, whatever its first line says
bk_reset
{ bk_line 4 && printf '\ncom.example.a\ncom.exa'; } >"$F"
pd import "$F"
check "import of a backup that was cut off: its names are added, no warning" \
    sh -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "Imported 2 package(s)" ] && [ ! -s "$3" ] && [ "$(cat "$4")" = "$5" ]' \
    sh $? "$C/out" "$C/err" "$PD_DATA_DIR/detach.list" "com.exa
com.example.a
com.example.keep
com.example.stay"
: >"$F"
pd import "$F"
check "import of an empty file: its own error, exit 1" \
    sh -c '[ "$1" = 1 ] && [ "$(cat "$2")" = "Error: no packages in $3" ]' sh $? "$C/err" "$F"

# A restore of a cut off file, then a change: no lock or temporary file is in
# the way. A restore ended by a signal (while it makes the list lock) changes
# nothing, and the same restore then works. A change in the same moment as a
# restore waits for it, and neither is lost.
fresh
AB=$PD_STORAGE/Play-Detach/play-detach-auto.txt
F=$PD_STORAGE/Download/copy.txt
bk_reset
{ bk_line 4 && printf '\ncom.example.a\ncom.exa'; } >"$F"
pd restore "$F"
pd add com.example.new
check "add after a restore of a cut off file: works, no lock or temporary file left" \
    sh -c '[ "$1" = 0 ] && grep -qx com.example.new "$2/detach.list" && ! ls -A "$2" | grep -q -e "lock" -e "[.]tmp[.]"' sh $? "$PD_DATA_DIR"
bk_reset
{ bk_line 3 && printf '\n%s\n' "$abc"; } >"$F"
bk_before=$(bk_state)
: >"$C/r.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MKDIR_FLAG=$C/r "$SH" "$ROOT/module/play-detach" restore "$F" >"$C/r.out" 2>&1 &
echo $! >"$C/r.pid"
kill_at "$C/r" TERM "$C/r.pid"
killer=$!
wait "$(cat "$C/r.pid")"
src=$?
wait "$killer"
check "restore ended by TERM: exit not 0, list, history and automatic backup untouched, no lock left" \
    sh -c '[ -e "$1.reached" ] && [ "$2" != 0 ] && [ "$3" = "$4" ] && [ ! -e "$5/list.lock" ]' \
    sh "$C/r" "$src" "$(bk_state)" "$bk_before" "$PD_DATA_DIR"
bk_restored "the same backup after a restore that was ended: no warning" "$F" "$abc" quiet
bk_reset
"$REAL_RM" -f "$C/r.reached"
: >"$C/r.wait"
PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MKDIR_FLAG=$C/r "$SH" "$ROOT/module/play-detach" restore "$F" >"$C/r.out" 2>&1 &
bk_rpid=$!
i=0
while [ ! -e "$C/r.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.new >"$C/a.out" 2>&1 &
bk_apid=$!
"$REAL_RM" -f "$C/r.wait"
wait "$bk_rpid"
src=$?
wait "$bk_apid"
check "restore and add in the same moment: both work, no app is lost" \
    sh -c '[ "$1" = 0 ] && [ "$2" = 0 ] && [ "$(cat "$3")" = "$4" ]' sh $src $? "$PD_DATA_DIR/detach.list" "$abc
com.example.new"

# ---------------------------------------------------------------------------
# A change of the list, its automatic backup and the restart of the Play
# Store. The running Play Store keeps the list it read when it started, so a
# change that is on the list is in force only after a restart that came after
# it, also when the command is ended while it makes the backup. Every change
# restarts the Play Store once and has its backup complete when it ends.
# Each case has its own folder: data, storage, out, err, rc, am.log (one line
# per call, with the list as it was then) and at-end (the automatic backup
# right after the command ended).
# ---------------------------------------------------------------------------

RS=$WORK/restart
RS_AUTO=Play-Detach/play-detach-auto.txt
mkdir -p "$RS/bin" "$RS/noam"
# PD_TEST_AM_FLAG: an am that does not come back: it waits (hold), and after
# 10 s it leaves <flag>.late and ends
cat >"$RS/bin/am" <<'EOF'
#!/bin/sh
echo "am $* [$(tr '\n' ' ' <"$PD_DATA_DIR/detach.list" 2>/dev/null)]" >>"${PD_DATA_DIR%/data}/am.log"
[ -n "$PD_TEST_AM_FLAG" ] || exit 0
i=0
while [ -e "$PD_TEST_AM_FLAG.wait" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
[ $i -lt 100 ] || : >"$PD_TEST_AM_FLAG.late"
EOF
# an am without a running system: what cmd prints and returns then
cat >"$RS/noam/am" <<'EOF'
#!/bin/sh
echo "cmd: Can't find service: activity" >&2
exit 20
EOF
# mv that stops (PD_TEST_AUTO_FLAG, as the hold of the other stubs) or takes
# a second (PD_TEST_AUTO_SLOW) when it puts the automatic backup in place,
# and fails when it puts the list in place (PD_TEST_LIST_FAIL)
cat >"$RS/bin/mv" <<EOF
#!/bin/sh
for a; do :; done
case "\$a" in */play-detach-auto.txt)
    [ -z "\$PD_TEST_AUTO_SLOW" ] || sleep 1
    if [ -n "\$PD_TEST_AUTO_FLAG" ]; then
        : >"\$PD_TEST_AUTO_FLAG.reached"; i=0
        while [ -e "\$PD_TEST_AUTO_FLAG.wait" ] && [ \$i -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done
    fi ;;
*/detach.list) [ -z "\$PD_TEST_LIST_FAIL" ] || exit 1 ;;
esac
exec $REAL_MV "\$@"
EOF
"$REAL_CHMOD" 755 "$RS/bin/am" "$RS/bin/mv" "$RS/noam/am"

# rs_phone <case>: com.example.old and com.example.two are on the list
rs_phone() {
    D=$RS/$1
    mkdir -p "$D/data" "$D/storage/Download" "$D/storage/Play-Detach"
    : >"$D/am.log"
    printf 'com.example.old\ncom.example.two\n' >"$D/data/detach.list"
}
# rs_start [VAR=value...] <command...>: play-detach for the case in $D, in
# the background; RS_SETSID=setsid: as the first process of its own group
rs_start() {
    (
        while :; do case "$1" in [A-Z]*=*) export "$1"; shift ;; *) break ;; esac; done
        exec env PATH="${RS_PRE:+$RS_PRE:}$RS/bin:$STUBS:$PATH" PD_BB=1 PD_DATA_DIR="$D/data" PD_STORAGE="$D/storage" \
            PD_TEST_PM="$D/pm.txt" $RS_SETSID "$SH" "$ROOT/module/play-detach" "$@" >"$D/out" 2>"$D/err"
    ) &
    echo $! >"$D/pid"
}
# rs_wait <case>: until its command ended; keeps the exit status and the
# automatic backup as it is at that moment
rs_wait() {
    wait "$(cat "$RS/$1/pid")" 2>/dev/null
    echo $? >"$RS/$1/rc"
    cp "$RS/$1/storage/$RS_AUTO" "$RS/$1/at-end" 2>/dev/null
}
rs_run() {
    rs_start "$@"
    rs_wait "${D##*/}"
}
# rs_change <kind> [VAR=value]: one change of each kind; rs_new <kind>: the
# list after it
rs_change() {
    rs_k=$1
    shift
    printf 'com.example.new\ncom.example.old\n' >"$D/file.txt"
    case "$rs_k" in
        add) rs_start "$@" add com.example.new ;;
        remove) rs_start "$@" remove com.example.two ;;
        set) rs_start "$@" set com.example.old com.example.new ;;
        import | restore) rs_start "$@" "$rs_k" "$D/file.txt" ;;
        scan)
            rs_sideloaded new
            rs_start "$@" scan
            ;;
    esac
}
rs_new() {
    case "$1" in
        remove) echo "com.example.old " ;;
        set | restore) echo "com.example.new com.example.old " ;;
        *) echo "com.example.new com.example.old com.example.two " ;;
    esac
}
# rs_sideloaded <name...>: automatic detach is on, com.example.<name> are new
rs_sideloaded() {
    : >"$D/data/auto-detach"
    echo com.example.old >"$D/data/seen.list"
    echo "package:com.example.old  installer=com.android.vending" >"$D/pm.txt"
    for a; do echo "package:com.example.$a  installer=com.google.android.packageinstaller"; done >>"$D/pm.txt"
}
rs_list() { tr '\n' ' ' <"$RS/$1/data/detach.list"; }
rs_rc() { [ "$(cat "$RS/$1/rc")" = "$2" ]; }
rs_restarts() { [ "$(grep -c '^am force-stop com\.android\.vending' "$RS/$1/am.log")" = "$2" ]; }
# rs_in_force <case> <list before>: the last restart came after the list got
# as it is now, or the command left the list as it was
rs_in_force() {
    now=$(rs_list "$1")
    [ "$now" != "$2" ] || return 0
    case "$(grep '^am force-stop com\.android\.vending' "$RS/$1/am.log" | tail -n 1)" in *" [$now]") return 0 ;; esac
    return 1
}
# rs_once <case> <list>: one restart, and it came with that list in place
rs_once() { rs_restarts "$1" 1 && rs_in_force "$1" none && [ "$(rs_list "$1")" = "$2" ]; }
# rs_saved <case> <list>: the automatic backup had that list when the command ended
rs_saved() { [ "$(grep -v '^#' "$RS/$1/at-end" 2>/dev/null | tr '\n' ' ')" = "$2" ]; }
# rs_until <seconds> <command...>: until the command is true, or that long
rs_until() {
    rs_end=$(($(date +%s) + $1))
    shift
    until "$@"; do
        [ "$(date +%s)" -lt "$rs_end" ] || return 1
        sleep 0.1
    done
}
rs_clean() { [ -z "$(ls -A "$RS/$1/data" | grep -e lock -e '\.tmp\.')" ] && [ -z "$(ls -A "$RS/$1/storage/Play-Detach" | grep '^\.')" ]; }

# Changes ended while the automatic backup is made: killed (each kind of
# change), ended by a signal, and by the hangup a closed terminal sends to
# all processes of the command. All are stopped there at the same time.
# "whole" is killed with all its processes, and its backup is not let go
# before the check: nothing of the command is left to restart anything.
RS_OLD="com.example.old com.example.two "
RS_KINDS="add remove set import restore scan"
RS_STOPPED="term hup"
if have setsid; then RS_STOPPED="$RS_STOPPED group"; fi
for k in $RS_KINDS; do
    rs_phone "kill-$k"
    : >"$D/hold.wait"
    rs_change "$k" "PD_TEST_AUTO_FLAG=$D/hold"
done
for k in $RS_STOPPED whole; do
    rs_phone "$k"
    : >"$D/hold.wait"
    RS_SETSID=
    case "$k" in group | whole) if have setsid; then RS_SETSID=setsid; fi ;; esac
    rs_change add "PD_TEST_AUTO_FLAG=$D/hold"
done
RS_SETSID=
rs_all_there() { for k in $RS_KINDS; do [ -e "$RS/kill-$k/hold.reached" ] || return 1; done; for k in $RS_STOPPED whole; do [ -e "$RS/$k/hold.reached" ] || return 1; done; }
rs_until 15 rs_all_there
check "change ended during its automatic backup: every command was stopped there" rs_all_there
rs_kills_in_force() { for k in $RS_KINDS; do rs_in_force "kill-$k" "$RS_OLD" || return 1; done; }
rs_stops_in_force() { for k in $RS_STOPPED; do rs_in_force "$k" "$RS_OLD" || return 1; done; }
# (a shell may name the killed jobs on stderr)
{
    for k in $RS_KINDS; do
        kill -9 "$(cat "$RS/kill-$k/pid")"
        "$REAL_RM" -f "$RS/kill-$k/hold.wait"
        rs_wait "kill-$k"
    done
} 2>/dev/null
# a restart that was asked for before the terminal is closed gets this time too
rs_until 3 eval 'rs_kills_in_force && rs_stops_in_force && rs_in_force whole "$RS_OLD"'
{
    if have setsid; then kill -9 "-$(cat "$RS/whole/pid")"; else kill -9 "$(cat "$RS/whole/pid")"; fi
    rs_wait whole
} 2>/dev/null
kill -TERM "$(cat "$RS/term/pid")"
kill -HUP "$(cat "$RS/hup/pid")"
if have setsid; then kill -HUP "-$(cat "$RS/group/pid")"; fi
for k in $RS_STOPPED; do
    "$REAL_RM" -f "$RS/$k/hold.wait"
    rs_wait "$k"
done
rs_until 3 rs_stops_in_force
check "add killed with all its processes during its automatic backup: the Play Store is restarted with the new list" rs_in_force whole "$RS_OLD"
"$REAL_RM" -f "$RS/whole/hold.wait"
for k in $RS_KINDS; do
    check "$k killed during its automatic backup: the Play Store is restarted with the new list" rs_in_force "kill-$k" "$RS_OLD"
done
check "add ended by a signal during its automatic backup: the Play Store is restarted with the new list" rs_in_force term "$RS_OLD"
check "add ended by a hangup during its automatic backup: the Play Store is restarted with the new list" rs_in_force hup "$RS_OLD"
if have setsid; then
    check "add in a terminal closed during its automatic backup: the Play Store is restarted with the new list" rs_in_force group "$RS_OLD"
else
    skipped "add in a terminal closed during its automatic backup (no setsid)"
fi
rs_ended() { rs_rc "$1" 1 && rs_clean "$1"; }
check "add ended by a signal during its automatic backup: exit 1, no lock or temporary file left" rs_ended term
# started with hangups ignored (nohup) no shell can catch one: the add goes on
"$SH" -c 'trap "exit 7" HUP; kill -HUP $$; exit 0'
if [ $? = 7 ]; then
    check "add ended by a hangup during its automatic backup: exit 1, no lock or temporary file left" rs_ended hup
    if have setsid; then
        check "add in a terminal closed during its automatic backup: exit 1, no lock or temporary file left" rs_ended group
    fi
else
    skipped "add ended by a hangup during its automatic backup, its exit (HUP is ignored here)"
fi
# the same command again, then another change
D=$RS/term
rs_run add com.example.new
check "the same add after a stopped one: exit 0, the app is on the list" \
    sh -c '[ "$1" = 0 ] && grep -qx com.example.new "$2"' sh "$(cat "$D/rc")" "$D/data/detach.list"
rs_until 2 rs_in_force term "$RS_OLD"
check "the same add after a stopped one: the Play Store was restarted with the new list by then" rs_in_force term "$RS_OLD"
rs_run add com.example.more
rs_until 5 rs_in_force term none
rs_more="com.example.more $(rs_new add)"
check "another change after a stopped one: backed up with both, the Play Store restarted" \
    sh -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' sh "$(cat "$D/rc")" "$(rs_list term)" "$rs_more"
check "another change after a stopped one: its automatic backup has both, the restart too" \
    eval 'rs_saved term "$rs_more" && rs_in_force term none'

# Changes that run to their end. All are started first; the restarts are
# counted once every one came and a second more for one too many.
for k in $RS_KINDS; do
    rs_phone "end-$k"
    rs_change "$k"
    rs_wait "end-$k"
done
rs_phone clear
printf '# a backup\ncom.example.old\ncom.example.two\n' >"$D/storage/$RS_AUTO"
rs_run clear
rs_phone last
printf 'com.example.old\n' >"$D/data/detach.list"
printf '# a backup\ncom.example.old\n' >"$D/storage/$RS_AUTO"
rs_run remove com.example.old
rs_phone first
"$REAL_RM" -f "$D/data/detach.list"
rs_run add com.example.new
rs_phone off
: >"$D/data/no-auto-backup"
rs_run add com.example.new
rs_phone nofolder
rmdir "$D/storage/Play-Detach"
rs_run add com.example.new
rs_phone unsaved
mkdir "$D/storage/$RS_AUTO"
rs_run add com.example.new
rs_phone slow
rs_run PD_TEST_AUTO_SLOW=1 add com.example.new
rs_phone noam
RS_PRE=$RS/noam
rs_run add com.example.new
RS_PRE=
# an am that does not come back
rs_phone stuckam
: >"$D/hold.wait"
rs_run "PD_TEST_AM_FLAG=$D/hold" add com.example.new
rs_kept_waiting=
[ ! -e "$D/hold.late" ] || rs_kept_waiting=1
"$REAL_RM" -f "$D/hold.wait"
# a backup without a change of the list
rs_phone turnon
: >"$D/data/no-auto-backup"
rs_run autobackup on
rs_phone copy
rs_run backup
# a list as an older version or a hand left it: comment, blank line, CR, not sorted
rs_phone older
printf '# my apps\r\ncom.example.two\r\n\r\ncom.example.old\r\n' >"$D/data/detach.list"
rs_run add com.example.old
# the automatic detach takes five new apps at once, not six
rs_phone five
rs_sideloaded a b c d e
rs_run scan
rs_phone six
rs_sideloaded a b c d e f
rs_run scan
# the list holds 2048 apps, not 2049
awk 'BEGIN { for (i = 1; i <= 2049; i++) print "com.example.n" i }' >"$RS/names.txt"
rs_phone full
sed 2049d "$RS/names.txt" >"$D/file.txt"
rs_run restore "$D/file.txt"
rs_phone overfull
rs_run restore "$RS/names.txt"
rs_phone unwritten
rs_run PD_TEST_SORT_FAIL=1 add com.example.new
rs_phone unplaced
rs_run PD_TEST_LIST_FAIL=1 add com.example.new
# ended before the list is written (while the list lock is made)
rs_phone early
: >"$D/hold.wait"
rs_start "PD_TEST_MKDIR_FLAG=$D/hold" add com.example.new
rs_until 10 [ -e "$D/hold.reached" ]
kill -TERM "$(cat "$D/pid")"
"$REAL_RM" -f "$D/hold.wait"
rs_wait early
# two changes at once: the second comes while the first makes its backup
rs_phone both
: >"$D/hold.wait"
rs_start "PD_TEST_AUTO_FLAG=$D/hold" add com.example.a
rs_until 10 [ -e "$D/hold.reached" ]
rs_first=$(cat "$D/pid")
rs_start add com.example.b
rs_second=$(cat "$D/pid")
rs_gone() { ! kill -0 "$1" 2>/dev/null; }
rs_until 1 rs_gone "$rs_second"
"$REAL_RM" -f "$D/hold.wait"
wait "$rs_first"
rs_first=$?
rs_wait both

rs_all_restarted() {
    for k in end-add end-remove end-set end-import end-restore end-scan clear last first off nofolder unsaved slow stuckam older five full; do
        rs_restarts "$k" 0 && return 1
    done
    ! rs_restarts both 0 && ! rs_restarts both 1
}
rs_until 5 rs_all_restarted
sleep 1
rs_done() { rs_rc "$1" 0 && [ "$(cat "$RS/$1/out")" = "$2" ] && [ ! -s "$RS/$1/err" ]; }
for k in $RS_KINDS; do
    check "$k: exit 0, the automatic backup has the new list when it ends" \
        eval 'rs_rc "end-$k" 0 && rs_saved "end-$k" "$(rs_new "$k")"'
    check "$k: the Play Store is restarted once, with the new list in place" rs_once "end-$k" "$(rs_new "$k")"
done
check "clear: exit 0, the automatic backup keeps the old list" eval 'rs_done clear "All apps re-attached" && rs_saved clear "$RS_OLD"'
check "clear: the Play Store is restarted once, with the empty list in place" rs_once clear ""
check "remove of the last app: exit 0, the automatic backup keeps the old list" \
    eval 'rs_done last "Re-attached: com.example.old" && rs_saved last "com.example.old "'
check "remove of the last app: the Play Store is restarted once, with the empty list in place" rs_once last ""
check "add of the first app: backed up, the Play Store restarted once with it" \
    eval 'rs_done first "Detached: com.example.new" && rs_saved first "com.example.new " && rs_once first "com.example.new "'
check "add with the automatic backup off: no backup, no warning, the Play Store restarted once" \
    eval 'rs_done off "Detached: com.example.new" && [ ! -e "$RS/off/storage/$RS_AUTO" ] && rs_once off "$(rs_new add)"'
check "add without the Play-Detach folder: backed up to Download, the Play Store restarted once" \
    eval 'rs_done nofolder "Detached: com.example.new" && grep -qx com.example.new "$RS/nofolder/storage/Download/play-detach-auto.txt" && rs_once nofolder "$(rs_new add)"'
check "add, the automatic backup not saved: exit 0, its message, the warning on stderr" \
    eval 'rs_rc unsaved 0 && [ "$(cat "$RS/unsaved/out")" = "Detached: com.example.new" ] &&
        [ "$(cat "$RS/unsaved/err")" = "Warning: the automatic backup could not be saved to $RS/unsaved/storage/$RS_AUTO" ]'
check "add, the automatic backup not saved: the Play Store is restarted once" rs_once unsaved "$(rs_new add)"
check "add, a backup that takes its time: complete when the command ends" \
    eval 'rs_done slow "Detached: com.example.new" && rs_saved slow "$(rs_new add)" && rs_once slow "$(rs_new add)"'
check "add, the Play Store cannot be restarted: exit 0, its message, no error of am" \
    eval 'rs_done noam "Detached: com.example.new" && rs_saved noam "$(rs_new add)"'
check "add, the restart of the Play Store does not come back: the command does not wait for it, backed up" \
    eval '[ -z "$rs_kept_waiting" ] && rs_done stuckam "Detached: com.example.new" && rs_saved stuckam "$(rs_new add)" && rs_once stuckam "$(rs_new add)"'
check "autobackup on: the list is saved, the Play Store is not restarted" \
    eval 'rs_done turnon "Automatic backup: on, $RS/turnon/storage/$RS_AUTO" && rs_saved turnon "$RS_OLD" && rs_restarts turnon 0'
check "backup: the list is saved, the Play Store is not restarted" \
    eval 'rs_rc copy 0 && grep -qx com.example.two "$RS/copy/storage/Play-Detach/play-detach-backup.txt" && rs_restarts copy 0'
check "add of a listed app to a list of an older version: the list written clean, backed up, the Play Store restarted once" \
    eval 'rs_done older "Already detached: com.example.old" && rs_saved older "$RS_OLD" && rs_once older "$RS_OLD"'
check "scan, as many new apps as are detached at once: backed up, the Play Store restarted once" \
    eval 'rs_rc five 0 && rs_saved five "$(rs_list five)" && grep -qx com.example.e "$RS/five/data/detach.list" && rs_once five "$(rs_list five)"'
check "scan, one new app more than that: the list stays, no backup, no restart" \
    eval 'rs_rc six 0 && [ "$(rs_list six)" = "$RS_OLD" ] && [ ! -e "$RS/six/at-end" ] && rs_restarts six 0'
check "restore of as many apps as the list holds: backed up, the Play Store restarted once" \
    eval 'rs_rc full 0 && rs_saved full "$(rs_list full)" && [ "$(wc -l <"$RS/full/data/detach.list")" = 2048 ] && rs_once full "$(rs_list full)"'
check "restore of one app more than that: exit 1, the list stays, no backup, no restart" \
    eval 'rs_rc overfull 1 && [ "$(rs_list overfull)" = "$RS_OLD" ] && [ ! -e "$RS/overfull/at-end" ] && rs_restarts overfull 0'
check "add, the list cannot be written: exit 1, the list stays, no backup, no restart" \
    eval 'rs_rc unwritten 1 && [ "$(rs_list unwritten)" = "$RS_OLD" ] && [ ! -e "$RS/unwritten/at-end" ] && rs_restarts unwritten 0'
check "add, the new list cannot be put in place: exit 1, the list stays, no backup, no restart" \
    eval 'rs_rc unplaced 1 && rs_clean unplaced && [ "$(rs_list unplaced)" = "$RS_OLD" ] && [ ! -e "$RS/unplaced/at-end" ] && rs_restarts unplaced 0'
check "add ended by a signal before the list is written: exit 1, the list stays, no backup, no restart" \
    eval 'rs_rc early 1 && rs_clean early && [ "$(rs_list early)" = "$RS_OLD" ] && [ ! -e "$RS/early/at-end" ] && rs_restarts early 0'
check "two changes at once: both exit 0, both on the list and in the automatic backup" \
    eval '[ "$rs_first" = 0 ] && rs_rc both 0 && [ "$(rs_list both)" = "com.example.a com.example.b $RS_OLD" ] && rs_saved both "$(rs_list both)"'
check "two changes at once: one restart each, the last with both on the list" eval 'rs_restarts both 2 && rs_in_force both none'
"$REAL_RM" -rf "$RS"

# ---------------------------------------------------------------------------
# The status after a reboot. The module reports each time the Play Store
# starts, so a report from before the boot says nothing about the module now:
# until the Play Store reports again the list is not in force yet. The boot
# time is worked out from the clock, which can be corrected by a few seconds
# after the boot, so a report of about that time counts as one of this boot.
# ---------------------------------------------------------------------------

bo_boot() {
    read -r up _ </proc/uptime
    boot=$(($(date +%s) - ${up%.*}))
}
# bo_report <seconds after the boot, less than 0: before it> [<step> | -]: the
# last report of the module and its self-check (-: none saved), the list is
# a minute older
bo_report() {
    bo_boot
    at=$((boot + $1))
    echo "loaded=$at packages=1" >"$PD_DATA_DIR/status"
    if [ "$2" = - ]; then "$REAL_RM" -f "$PD_DATA_DIR/hook"; else echo "hook=${2:-ok} api=36 at=$at" >"$PD_DATA_DIR/hook"; fi
    touch -d "@$((at - 60))" "$PD_DATA_DIR/detach.list"
}
bo_phone() {
    fresh
    mkdir -p "$C/noproc"
    echo com.example.app >"$PD_DATA_DIR/detach.list"
    bo_report "$@"
}
# bo_says <text>: status works, and that is its last line
bo_says() { PD_PROC=$C/noproc pd status && [ ! -s "$C/err" ] && [ "$(tail -n 1 "$C/out")" = "$1" ]; }
# bo_waits: status works, and its last line says that the list is not in force yet
bo_waits() {
    PD_PROC=$C/noproc pd status && [ ! -s "$C/err" ] || return 1
    case "$(tail -n 1 "$C/out")" in
        "The Play Store has not loaded the list yet." | "The list changed, it applies when the Play Store opens.") ;;
        *) return 1 ;;
    esac
}
BO_ACTIVE="Active: the Play Store uses the current list."
BO_NOTLOADED="Problem: the module did not load in the running Play Store. Is Zygisk active?"

bo_phone -3600
check "status after a reboot, the last report is an hour older than the boot: the list is not in force yet" bo_waits
bo_boot
bo_keys() {
    for k in "loaded=$at" loaded_packages=1 "list_changed=$((at - 60))" detached=1 hook=ok api=36 store_changed=0 autodetach=off not_loaded=0 store_started=0; do
        grep -qx "$k" "$C/out" || return 1
    done
    b=$(sed -n 's/^boot=//p' "$C/out")
    [ $((b - boot)) -ge -2 ] && [ $((b - boot)) -le 2 ]
}
check "status after a reboot, before the Play Store reports: its values are those of the last report" bo_keys
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=36 at=$now" >"$PD_DATA_DIR/hook"
check "status after a reboot, once the Play Store reported: active" bo_says "$BO_ACTIVE"
bo_phone -120
check "status after a reboot, the last report is two minutes older than the boot: the list is not in force yet" bo_waits
bo_phone -3600 -
check "status after a reboot, the last report has no saved self-check: the list is not in force yet" bo_waits

for s in -3 -1 0 1 3; do
    bo_phone "$s"
    case "$s" in
        -*) n="${s#-} s before the boot by a clock corrected since" ;;
        0) n="in the second of the boot" ;;
        *) n="$s s after the boot" ;;
    esac
    check "status, a report $n: active, the same on every call" \
        eval 'bo_says "$BO_ACTIVE" && bo_says "$BO_ACTIVE" && bo_says "$BO_ACTIVE"'
done

# a process that plays the running Play Store
sleep 60 &
bo_store=$!
bo_running() { PD_TEST_PIDOF=$bo_store bo_says "$1"; }
bo_phone 0
now=$(date +%s)
echo "loaded=$now packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=36 at=$now" >"$PD_DATA_DIR/hook"
check "status, the Play Store runs and reported: active" bo_running "$BO_ACTIVE"
check "status, the Play Store reported after the boot and was closed since: active" bo_says "$BO_ACTIVE"
bo_phone -3600
check "status after a reboot, the Play Store runs without the module: not loaded" bo_running "$BO_NOTLOADED"
: >"$PD_DATA_DIR/detach.list"
touch -d "@$((at - 60))" "$PD_DATA_DIR/detach.list"
check "status after a reboot, the Play Store runs without the module and no app is detached: no app is detached" bo_running "No app is detached."
kill "$bo_store"
wait "$bo_store" 2>/dev/null

bo_phone -3600 plt
check "status after a reboot, the last start failed: the failed step comes first" \
    bo_says "Problem: the module could not start in the Play Store (step: plt)."
bo_phone -3600 reverted
check "status after a reboot, the hook was undone in the last start: that comes first" \
    bo_says "Problem: your Zygisk undid the module's hook in the Play Store. Update ReZygisk or use Zygisk Next."
bo_phone -3600
echo "code=84021 name=44.1 changed=$(date +%s)" >"$PD_DATA_DIR/store"
check "status after a reboot, the Play Store was updated since: that comes first" \
    bo_says "The Play Store was updated, the module is checked when it opens."
bo_phone -3600
touch "$PD_DATA_DIR/detach.list"
check "status after a reboot, the list changed since: it applies when the Play Store opens" bo_waits
bo_phone 0
touch -d "@$at" "$PD_DATA_DIR/detach.list"
check "status, the list saved in the second of the report: active" bo_says "$BO_ACTIVE"
touch -d "@$((at + 1))" "$PD_DATA_DIR/detach.list"
check "status, the list saved a second after the report: it applies when the Play Store opens" \
    bo_says "The list changed, it applies when the Play Store opens."

# The self-check of the background watcher
bo_notes() { grep -c '^su 2000 -c cmd notification post' "$WORK/calls.log"; }
bo_check() { PD_PROC=$C/noproc pd check; }
bo_phone -3600
echo plt >"$PD_DATA_DIR/notified"
check "check after a reboot, the last start worked: no notification, an earlier note is cleared" \
    eval 'bo_check && [ "$(bo_notes)" = 0 ] && [ ! -e "$PD_DATA_DIR/notified" ]'
bo_phone -3600 plt
check "check after a reboot, the last start failed: notified once" \
    eval 'bo_check && bo_check && [ "$(bo_notes)" = 1 ] && [ "$(cat "$PD_DATA_DIR/notified")" = plt ]'

# ---------------------------------------------------------------------------
# A power loss right after a change of the list. A file system may store the
# rename before the content of the new file, and the list is then empty. So
# the content is forced out before the new file takes the place of the list.
# The commands that can do that are stand-ins here: they note which content
# they forced out, and mv compares it with the file it puts in place.
# Each case has its own folder: data, storage, out, err, rc, forced (the
# contents), renames ("safe" or "early") and whole (all of the storage flushed).
# ---------------------------------------------------------------------------

FO=$WORK/forced-out
FO_SETSID=
mkdir -p "$FO/bin"
REAL_DD=$(command -v dd)
# notes one file as forced out; PD_TEST_FORCE_FLAG: it waits (hold) first
cat >"$FO/bin/note-forced" <<'EOF'
#!/bin/sh
d=${PD_DATA_DIR%/data}
if [ -n "$PD_TEST_FORCE_FLAG" ]; then
    : >"$PD_TEST_FORCE_FLAG.reached"; i=0
    while [ -e "$PD_TEST_FORCE_FLAG.wait" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
fi
[ ! -f "$1" ] || cp "$1" "$d/forced/$(stat -c %i "$1")"
EOF
# fsync of toybox and busybox: one or more files. PD_TEST_FORCE: missing (as
# the shell reports it) or fails (a storage error)
cat >"$FO/bin/fsync" <<'EOF'
#!/bin/sh
[ "$PD_TEST_FORCE" != missing ] || { echo "sh: fsync: not found" >&2; exit 127; }
rc=0
for f; do
    case "$f" in -*) continue ;; esac
    if [ ! -e "$f" ]; then echo "fsync: $f: No such file or directory" >&2; rc=1
    elif [ "$PD_TEST_FORCE" = fails ]; then echo "fsync: can't sync '$f': I/O error" >&2; rc=1
    else note-forced "$f"; fi
done
exit $rc
EOF
# sync of toybox takes no file: it flushes all of the storage, whatever is given
cat >"$FO/bin/sync" <<'EOF'
#!/bin/sh
echo "sync $*" >>"${PD_DATA_DIR%/data}/whole"
for f in "$PD_DATA_DIR"/*; do note-forced "$f"; done
EOF
# dd forces its output file out at its end with conv=fsync
cat >"$FO/bin/dd" <<EOF
#!/bin/sh
$REAL_DD "\$@" || exit
of=\$(readlink "/proc/\$\$/fd/1") force=
for a; do case "\$a" in of=*) of=\${a#of=} ;; conv=*fsync*) force=1 ;; esac; done
[ -n "\$force" ] || exit 0
[ "\$PD_TEST_FORCE" != fails ] || { echo "dd: \$of: fsync: I/O error" >&2; exit 1; }
note-forced "\$of"
EOF
# the same commands started through busybox (its sync takes files) or toybox
cat >"$FO/bin/busybox" <<'EOF'
#!/bin/sh
a=$1
[ $# = 0 ] || shift
case "$a" in
    sync) [ $# = 0 ] || a=fsync ;;
    fsync | dd) ;;
    *) echo "$a: applet not found" >&2; exit 127 ;;
esac
exec "$a" "$@"
EOF
cat >"$FO/bin/toybox" <<'EOF'
#!/bin/sh
case "$1" in fsync | dd | sync) exec "$@" ;; esac
echo "toybox: Unknown command $1" >&2
exit 127
EOF
cat >"$FO/bin/mv" <<EOF
#!/bin/sh
src= dst=
for a; do src=\$dst dst=\$a; done
case "\$dst" in */detach.list)
    d=\${PD_DATA_DIR%/data}
    if cmp -s "\$src" "\$d/forced/\$(stat -c %i "\$src")" 2>/dev/null; then echo safe; else echo early; fi >>"\$d/renames" ;;
esac
exec $REAL_MV "\$@"
EOF
"$REAL_CHMOD" 755 "$FO/bin"/*

# fo_phone <case>: com.example.old and com.example.two are on the list
fo_phone() {
    D=$FO/$1
    mkdir -p "$D/data" "$D/storage/Download" "$D/storage/Play-Detach" "$D/forced"
    : >"$D/renames"
    printf 'com.example.old\ncom.example.two\n' >"$D/data/detach.list"
    printf 'com.example.new\ncom.example.old\n' >"$D/file.txt"
    # automatic detach is on, com.example.new is a new app
    : >"$D/data/auto-detach"
    echo com.example.old >"$D/data/seen.list"
    printf 'package:com.example.%s\n' "old  installer=com.android.vending" "new  installer=com.google.android.packageinstaller" >"$D/pm.txt"
}
# fo_start [VAR=value...] <command...>: play-detach for the case in $D;
# FO_SETSID=setsid: as the first process of its own group
fo_start() {
    (
        while :; do case "$1" in [A-Z]*=*) export "$1"; shift ;; *) break ;; esac; done
        exec env PATH="$FO/bin:$STUBS:$PATH" PD_BB=1 PD_DATA_DIR="$D/data" PD_STORAGE="$D/storage" PD_TEST_PM="$D/pm.txt" \
            $FO_SETSID "$SH" "$ROOT/module/play-detach" "$@" >"$D/out" 2>"$D/err"
    ) &
    fo_pid=$!
}
fo_run() {
    fo_start "$@"
    wait "$fo_pid"
    rc=$?
}
fo_list() { tr '\n' ' ' <"$D/data/detach.list"; }
fo_clean() { [ -z "$(ls -A "$D/data" | grep -e lock -e '\.tmp\.')" ]; }
# fo_changed <list>: the change worked, and that is the list
fo_changed() { [ "$rc" = 0 ] && [ "$(fo_list)" = "$1" ] && [ ! -s "$D/err" ] && fo_clean; }
# fo_until <command...>: until it is true, 15 s at most
fo_until() {
    i=0
    until "$@"; do
        [ $i -lt 150 ] || return 1
        sleep 0.1
        i=$((i + 1))
    done
}
FO_OLD="com.example.old com.example.two "
FO_NEW="com.example.new com.example.old com.example.two "

fo_whole=
fo_kind() { # fo_kind <name> <list after it> <command...>
    n=$1 want=$2
    shift 2
    fo_run "$@"
    check "$n: the new list is on the storage before it takes the place of the old one" \
        eval 'fo_changed "$want" && [ "$(sort -u "$D/renames")" = safe ]'
    [ ! -e "$D/whole" ] || fo_whole="$fo_whole $n"
}
fo_phone add
fo_kind add "$FO_NEW" add com.example.new
fo_phone remove
fo_kind remove "com.example.old " remove com.example.two
fo_phone set
fo_kind set "com.example.new com.example.old " set com.example.old com.example.new
fo_phone import
fo_kind import "$FO_NEW" import "$D/file.txt"
fo_phone restore
fo_kind restore "com.example.new com.example.old " restore "$D/file.txt"
fo_phone scan
fo_kind "automatic detach" "$FO_NEW" scan
fo_phone first
"$REAL_RM" -f "$D/data/detach.list"
fo_kind "add of the first app" "com.example.new " add com.example.new
fo_phone clear
fo_run clear
[ ! -e "$D/whole" ] || fo_whole="$fo_whole clear"
check "clear: the list is empty" fo_changed ""
check "a change of the list never flushes all of the storage" [ -z "$fo_whole" ]

# The list cannot be forced out: the change is made as always, and all of the
# storage is not flushed instead
for how in missing fails; do
    fo_whole=
    case "$how" in missing) n="the command to force a file out is missing" ;; *) n="forcing a file out fails" ;; esac
    fo_phone "$how-add"
    fo_run "PD_TEST_FORCE=$how" add com.example.new
    [ ! -e "$D/whole" ] || fo_whole="$fo_whole add"
    check "add, $n: works, no other message, backed up" \
        eval 'fo_changed "$FO_NEW" && [ "$(cat "$D/out")" = "Detached: com.example.new" ] && grep -qx com.example.new "$D/storage/Play-Detach/play-detach-auto.txt"'
    fo_phone "$how-scan"
    fo_run "PD_TEST_FORCE=$how" scan
    [ ! -e "$D/whole" ] || fo_whole="$fo_whole scan"
    check "automatic detach, $n: works" eval 'fo_changed "$FO_NEW" && grep -qx "Detached automatically: com.example.new" "$D/out"'
    check "a change of the list, $n: never flushes all of the storage instead" [ -z "$fo_whole" ]
done

# The same list as before: nothing takes its place
fo_phone same
touch -d @1000000000 "$D/data/detach.list"
fo_was=$(stat -c %i.%Y "$D/data/detach.list")
fo_run add com.example.old
check "add of a listed app: the list file is not written" \
    eval 'fo_changed "$FO_OLD" && [ ! -s "$D/renames" ] && [ "$(stat -c %i.%Y "$D/data/detach.list")" = "$fo_was" ]'

# An add that is ended while it forces the list out (or after its end, when it
# never does), and another change in that moment
fo_there() { [ -e "$D/hold.reached" ] || ! kill -0 "$fo_pid" 2>/dev/null; }
# fo_ended <signal> <process or group>: the add, ended there; fo_was: the list then
fo_ended() {
    : >"$D/hold.wait"
    fo_start "PD_TEST_FORCE_FLAG=$D/hold" add com.example.new
    fo_until fo_there
    {
        kill -"$1" "$2$fo_pid"
        "$REAL_RM" -f "$D/hold.wait"
        wait "$fo_pid"
    } 2>/dev/null
    fo_was=$(fo_list)
}
fo_goes_on() {
    { [ "$fo_was" = "$FO_OLD" ] || [ "$fo_was" = "$FO_NEW" ]; } && fo_run add com.example.more &&
        [ "$rc" = 0 ] && [ "$(fo_list)" = "com.example.more $fo_was" ]
}
fo_phone term
fo_ended TERM ""
check "add ended by a signal while the list is forced out: no lock or temporary file left" fo_clean
check "add ended by a signal while the list is forced out: the old or the new list, the next change works" fo_goes_on
if have setsid; then
    # with all its processes; its lock is taken over once it is old
    fo_phone kill
    FO_SETSID=setsid
    fo_ended KILL -
    FO_SETSID=
    [ ! -d "$D/data/list.lock" ] || touch -d @1000000000 "$D/data/list.lock"
    check "add killed while the list is forced out: the old or the new list, the next change works" fo_goes_on
else
    skipped "add killed while the list is forced out (no setsid)"
fi
fo_phone both
: >"$D/hold.wait"
fo_start "PD_TEST_FORCE_FLAG=$D/hold" add com.example.new
fo_until fo_there
fo_first=$fo_pid
fo_start add com.example.more
sleep 0.3
"$REAL_RM" -f "$D/hold.wait"
wait "$fo_first"
fo_first=$?
wait "$fo_pid"
rc=$?
check "another add while the list is forced out: both on the list" \
    eval '[ "$fo_first" = 0 ] && fo_changed "com.example.more $FO_NEW"'
"$REAL_RM" -rf "$FO"

# ---------------------------------------------------------------------------
# Automatic detach on a phone with apps on an adopted SD card. While the card
# is away its apps are not in the package list, but the system still knows
# them; an app that was removed is known nowhere. An app that is there again
# with its card is not new; one that is installed again is.
#
# The stand-ins answer from the case's folder as Android does: apps (one line
# "<package> <installer> <inside|card|system> <app id>") and card (there while the
# card is in). Each installation gets the next app id, an app keeps its own. An app on a card that is away: pm list packages names it only with -u,
# without a source folder, dumpsys package shows it with pkg=null, sm and
# /proc/mounts do not list the volume and /mnt/expand has no folder for it.
# ---------------------------------------------------------------------------

SD=$WORK/adopted-card
SD_UUID=5f3b1c9e-6a0d-4c57-9e0b-2d8f4a71c603
mkdir -p "$SD/bin"
# PD_TEST_PM_ONCE: this file is made at the first call, and a call that finds it
# fails; PD_TEST_PM_CUT: only the first line, then an error. The ids that -U adds
# (AOSP, PackageManagerShellCommand.java) are those of the main user; PD_TEST_PM_UID:
# users = of two users with a comma between them (Android 15), turned = the same, the
# other user first, other = of the other user only, none = pm says no id.
# PD_TEST_PM_TURNED: the lines in another order (Android 15 keeps none)
# (PD_TEST_PATH: the folders of the commands the stand-ins themselves use)
cat >"$SD/bin/pm" <<'EOF'
#!/bin/sh
PATH=${PD_TEST_PATH:-$PATH}
echo "pm $*" >>"$PD_TEST_PHONE/calls"
gone() { echo "cmd: Can't find service: package" >&2; exit 20; }
[ -z "$PD_TEST_PM_DOWN" ] || gone
if [ -n "$PD_TEST_PM_ONCE" ]; then
    [ ! -e "$PD_TEST_PM_ONCE" ] || gone
    : >"$PD_TEST_PM_ONCE"
fi
in=
[ ! -e "$PD_TEST_PHONE/card" ] || in=1
case "$1 $2" in
    "list packages") shift 2 ;;
    "path "?*)
        awk -v p="$2" -v in_="$in" -v u="$PD_TEST_UUID" '$1 == p && ($3 != "card" || in_ != "") {
            print "package:" ($3 == "card" ? "/mnt/expand/" u "/app/" : "/data/app/") p "-1/base.apk"; f = 1 } END { exit !f }' "$PD_TEST_PHONE/apps"
        exit ;;
    "dump "?*) exec dumpsys package "$2" ;;
    *) echo "Unknown command: $1" >&2; exit 255 ;;
esac
third= sys= inst= known= src= uid= code= filter=
while [ $# -gt 0 ]; do
    case "$1" in
        -3) third=1 ;;
        -s) sys=1 ;;
        -i) inst=1 ;;
        -u) known=1 ;;
        -f) src=1 ;;
        -U) uid=1 ;;
        -a | -e | -l) ;;
        --show-versioncode) code=1 ;;
        --user) shift ;;
        -*) echo "Error: Unknown option: $1"; exit 255 ;;
        *) filter=$1 ;;
    esac
    shift
done
awk -v third="$third" -v sys="$sys" -v inst="$inst" -v known="$known" -v src="$src" -v uid="$uid" -v code="$code" \
    -v filter="$filter" -v in_="$in" -v u="$PD_TEST_UUID" -v how="$PD_TEST_PM_UID" '
    NF < 3 || (filter != "" && !index($1, filter)) { next }
    { away = ($3 == "card" && in_ == "") }
    (away && known == "") || (third != "" && $3 == "system") || (sys != "" && $3 != "system") { next }
    {
        l = "package:"
        if (src != "") l = l (away ? "null" : ($3 == "card" ? "/mnt/expand/" u "/app/" : "/data/app/") $1 "-1/base.apk") "="
        l = l $1
        if (code != "") l = l " versionCode:1"
        if (inst != "") l = l "  installer=" $2
        if (uid != "" && how != "none")
            l = l " uid:" (how == "users" ? $4 ",10" $4 : how == "turned" ? "10" $4 "," $4 : how == "other" ? "10" $4 : $4)
        print l
    }' "$PD_TEST_PHONE/apps" | if [ -n "$PD_TEST_PM_CUT" ]; then sed -n 1p; elif [ -n "$PD_TEST_PM_TURNED" ]; then sort -r; else cat; fi
[ -z "$PD_TEST_PM_CUT" ] || exit 1
EOF
cat >"$SD/bin/cmd" <<EOF
#!/bin/sh
[ "\$1" != package ] || { shift; exec pm "\$@"; }
exec "$STUBS/cmd" "\$@"
EOF
# PD_TEST_PM_DUMP: empty = the dump of the packages says nothing, cut = it ends in
# the middle, as dumpsys ends one that takes too long
cat >"$SD/bin/dumpsys" <<'EOF'
#!/bin/sh
PATH=${PD_TEST_PATH:-$PATH}
echo "dumpsys $*" >>"$PD_TEST_PHONE/calls"
case "$PD_TEST_PM_DUMP $*" in
    "empty package packages") exit 0 ;;
    "cut package packages") printf "Packages:\n  Package [android] (7b5c2e1):\n    appId=1000\n\n*** SERVICE 'package' DUMP TIMEOUT (10000ms) EXPIRED ***\n\n"; exit 0 ;;
esac
in=
[ ! -e "$PD_TEST_PHONE/card" ] || in=1
case "$1" in
    package) ;;
    mount)
        echo "Volumes:"
        [ -z "$in" ] || printf '  VolumeInfo{private:179,3}:\n    type=PRIVATE diskId=disk:179,0 state=MOUNTED \n    fsType=ext4 fsUuid=%s fsLabel= \n    path=/mnt/expand/%s internalPath=null \n' "$PD_TEST_UUID" "$PD_TEST_UUID"
        exit 0 ;;
    *) echo "Can't find service: $1" >&2; exit 0 ;;
esac
awk -v p="$2" -v in_="$in" -v u="$PD_TEST_UUID" '
    BEGIN { if (p == "packages") p = ""; print "Packages:" }
    NF < 3 || (p != "" && $1 != p) { next }
    {
        away = ($3 == "card" && in_ == ""); f = 1
        print "  Package [" $1 "] (7b5c2e1):"
        print "    appId=" $4
        print "    pkg=" (away ? "null" : "Package{1a2b3c4 " $1 "}")
        print "    codePath=" ($3 == "card" ? "/mnt/expand/" u "/app/" : "/data/app/") $1 "-1"
        print "    versionCode=1" (away ? "" : " minSdk=29") " targetSdk=35"
        if (!away) print "    versionName=1.0"
        print "    installerPackageName=" $2
        if ($3 == "card") print "    volumeUuid=" u
        print "    User 0: ceDataInode=0 installed=true hidden=false suspended=false stopped=false"
    }
    END { if (p != "" && !f) print "Unable to find package: " p }' "$PD_TEST_PHONE/apps"
EOF
cat >"$SD/bin/sm" <<'EOF'
#!/bin/sh
echo "sm $*" >>"$PD_TEST_PHONE/calls"
[ "$1" = list-volumes ] || exit 0
case "$2" in emulated | private | public | stub) ;; *) set -- "$1" all ;; esac
case "$2" in private | all)
    echo "private mounted null"
    [ ! -e "$PD_TEST_PHONE/card" ] || echo "private:179,3 mounted $PD_TEST_UUID" ;;
esac
case "$2" in emulated | all) echo "emulated;0 mounted null" ;; esac
EOF
"$REAL_CHMOD" 755 "$SD/bin"/*

SD_FILE=com.google.android.packageinstaller
sd_pd() {
    PATH="$SD/bin:$STUBS:$PATH" PD_BB=1 PD_DATA_DIR=$D/data PD_STORAGE=$D/storage PD_FS_ROOT=$D/root PD_PROC=$D/proc \
        PD_TEST_PHONE=$D PD_TEST_UUID=$SD_UUID "$SH" "$ROOT/module/play-detach" "$@" >"$D/out" 2>"$D/err"
}
# the card with the folders of its apps
sd_in() {
    : >"$D/card"
    mkdir -p "$D/root/mnt/expand/$SD_UUID/app"
    sed -n 's/^\([^ ]*\) .* card [0-9]*$/\1/p' "$D/apps" | while read -r a; do
        mkdir -p "$D/root/mnt/expand/$SD_UUID/app/$a-1" && : >"$D/root/mnt/expand/$SD_UUID/app/$a-1/base.apk"
    done
    echo "/dev/block/dm-9 /mnt/expand/$SD_UUID ext4 rw 0 0" >"$D/proc/mounts"
}
sd_out() {
    "$REAL_RM" -rf "$D/card" "${D:?}/root/mnt/expand/$SD_UUID"
    : >"$D/proc/mounts"
}
sd_install() { # sd_install <inside|card> <name...> [from <installer>]
    where=$1 from=$SD_FILE
    shift
    case " $* " in *" from "*) for from; do :; done ;; esac
    for a; do
        [ "$a" != from ] || break
        sd_id=$((sd_id + 1))
        echo "com.example.$a $from $where $sd_id" >>"$D/apps"
    done
    [ ! -e "$D/card" ] || sd_in
}
sd_remove() {
    for a; do
        awk -v p="com.example.$a" '$1 != p' "$D/apps" >"$D/apps.new"
        "$REAL_MV" "$D/apps.new" "$D/apps"
        "$REAL_RM" -rf "$D/root/mnt/expand/$SD_UUID/app/com.example.$a-1"
    done
}
# sd_phone <case>: two apps inside, two on the card, all from files and
# installed before automatic detach was turned on
sd_phone() {
    D=$SD/$1
    mkdir -p "$D/data" "$D/storage/Download" "$D/storage/Play-Detach" "$D/root/mnt/expand" "$D/proc"
    printf '%s\n' "android com.android.vending system 1000" "com.android.vending com.android.vending system 10100" >"$D/apps"
    sd_id=10100
    : >"$D/card"
    sd_install inside base inside
    sd_install card one two
}
sd_on() { sd_pd autodetach on && sd_scan; }
sd_scan() {
    sd_pd scan || return 1
    cat "$D/out" >>"$D/said"
}
sd_is() { # sd_is <name...>: these apps are on the list, and only they
    for a; do echo "com.example.$a"; done | "$REAL_SORT" >"$D/want"
    [ "$(cat "$D/data/detach.list" 2>/dev/null)" = "$(cat "$D/want")" ]
}
# nothing was detached at any time
sd_none() { sd_is && [ ! -s "$D/data/auto.log" ] && ! grep -q '^Detached auto' "$D/said"; }
sd_clean() { [ -z "$(ls -A "$D/data" | grep -e lock -e '\.tmp\.')" ]; }
# the seen apps: a line with the name alone for each. A second line of an app can
# have its app id, and "away" while its card is not there
sd_names() { grep -v ' ' "$D/data/seen.list"; }
sd_time() { stat -c %Y "$D/data/seen.list"; }
# case_right <pid>:<case> <folder>: that case ended with 0. wait can have lost the
# status of a child that ended long ago (127, ash of busybox 1.37), so each case
# leaves it in a file too
case_right() {
    wait "${1%%:*}"
    r=$?
    [ "$r" != 127 ] || read -r r 2>/dev/null <"$2/ended-${1#*:}"
    [ "$r" = 0 ]
}
# sd_case <case> <name of the row>: runs sd_do_<case>, all cases at once
sd_case() {
    (
        sd_phone "$1"
        "sd_do_$1"
        r=$?
        echo "$r" >"$SD/ended-$1"
        exit "$r"
    ) </dev/null >/dev/null 2>&1 &
    echo "$!:$1 $2" >>"$SD/cases"
}

sd_do_once() { sd_on && sd_out && sd_scan && sd_in && sd_scan && sd_scan && sd_none; }
sd_case once "an app on an SD card that was away during a scan: not detached when it is there again"
sd_do_long() {
    sd_on && sd_out && sd_scan && sd_scan && sd_install inside shop from com.android.vending && sd_scan &&
        sd_remove shop && sd_scan && sd_in && sd_scan && sd_none
}
sd_case long "apps on an SD card that was away while other apps came and went: not detached when they are there again"
sd_do_twice() { sd_on && sd_out && sd_scan && sd_in && sd_scan && sd_out && sd_scan && sd_in && sd_scan && sd_none; }
sd_case twice "apps on an SD card that was away two times: not detached"
sd_do_backnew() { sd_on && sd_out && sd_scan && sd_in && sd_install inside new && sd_scan && sd_is new; }
sd_case backnew "a new app in the moment the SD card is there again: only the new app is detached"
sd_do_five() { sd_on && sd_out && sd_scan && sd_in && sd_install inside a b c d e && sd_scan && sd_is a b c d e; }
sd_case five "five new apps in the moment the SD card is there again: the five are detached, the apps on the card do not count"
sd_do_oldseen() {
    : >"$D/data/auto-detach"
    printf 'com.example.%s\n' base inside one two >"$D/data/seen.list"
    sd_out && sd_scan && sd_in && sd_scan && sd_none
}
sd_case oldseen "the seen apps saved by an older version, the SD card away at the first scan: its apps are not detached later"
sd_do_turnon() { sd_scan && sd_out && sd_scan && sd_pd autodetach on && sd_scan && sd_in && sd_scan && sd_none; }
sd_case turnon "automatic detach turned on while the SD card is away: its apps, seen before, are not detached later"
sd_do_pmonce() {
    sd_on && sd_out || return 1
    PD_TEST_PM_ONCE=$D/once
    export PD_TEST_PM_ONCE
    sd_pd scan
    unset PD_TEST_PM_ONCE
    sd_in && sd_scan && sd_none
}
sd_case pmonce "pm answers once and then fails while the SD card is away: the apps on it are not detached later"
sd_do_mixed() { sd_on && sd_out && sd_remove inside && sd_scan && sd_in && sd_install inside inside && sd_scan && sd_is inside; }
sd_case mixed "an app removed in the moment the SD card goes away and installed again: detached, the apps on the card are not"

sd_do_newcard() { sd_on && sd_install card new && sd_scan && sd_is new; }
sd_case newcard "a new app on an SD card: detached"
sd_do_store() { sd_on && sd_install card shop from com.android.vending && sd_install card saved from com.miui.backup && sd_scan && sd_none; }
sd_case store "new apps on an SD card from the Play Store and from a backup app: not detached"
sd_do_again() { sd_on && sd_remove one && sd_scan && sd_is && sd_install card one && sd_scan && sd_is one; }
sd_case again "an app removed from an SD card and installed again from a file: detached"
sd_do_awayagain() { sd_on && sd_out && sd_remove inside && sd_scan && sd_install inside inside && sd_scan && sd_is inside; }
sd_case awayagain "an app removed and installed again from a file while the SD card is away: detached"
sd_do_awaygone() {
    sd_on && sd_out && sd_scan && sd_remove one && sd_scan && sd_install inside one && sd_scan && sd_is one
}
sd_case awaygone "an app on an SD card removed while the card is away and installed again from a file: detached"
sd_do_awaynew() { sd_on && sd_out && sd_scan && sd_install inside new && sd_scan && sd_is new; }
sd_case awaynew "a new app while the SD card is away: detached"
sd_do_nocard() {
    sd_remove one two && sd_out && sd_on && sd_remove inside && sd_install inside other from com.android.vending && sd_scan && sd_is &&
        [ "$(sd_names)" = "com.example.base
com.example.other" ] && sd_install inside inside && sd_scan && sd_is inside &&
        [ "$(sd_names)" = "com.example.base
com.example.inside
com.example.other" ]
}
sd_case nocard "a phone without an SD card: an app installed again is detached, the seen apps are those installed now"
sd_do_quiet() {
    sd_remove one two && sd_out && sd_on && sd_scan && : >"$D/calls" && sd_scan && [ "$(wc -l <"$D/calls")" -le 2 ]
}
sd_case quiet "a scan that finds nothing changed: asks the system no more than before"
sd_do_listed() {
    sd_pd add com.example.one && sd_on && sd_out && sd_scan && sd_is one && sd_in && sd_scan && grep -qx com.example.one "$D/data/detach.list"
}
sd_case listed "a detached app on an SD card stays on the list while the card is away and after"
sd_do_still() {
    sd_pd add com.example.inside && sd_on && sd_remove inside && sd_scan && sd_install inside inside && sd_scan && sd_is inside &&
        grep -qx "Still detached: com.example.inside" "$D/out"
}
sd_case still "a detached app removed and installed again on a phone with an SD card: still detached, and said so"
# sd_failed <VAR=value>: a scan with that ends with its error and changes nothing
sd_failed() {
    before=$(cat "$D/data/seen.list" "$D/data/auto.log" "$D/data/detach.list" 2>/dev/null)
    (
        export "$1"
        sd_pd scan
    )
    [ $? = 1 ] && [ "$(cat "$D/err")" = "Error: the scan could not finish, try again" ] && sd_clean &&
        [ "$(cat "$D/data/seen.list" "$D/data/auto.log" "$D/data/detach.list" 2>/dev/null)" = "$before" ]
}
sd_do_pmdown() {
    sd_on && sd_install inside new && sd_scan && sd_is new && sd_out && sd_failed PD_TEST_PM_DOWN=1 && sd_failed PD_TEST_PM_CUT=1 &&
        sd_in && sd_scan && sd_is new
}
sd_case pmdown "pm fails or its list is cut while the SD card is away: exit 1, nothing changed, the next scan is right"
sd_do_names() {
    sd_on || return 1
    for step in sd_out sd_in; do
        "$step" && sd_scan || return 1
        [ -s "$D/data/seen.list" ] && ! grep -qvE '^[A-Za-z0-9_.]+( ([0-9]{5}|-)( away)?)?$' "$D/data/seen.list" &&
            [ -z "$("$REAL_SORT" "$D/data/seen.list" | uniq -d)" ] && [ "$(stat -c %a "$D/data/seen.list")" = 600 ] || return 1
    done
    [ "$(sd_names)" = "com.example.base
com.example.inside
com.example.one
com.example.two" ]
}
sd_case names "the seen apps with an SD card away and there again: each name alone on a line, once"
# sd_moved <old|new>: the time of the seen apps after a scan
sd_moved() {
    touch -d @1000000000 "$D/data/seen.list"
    sd_scan || return 1
    if [ "$(sd_time)" = 1000000000 ]; then [ "$1" = old ]; else [ "$1" = new ]; fi
}
sd_do_times() {
    sd_on && sd_moved old && sd_install card shop from com.android.vending && sd_moved new && sd_moved old && sd_remove shop && sd_moved new &&
        sd_out && sd_scan && sd_moved old && sd_install inside shop from com.android.vending && sd_moved new && sd_remove shop && sd_moved new
}
sd_case times "the time of the seen apps: new when an app is installed or removed, else kept, also while an SD card is away"
sd_do_log() {
    sd_on && sd_install card new && sd_install inside other && sd_scan && sd_is new other && sd_remove new && sd_scan &&
        [ "$(sed 's/^[0-9]* //' "$D/data/auto.log")" = com.example.other ]
}
sd_case log "an automatically detached app removed from an SD card: it leaves the log, the others stay"
sd_do_logaway() {
    sd_on && sd_install card new && sd_install inside other && sd_scan && sd_is new other && cp "$D/data/auto.log" "$D/log" &&
        sd_out && sd_scan && cmp -s "$D/data/auto.log" "$D/log" && sd_in && sd_scan && cmp -s "$D/data/auto.log" "$D/log" &&
        sd_out && sd_remove new && sd_scan && [ "$(sed 's/^[0-9]* //' "$D/data/auto.log")" = com.example.other ]
}
sd_case logaway "an automatically detached app on an SD card that is away: it stays in the log, and leaves it when it is removed"
sd_do_ended() {
    sd_on && sd_out && : >"$D/hold.wait" || return 1
    (
        PD_TEST_SORT_FLAG=$D/hold
        export PD_TEST_SORT_FLAG
        exec env PATH="$SD/bin:$STUBS:$PATH" PD_BB=1 PD_DATA_DIR="$D/data" PD_STORAGE="$D/storage" PD_FS_ROOT="$D/root" PD_PROC="$D/proc" \
            PD_TEST_PHONE="$D" PD_TEST_UUID="$SD_UUID" "$SH" "$ROOT/module/play-detach" scan >"$D/out" 2>"$D/err"
    ) &
    p=$!
    fo_until [ -e "$D/hold.reached" ] || return 1
    kill -TERM "$p"
    "$REAL_RM" -f "$D/hold.wait"
    wait "$p"
    [ $? = 1 ] && sd_clean && sd_in && sd_scan && sd_none
}
sd_case ended "a scan ended by a signal while the SD card is away: no lock or temporary file left, the next scan detaches nothing"

while read -r p n; do
    check "$n" case_right "$p" "$SD"
done <"$SD/cases"
# (its stand-ins are used again at the end of this file)
for f in "$SD"/*; do [ "$f" = "$SD/bin" ] || "$REAL_RM" -rf "$f"; done

# ---------------------------------------------------------------------------
# Three things a file or a name can bring along:
#   - a backup that was saved while the folder Play-Detach was missing lies in
#     Download; restore without a file names it once the folder is there again
#   - a file saved on a PC can start with the UTF-8 byte order mark (the bytes
#     EF BB BF); it is read as if the mark was not there
#   - a name with a dot at its end is no package name; one that is on the list
#     or in a backup already (earlier versions took it) stays manageable
# ---------------------------------------------------------------------------

mark_=$(printf '\357\273\277')
# the output of play-detach list, to the byte
now_listed() { [ "$(PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" list 2>&1)" = "$1" ]; }
# exit 1, an error on stderr, nothing on stdout, the list as it was
refused_kept() { rc_is 1 && err_has "Error: " && [ ! -s "$C/out" ] && as_edited; }
AB2="com.example.a
com.example.b"

# --- a backup in Download ---

# dl_phone: a phone whose list has one app, with no backup anywhere
dl_phone() {
    fresh
    hand_list 'com.example.own\n'
    PDF=$PD_STORAGE/Play-Detach/play-detach-backup.txt
    PDA=$PD_STORAGE/Play-Detach/play-detach-auto.txt
    DLF=$PD_STORAGE/Download/play-detach-backup.txt
    DLA=$PD_STORAGE/Download/play-detach-auto.txt
}
dl_save() { # dl_save <file> <name>...
    dl_f=$1
    shift
    { bk_line $# && echo && printf '%s\n' "$@"; } >"$dl_f"
}
# the error names this file and the command that restores it
dl_named() { err_has "$1" && err_has "play-detach restore $1"; }
dl_plain() { [ "$(cat "$C/err")" = "Error: backup not found: $1" ]; }

dl_phone
rmdir "$PD_STORAGE/Play-Detach"
pd add com.example.a
pd backup
pd clear
"$REAL_RM" -f "$DLA"
install_module
cp "$PD_DATA_DIR/detach.list" "$C/as-edited"
pd restore
rc=$?
check "restore without a file, the backup was saved while Play-Detach was missing and an update made the folder again: the error names it and how to restore it" \
    all '[ -d "$PD_STORAGE/Play-Detach" ]' refused_kept 'dl_named "$DLF"'
dl_phone
dl_save "$DLF" com.example.a com.example.b
pd restore
rc=$?
check "restore without a file, the only backup lies in Download: the error names it and how to restore it" all 'rc_is 1' 'dl_named "$DLF"'
check "restore without a file, the only backup lies in Download: it is not restored on its own" refused_kept
pd restore "$DLF"
rc=$?
check "restore of the backup in Download by its name: restored" all 'rc_is 0' 'now_listed "$AB2"'
dl_phone
dl_save "$DLA" com.example.a
pd restore
rc=$?
check "restore without a file, only an automatic backup in Download: the error names it and how to restore it" \
    all refused_kept 'dl_named "$DLA"'
dl_phone
dl_save "$DLF" com.example.a
dl_save "$DLA" com.example.b
pd restore
rc=$?
check "restore without a file, both backups in Download: the error names one of them and how to restore it" \
    all refused_kept 'dl_named "$DLF" || dl_named "$DLA"'

dl_phone
dl_save "$DLF" com.example.a
dl_save "$PDA" com.example.b
pd restore
rc=$?
check "restore without a file, a backup in Download and the automatic one in Play-Detach: the error names one of them and how to restore it" \
    all refused_kept 'dl_named "$DLF" || dl_named "$PDA"'
dl_phone
dl_save "$PDA" com.example.a
dl_save "$DLA" com.example.b
pd restore
rc=$?
check "restore without a file, an automatic backup in both folders: the one in Play-Detach is named" all refused_kept 'dl_named "$PDA"'
dl_phone
dl_save "$PDF" com.example.a com.example.b
dl_save "$DLF" com.example.x
dl_save "$DLA" com.example.y
pd restore
rc=$?
check "restore without a file, a backup in Play-Detach and others in Download: the first one is restored without a word about the others" \
    all 'rc_is 0' 'now_listed "$AB2"' 'out_is "Restored 2 package(s) from $PDF"' '[ ! -s "$C/err" ]'
for e in "empty=" "cut off=# Play Detach backup, 2001"; do
    dl_phone
    printf '%s' "${e#*=}" >"$PDF"
    dl_save "$DLF" com.example.x
    pd restore
    rc=$?
    check "restore without a file, the backup in Play-Detach is ${e%%=*}, one is in Download: refused, nothing restored" refused_kept
done
dl_phone
dl_save "$DLF" com.example.x
for f in "$PDF" "$C/missing.txt"; do
    pd restore "$f"
    rc=$?
    check "restore of a missing file by its name (${f##*/}), a backup is in Download: only the file asked for is named" \
        all refused_kept 'dl_plain "$f"'
done
dl_phone
mkdir "$DLF" "$DLA"
pd restore
rc=$?
check "restore without a file, folders with the names of the backups in Download: the plain error" all refused_kept 'dl_plain "$PDF"'
# without a usable Play-Detach, Download is the folder of the backups
for e in missing "a link"; do
    dl_phone
    rmdir "$PD_STORAGE/Play-Detach"
    if [ "$e" = "a link" ]; then
        mkdir "$C/elsewhere"
        dl_save "$C/elsewhere/play-detach-backup.txt" com.example.x
        ln -s "$C/elsewhere" "$PD_STORAGE/Play-Detach"
    fi
    pd restore
    rc=$?
    check "restore without a file, Play-Detach is $e, no backup in Download: the plain error" all refused_kept 'dl_plain "$DLF"'
    dl_save "$DLA" com.example.b
    pd restore
    rc=$?
    check "restore without a file, Play-Detach is $e, the automatic backup is in Download: it is named" all refused_kept 'dl_named "$DLA"'
    dl_save "$DLF" com.example.a com.example.b
    pd restore
    rc=$?
    check "restore without a file, Play-Detach is $e, a backup is in Download: restored" \
        all 'rc_is 0' 'now_listed "$AB2"' 'out_is "Restored 2 package(s) from $DLF"' '[ ! -s "$C/err" ]'
done

# --- a byte order mark at the start of a file ---

fresh
hand_list 'com.example.own\n'
F=$PD_STORAGE/Download/pc.txt
# marked <text>: $F with the mark in front of the text (printf %b)
marked() { printf '%s%b' "$mark_" "$1" >"$F"; }
# mark_restored <what> <list wanted> [warned]: as bk_restored, quiet
mark_restored() {
    bk_restored "a file with a byte order mark, $1" "$F" "$2" "${3-quiet}"
}
{ printf '%s' "$mark_" && bk_line 2 && printf '\r\ncom.example.a\r\ncom.example.b\r\n'; } >"$F"
mark_restored "a backup saved on a PC with CR line ends" "$AB2"
hand_list 'com.example.own\n'
{ printf '%s' "$mark_" && bk_line 2 && printf '\n%s\n' "$AB2"; } >"$F"
(
    LC_ALL=C.UTF-8
    export LC_ALL
    pd restore "$F"
)
check "restore of a file with a byte order mark, in a UTF-8 locale" now_listed "$AB2"
hand_list 'com.example.own\n'
marked 'com.example.a\ncom.example.b\n'
mark_restored "a name on its first line" "$AB2"
hand_list 'com.example.own\n'
marked '\r\ncom.example.a\r\ncom.example.b'
mark_restored "its first line empty" "$AB2"
marked com.example.a
mark_restored "a single name without a line end" com.example.a
{ printf '%s' "$mark_" && bk_line 2048 && echo && bk_names 2048; } >"$F"
mark_restored "as many apps as the list can hold" "$(bk_names 2048)"
{ printf '%s' "$mark_" && many_bytes && printf 'com.example.z%050d\n' 0; } >"$F"
mark_restored "names of 65536 bytes" "$(many_bytes && printf 'com.example.z%050d' 0)"
hand_list 'com.example.own\n'
NAME255=com.example.$(printf '%0243d' 0)
marked "$NAME255\\n"
mark_restored "a name of 255 characters on its first line" "$NAME255"
{ printf '%s' "$mark_" && bk_line 12 && echo && bk_names 11; } >"$F"
mark_restored "a backup with one line taken out" "$(bk_names 11)" warned
check "restore of a file with a byte order mark, a backup with one line taken out: a warning names both numbers" bk_warned 12 11

for e in "a comment=# my apps\\n" "a name=" "an empty line=\\r\\n"; do
    fresh
    F=$PD_STORAGE/Download/pc.txt
    hand_list 'com.example.own\n'
    marked "${e#*=}com.example.a\\ncom.example.b\\n"
    pd import "$F"
    rc=$?
    check "import of a file with a byte order mark before ${e%%=*}: every name on the list" \
        all 'rc_is 0' 'out_is "Imported 2 package(s)"' '[ ! -s "$C/err" ]' 'now_listed "$AB2
com.example.own"'
done
fresh
printf '%scom.example.a\r\ncom.example.b\r\n' "$mark_" >"$C/detach.txt"
install_module
check "install with a detach.txt that starts with a byte order mark: its apps are detached" now_listed "$AB2"

# Still refused, and nothing changes
fresh
F=$PD_STORAGE/Download/pc.txt
hand_list 'com.example.own\n'
mark_refused() { # mark_refused <what>: $F, by restore and by import
    for mark_c in restore import; do
        hand_list 'com.example.own\n'
        pd "$mark_c" "$F"
        rc=$?
        check "$mark_c of $1: exit 1 with an error, nothing changed" refused_kept
    done
}
marked ''
mark_refused "a file with only a byte order mark"
marked 'com.example.a\ncom example.b\n'
mark_refused "a file with a byte order mark and an invalid name"
marked "${NAME255}0\\n"
mark_refused "a file with a byte order mark before a name of 256 characters"
printf 'com.example.a\n%scom.example.b\n' "$mark_" >"$F"
mark_refused "a file with the three bytes at the start of its second line"
printf 'com.example.%sa\n' "$mark_" >"$F"
mark_refused "a file with the three bytes inside a name"
printf 'com.example.a%s\n' "$mark_" >"$F"
mark_refused "a file with the three bytes after a name"
printf '\357\273com.example.a\n' >"$F"
mark_refused "a file with only the first two of the three bytes"
printf '\377\376c\000o\000m\000.\000a\000\r\000\n\000' >"$F"
mark_refused "a UTF-16 file (little endian)"
printf '\376\377\000c\000o\000m\000.\000a\000\r\000\n' >"$F"
mark_refused "a UTF-16 file (big endian)"
# (import takes the names a cut off file holds, restore does not)
for e in "inside a name=, 4 package(s)\\ncom.example.a\\ncom.exa" "inside its first line=, 4 pack" "inside the date="; do
    hand_list 'com.example.own\n'
    marked "# Play Detach backup, 2001-02-03 04:05${e#*=}"
    pd restore "$F"
    rc=$?
    check "restore of a backup with a byte order mark, cut off ${e%%=*}: exit 1 with an error, nothing changed" refused_kept
done
{ printf '%s' "$mark_" && bk_names 2049; } >"$F"
mark_refused "a file with a byte order mark and one app too many"
# A helper that fails must not lose names or let half a file in
{ printf '%s' "$mark_" && bk_line 2 && printf '\n%s\n' "$AB2"; } >"$F"
mark_whole() {
    for h in tr sed cat head tail cut dd od awk; do
        failing "mark-$h" "$h"
        hand_list 'com.example.own\n'
        PATH="$STUBS/mark-$h:$PATH" pd restore "$F"
        rc=$?
        if rc_is 0; then now_listed "$AB2"; else as_edited; fi || { echo "     $h fails: exit $rc"; return 1; }
    done
}
check "restore of a file with a byte order mark while a helper command fails: all of it or nothing" mark_whole
# Ended while it holds the list (the new one can be written already)
hand_list 'com.example.own\n'
pd_held "$C/h" restore "$F"
{
    kill -TERM "$held"
    "$REAL_RM" -f "$C/h.wait"
    wait "$held"
} 2>/dev/null
rc=$?
check "restore of a file with a byte order mark, ended by a signal: the old or the new list, no lock or temporary file left" \
    all 'not rc_is 0' 'as_edited || now_listed "$AB2"' no_leftovers
pd restore "$F"
rc=$?
check "restore of a file with a byte order mark after one that was ended: restored" all 'rc_is 0' 'now_listed "$AB2"'

# detach.list edited on a PC
mark_list() {
    fresh
    printf '%s%b' "$mark_" "$1" >"$PD_DATA_DIR/detach.list"
}
mark_list '# my apps\r\ncom.example.a\r\ncom.example.b\r\n'
pd list
rc=$?
check "list, a detach.list with a byte order mark before a comment: the names only" all 'rc_is 0' 'out_is "$AB2"'
PD_PROC=$C/noproc pd status
check "status, a detach.list with a byte order mark before a comment: the names are counted" grep -qx detached=2 "$C/out"
mark_list ''
pd list
rc=$?
check "list, a detach.list with only a byte order mark: nothing" all 'rc_is 0' '[ ! -s "$C/out" ]'
mark_list 'com.example.a\ncom.example.b\n'
pd list
rc=$?
check "list, a detach.list with a byte order mark before a name: the names only" all 'rc_is 0' 'out_is "$AB2"'
pd backup "$C/saved.txt"
check "backup of a detach.list with a byte order mark: the names only" \
    sh -c '[ "$(grep -v "^#" "$1")" = "$2" ]' sh "$C/saved.txt" "$AB2"
pd add com.example.a com.example.c
rc=$?
check "add to a detach.list with a byte order mark: the first name is already detached, the new one is added" \
    all 'rc_is 0' 'out_is "Already detached: com.example.a
Detached: com.example.c"' 'now_listed "$AB2
com.example.c"'
check "add to a detach.list with a byte order mark: the history names the new app only" history_is "detach user com.example.c"
mark_list 'com.example.a\ncom.example.b\n'
pd remove com.example.a
rc=$?
check "remove of the first name of a detach.list with a byte order mark: taken off, in the history" \
    all 'rc_is 0' 'out_is "Re-attached: com.example.a"' 'now_listed com.example.b' 'history_is "reattach user com.example.a"'
mark_list 'com.example.a\ncom.example.b\n'
pd clear
check "clear of a detach.list with a byte order mark: the history has the names" history_is "reattach user com.example.a
reattach user com.example.b"
mark_list 'com.example.a\n'
pd_held "$C/h" add com.example.b
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.c >/dev/null 2>&1 &
second=$!
"$REAL_RM" -f "$C/h.wait"
wait "$held"
wait "$second"
check "two adds in the same moment to a detach.list with a byte order mark: every name on it" now_listed "$AB2
com.example.c"
fresh
ad_apps com.example.a
pd autodetach on
ad_apps com.example.b
pd scan
printf '%scom.example.a\n' "$mark_" >"$PD_DATA_DIR/detach.list"
ad_apps com.example.a com.example.b
pd scan
rc=$?
check "scan, the first app of a detach.list with a byte order mark installed again: still detached" \
    all 'rc_is 0' 'out_has "Still detached: com.example.a"' 'now_listed com.example.a'

# The skip file edited on a PC
mark_skip() {
    fresh
    printf '%scom.example.shop\ncom.example.tool\n' "$mark_" >"$PD_DATA_DIR/auto-skip"
}
SHOPS="com.example.shop
com.example.tool"
mark_skip
pd autoskip list
rc=$?
check "autoskip list, a file with a byte order mark: the installers only" all 'rc_is 0' 'out_is "$SHOPS"'
pd autoskip add com.example.last
rc=$?
check "autoskip add to a file with a byte order mark: every installer once" all 'rc_is 0' 'out_is "com.example.last
$SHOPS"'
mark_skip
pd autoskip remove com.example.shop
rc=$?
check "autoskip remove of the first installer of a file with a byte order mark: taken off" all 'rc_is 0' 'out_is com.example.tool'
mark_skip
ad_apps com.example.a
pd autodetach on
printf 'package:%s  installer=%s\n' com.example.a com.google.android.packageinstaller com.example.b com.example.shop \
    com.example.c com.google.android.packageinstaller >"$PD_TEST_PM"
pd scan
rc=$?
check "scan, a skip file with a byte order mark: an app of its first installer is not detached, another new one is" \
    all 'rc_is 0' 'now_listed com.example.c'

# The same file saved on Windows: CR line ends too
win_skip() {
    fresh
    printf '%scom.example.shop\r\ncom.example.tool\r\n' "$mark_" >"$PD_DATA_DIR/auto-skip"
}
win_skip
pd autoskip list
rc=$?
check "autoskip list, a file with CR line ends: the installers only" all 'rc_is 0' 'out_is "$SHOPS"'
pd autoskip add com.example.tool
rc=$?
check "autoskip add of an installer that is in a file with CR line ends: every installer once" all 'rc_is 0' 'out_is "$SHOPS"'
win_skip
pd autoskip remove com.example.tool
rc=$?
check "autoskip remove from a file with CR line ends: taken off" all 'rc_is 0' 'out_is com.example.shop'
for x in com.example.shop com.example.tool; do
    win_skip
    ad_apps com.example.a
    pd autodetach on
    printf 'package:%s  installer=%s\n' com.example.a com.google.android.packageinstaller com.example.b "$x" \
        com.example.c com.google.android.packageinstaller >"$PD_TEST_PM"
    pd scan
    rc=$?
    check "scan, a skip file with CR line ends: an app of $x is not detached, another new one is" all 'rc_is 0' 'now_listed com.example.c'
done

# --- a name with a dot at its end ---

fresh
hand_list 'com.example.own\n'
printf 'com.example.a\ncom.example.b.\n' >"$C/in.txt"
# dot_refused <command and arguments>: the error names the name, nothing changes
dot_refused() {
    pd "$@"
    rc=$?
    refused_kept && err_has "invalid" && err_has "'com.example.b.'" && [ ! -e "$PD_DATA_DIR/auto-skip" ]
}
check "add of a name with a dot at its end: refused, nothing changed" dot_refused add com.example.b.
hand_list 'com.example.own\n'
check "add of a good name and one with a dot at its end: refused, nothing changed" dot_refused add com.example.a com.example.b.
hand_list 'com.example.own\n'
check "set to a name with a dot at its end: refused, nothing changed" dot_refused set com.example.a com.example.b.
hand_list 'com.example.own\n'
check "import of a file with such a name: refused, nothing changed" dot_refused import "$C/in.txt"
check "autoskip add of a name with a dot at its end: refused, nothing changed" dot_refused autoskip add com.example.b.
fresh
hand_list ''
for n in a. "${NAME255%?}."; do
    pd add "$n"
    rc=$?
    check "add of a name of ${#n} characters with a dot at its end: refused" refused_kept
    hand_list ''
done

# The move from zygisk-detach, whose list can hold such a name: the installer
# copy of the move rows above, made again
mkdir -p "$MV_ROOT"
cp -R "$ROOT/module" "$MV_ROOT/module"
for f in customize.sh play-detach; do
    sed -e "s|/data/adb|$WORK/case/adb|g" -e "s|/data/data|$WORK/case/dd|g" "$ROOT/module/$f" >"$MV_ROOT/module/$f"
done
echo 'ui_print "the installer goes on"' >>"$MV_ROOT/module/customize.sh"
printf '%s\n' com.example.keep com.example.dot. com.example.more | move_phone
move_install
"$REAL_RM" -rf "$MV_ROOT"
check "move, a name with a dot at its end: the others come over" all move_ended 'move_has com.example.keep' 'move_has com.example.more'
check "move, a name with a dot at its end: it is left out and named" all 'not move_has com.example.dot.' 'move_names com.example.dot.'

# Names that are taken
for n in android a A 1 _ com.Example_1.App2 com.example.1 "$NAME255"; do
    fresh
    hand_list ''
    pd add "$n"
    rc=$?
    check "add of the name $(printf %.30s "$n") (${#n} characters): on the list" all 'rc_is 0' 'now_listed "$n"'
done
hand_list 'com.example.own\n'
for n in "${NAME255}0" . com.example.. ; do
    pd add "$n"
    rc=$?
    check "add of the name $(printf %.30s "$n") (${#n} characters): refused" refused_kept
done
pd remove "com example"
rc=$?
check "remove of a name with a space: refused" refused_kept

# Such a name is on the list already
DOT=com.example.dot.
dot_list() {
    fresh
    hand_list 'com.example.dot\ncom.example.dot.\ncom.example.own\n'
}
dot_list
pd list
rc=$?
check "list, a name with a dot at its end on it: shown" all 'rc_is 0' 'grep -qxF "$DOT" "$C/out"' 'grep -qx com.example.own "$C/out"'
pd remove "$DOT"
rc=$?
check "remove of a name with a dot at its end that is on the list: only that one is taken off" \
    all 'rc_is 0' 'out_is "Re-attached: $DOT"' 'now_listed "com.example.dot
com.example.own"'
dot_list
pd remove com.example.dot
rc=$?
check "remove of a name, the same with a dot at its end is on the list too: the name is taken off" \
    all 'rc_is 0' 'not grep -qx com.example.dot "$PD_DATA_DIR/detach.list"' 'grep -qx com.example.own "$PD_DATA_DIR/detach.list"'
dot_list
pd add com.example.new
rc=$?
check "add of another app, a name with a dot at its end on the list: the good names are on it" \
    all 'rc_is 0' '[ "$(grep -vxF "$DOT" "$PD_DATA_DIR/detach.list")" = "com.example.dot
com.example.new
com.example.own" ]'
dot_list
pd set com.example.new
rc=$?
check "set, a name with a dot at its end on the list: replaced" all 'rc_is 0' 'now_listed com.example.new'
dot_list
pd clear
rc=$?
check "clear, a name with a dot at its end on the list: empty" all 'rc_is 0' '[ ! -s "$PD_DATA_DIR/detach.list" ]'
dot_list
ad_apps com.example.own
pd autodetach on
ad_apps com.example.own com.example.new
pd scan
rc=$?
check "scan, a name with a dot at its end on the list: the new app is detached" \
    all 'rc_is 0' 'grep -qx com.example.new "$PD_DATA_DIR/detach.list"' 'grep -qx com.example.own "$PD_DATA_DIR/detach.list"'
fresh
printf 'com.example.dot.\ncom.example.shop\n' >"$PD_DATA_DIR/auto-skip"
pd autoskip remove "$DOT"
rc=$?
check "autoskip remove of a name with a dot at its end that is in the file: taken off" all 'rc_is 0' 'out_is com.example.shop'

# A backup made by an earlier version
F=$C/older.txt
dot_restored() {
    hand_list 'com.example.own\n'
    pd restore "$F"
    rc=$?
    rc_is 0 && [ "$(grep -vxF "$DOT" "$PD_DATA_DIR/detach.list")" = "$AB2" ] &&
        { grep -qxF "$DOT" "$PD_DATA_DIR/detach.list" || err_has "$DOT"; }
}
{ bk_line 3 && printf '\n%s\n' "$AB2" "$DOT"; } >"$F"
check "restore of an older backup with a name with a dot at its end: the others are back, that one too or named in a warning" dot_restored
{ bk_line 3 && printf '\n%s\n' com.example.a "$DOT" && printf com.example.b; } >"$F"
check "restore of such a backup without a line end at its end: the others are back, that one too or named in a warning" dot_restored
{ bk_line 3 && printf '\r\n%s\r\n%s\r\n%s\r\n' com.example.a "$DOT" com.example.b; } >"$F"
check "restore of such a backup with CR line ends: the others are back, that one too or named in a warning" dot_restored

# ---------------------------------------------------------------------------
# The status after an update of the Play Store. The Play Store updates itself
# and can start again before the next scan notices the new version. The report
# of that start is one of the new version, so the status is what it says. A
# report from before the update says nothing about the new version: the status
# is "was updated" until the next start.
# dumpsys package prints the times as "yyyy-MM-dd HH:mm:ss" in the phone's
# time zone: timeStamp (when the files of the package were written, which can
# be long before they are installed), lastUpdateTime (the update itself) and
# firstInstallTime (Android 10 to 12: of the package, later: of each user).
# The version of the system image is printed after it, with its own times.
# ---------------------------------------------------------------------------

# dumpsys package com.android.vending prints $PD_TEST_DUMP; nothing for others.
# PD_TEST_DUMP_FAIL: no package service, as dumpsys says it
stub dumpsys <<'EOF2'
[ -z "$PD_TEST_DUMP_FAIL" ] || { echo "Can't find service: package" >&2; exit "$PD_TEST_DUMP_FAIL"; }
[ "$*" != "package com.android.vending" ] || cat "$PD_TEST_DUMP"
exit 0
EOF2
SU_WAITS="The Play Store was updated, the module is checked when it opens."
SU_CHANGED="The list changed, it applies when the Play Store opens."
# the uid of the Play Store: that of the test, whose processes play the running one
SU_UID=$(sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' /proc/$$/status)
su_time() { date -d "@$1" '+%Y-%m-%d %H:%M:%S'; }
# su_dump <version> <time of the update> [<files written> [<old | new form>]]
su_dump() {
    su_id=appId
    su_first=
    su_user="
      firstInstallTime=2009-01-01 00:00:00"
    if [ "$4" = old ]; then
        su_id=userId
        su_first="
    firstInstallTime=2009-01-01 00:00:00"
        su_user=
    fi
    cat >"$PD_TEST_DUMP" <<EOF2
Packages:
  Package [com.android.vending] (6f1d2ab):
    $su_id=$SU_UID
    pkg=Package{4c1d5e8 com.android.vending}
    codePath=/data/app/~~Zm9vYmFyYmF6cXV4MDAwMA==/com.android.vending-cXV4Zm9vYmFyYmF6MDAwMA==
    versionCode=$1 minSdk=31 targetSdk=35
    versionName=$1.0-21 [0] [PR] 700000000
    flags=[ SYSTEM HAS_CODE ALLOW_CLEAR_USER_DATA UPDATED_SYSTEM_APP ]
    timeStamp=$(su_time "${3:-$2}")$su_first
    lastUpdateTime=$(su_time "$2")
    installerPackageName=com.android.vending
    User 0: ceDataInode=4242 installed=true hidden=false suspended=false stopped=false notLaunched=false enabled=0$su_user

Hidden system packages:
  Package [com.android.vending] (91c3e07):
    $su_id=$SU_UID
    codePath=/product/priv-app/Phonesky
    versionCode=80000000 minSdk=29 targetSdk=33
    versionName=30.0.00-21 [0] [PR] 400000000
    timeStamp=2009-01-01 00:00:00$su_first
    lastUpdateTime=2009-01-01 00:00:00
    User 0: ceDataInode=0 installed=true hidden=false suspended=false stopped=false notLaunched=false enabled=0$su_user
EOF2
}
su_report() { # su_report <time> [<step>]: the module reported from a start then
    echo "loaded=$1 packages=1" >"$PD_DATA_DIR/status"
    echo "hook=${2:-ok} api=36 at=$1" >"$PD_DATA_DIR/hook"
}
# A phone whose scan knows version 1 of the Play Store for two hours; the
# list is three hours old
su_phone() {
    fresh
    mkdir -p "$C/noproc"
    PD_TEST_DUMP=$C/dump
    export PD_TEST_DUMP
    ad_apps com.example.app
    echo com.example.app >"$PD_DATA_DIR/detach.list"
    su_now=$(date +%s)
    touch -d "@$((su_now - 10800))" "$PD_DATA_DIR/detach.list"
    su_report $((su_now - 7000))
    su_dump 84100 $((su_now - 90000))
    pd scan
    touch -d "@$((su_now - 7200))" "$PD_DATA_DIR/store"
}
su_scan() { pd scan && [ ! -s "$C/err" ]; }
su_key() { sed -n "s/^$1=//p" "$C/out"; }
# the time of the update as the status names it: not before $1, not after now
su_named() {
    su_got=$(su_key store_changed)
    case "$su_got" in '' | *[!0-9]*) return 1 ;; esac
    [ "$su_got" -ge "$1" ] && [ "$su_got" -le "$(date +%s)" ]
}

for form in new old; do
    su_phone
    su_dump 84200 $((su_now - 20)) $((su_now - 25)) $form
    su_report $((su_now - 10))
    check "status, the Play Store updated itself and started before the scan ($form form of the dump): active" \
        all su_scan 'bo_says "$BO_ACTIVE"'
    check "status, the Play Store updated itself and started before the scan ($form form of the dump): its version and the time of the update" \
        all '[ "$(su_key store_version)" = 84200.0-21 ]' 'su_named "$((su_now - 20))"'
done
cp "$PD_DATA_DIR/store" "$C/store-before"
check "status, started before the scan, a second scan: still active, nothing is written" \
    all su_scan 'cmp -s "$C/store-before" "$PD_DATA_DIR/store"' 'bo_says "$BO_ACTIVE"'
su_phone
su_dump 84200 $((su_now - 20))
su_report $((su_now - 19))
check "status, the Play Store started a second after its update and before the scan: active" all su_scan 'bo_says "$BO_ACTIVE"'
su_phone
su_dump 84200 $((su_now - 3000))
su_report $((su_now - 2400))
check "status, the Play Store started ten minutes after its update, the scan comes much later: active" all su_scan 'bo_says "$BO_ACTIVE"'
su_phone
su_dump 84200 $((su_now - 3000))
su_report $((su_now - 2400))
touch -d "@$((su_now - 60))" "$PD_DATA_DIR/detach.list"
check "status, the Play Store updated and started before the scan, the list changed since: that is said" all su_scan 'bo_says "$SU_CHANGED"'
for f in "code=84100 name=84100.0-21 changed=0" "code=84100 name=84100.0-21 changed=1700000000 uid=10123"; do
    su_phone
    echo "$f" >"$PD_DATA_DIR/store"
    touch -d "@$((su_now - 7200))" "$PD_DATA_DIR/store"
    su_dump 84200 $((su_now - 20))
    su_report $((su_now - 10))
    check "status, started before the scan, the store file of an older version (${f#*21 }): active" all su_scan 'bo_says "$BO_ACTIVE"'
done
su_phone
bo_boot
touch -d "@$((boot - 7200))" "$PD_DATA_DIR/store" "$PD_DATA_DIR/detach.list"
su_dump 84200 $((boot - 120))
su_report $((boot - 60))
check "status, updated and started before a reboot, the scan comes after it: the list is not in force yet" all su_scan bo_waits

# What stays: an update that no start followed
su_phone
su_dump 84200 $((su_now - 20))
check "status, the Play Store was updated and did not start since: that is said" all su_scan 'bo_says "$SU_WAITS"'
check "status, the Play Store was updated: the time of the update" su_named $((su_now - 20))
cp "$PD_DATA_DIR/store" "$C/store-before"
check "status, updated and not started, a second scan: the same, nothing is written" \
    all su_scan 'cmp -s "$C/store-before" "$PD_DATA_DIR/store"' 'bo_says "$SU_WAITS"'
su_report "$(date +%s)"
check "status, updated, then the Play Store started: active" bo_says "$BO_ACTIVE"
su_phone
su_dump 84200 $((su_now - 20))
su_report $((su_now - 21))
check "status, the last report is a second older than the update: updated" all su_scan 'bo_says "$SU_WAITS"'
su_phone
su_dump 84200 $((su_now - 20)) $((su_now - 600))
su_report $((su_now - 300))
check "status, the last report came between the download of the update and its installation: updated" all su_scan 'bo_says "$SU_WAITS"'
sleep 60 &
su_store=$!
su_running() { PD_TEST_PIDOF=$su_store bo_says "$1"; }
su_phone
su_dump 84200 $((su_now - 1))
su_report $((su_now - 3))
check "status, the old version still runs and reported before the update: updated" all su_scan 'su_running "$SU_WAITS"'
su_phone
su_dump 84200 $((su_now - 20))
check "status, updated and started without the module: not loaded comes first" all su_scan 'su_running "$BO_NOTLOADED"'
kill "$su_store"
wait "$su_store" 2>/dev/null
for step in plt reverted; do
    case "$step" in
        plt) su_problem="Problem: the module could not start in the Play Store (step: plt)." ;;
        *) su_problem="Problem: your Zygisk undid the module's hook in the Play Store. Update ReZygisk or use Zygisk Next." ;;
    esac
    for d in 10 30; do
        su_phone
        su_dump 84200 $((su_now - 20))
        su_report $((su_now - d)) $step
        if [ $d = 10 ]; then n=after; else n=before; fi
        check "status, the last start was $n the update and its step was $step: the problem comes first" all su_scan 'bo_says "$su_problem"'
    done
done

# The first scan, the same version, and what a store file says
su_phone
"$REAL_RM" -f "$PD_DATA_DIR/store"
su_dump 84200 $((su_now - 20))
check "scan, the first one: the version is saved, not an update" \
    all su_scan 'bo_says "$BO_ACTIVE"' '[ "$(su_key store_changed)" = 0 ]' '[ "$(su_key store_version)" = 84200.0-21 ]'
su_phone
echo "code=84100 name=84100.0-21 changed=1700000000" >"$PD_DATA_DIR/store"
check "scan, the same version and a store file of an older version: the time of the update in it stays" \
    all su_scan 'bo_says "$BO_ACTIVE"' '[ "$(su_key store_changed)" = 1700000000 ]' '[ "$(su_key store_uid)" = "$SU_UID" ]'
for d in -1 0 1; do
    for u in "" " uid=10123"; do
        su_phone
        echo "code=84100 name=84100.0-21 changed=$((su_now - 100 + d))$u" >"$PD_DATA_DIR/store"
        su_report $((su_now - 100))
        case "$d" in
            1) n="a second after the last report" w=$SU_WAITS ;;
            0) n="in the second of the last report" w=$BO_ACTIVE ;;
            *) n="a second before the last report" w=$BO_ACTIVE ;;
        esac
        check "status, a store file of an older version${u:+ with a uid}, changed $n: read as before" \
            all 'bo_says "$w"' '[ "$(su_key store_changed)" = "$((su_now - 100 + d))" ]'
    done
done

# A dump that is missing, cut off, or has no time that can be used
su_kept() { cmp -s "$C/store-before" "$PD_DATA_DIR/store" && bo_says "$BO_ACTIVE"; }
for f in "fails=1" "names no service=0"; do
    su_phone
    cp "$PD_DATA_DIR/store" "$C/store-before"
    PD_TEST_DUMP_FAIL=${f#*=} pd scan
    check "scan, dumpsys ${f%=*}: the version and the status stay" su_kept
done
su_phone
cp "$PD_DATA_DIR/store" "$C/store-before"
: >"$PD_TEST_DUMP"
pd scan
check "scan, dumpsys prints nothing: the version and the status stay" su_kept
printf "Packages:\n\n*** SERVICE 'package' DUMP TIMEOUT (10000ms) EXPIRED ***\n\n" >"$PD_TEST_DUMP"
pd scan
check "scan, dumpsys ran out of time before the version: the version and the status stay" su_kept
# date of GNU takes an empty time for the last midnight: here an hour ago
mkdir -p "$STUBS/midnight"
cat >"$STUBS/midnight/date" <<EOF
#!/bin/sh
[ "\$1" = -d ] && [ -z "\$2" ] && exec $(command -v date) -d "@\$((\$($(command -v date) +%s) - 3600))" "\$3"
exec $(command -v date) "\$@"
EOF
"$REAL_CHMOD" 755 "$STUBS/midnight/date"
su_phone
su_dump 84200 $((su_now - 20))
sed "/Time=/d;/timeStamp=/d" "$PD_TEST_DUMP" >"$C/dump2"
cat "$C/dump2" >"$PD_TEST_DUMP"
PATH="$STUBS/midnight:$PATH" pd scan
check "status, updated an hour after midnight, the dump has no time: updated, with the time of the scan" all 'bo_says "$SU_WAITS"' 'su_named "$su_now"'
for f in "no time=/Time=/d;/timeStamp=/d" "times that are no times=s/\\(Time\\|timeStamp\\)=.*/\\1=null/" "empty times=s/\\(Time\\|timeStamp\\)=.*/\\1=/"; do
    su_phone
    su_dump 84200 $((su_now - 20))
    sed "${f#*=}" "$PD_TEST_DUMP" >"$C/dump2"
    cat "$C/dump2" >"$PD_TEST_DUMP"
    check "status, updated, the dump has ${f%%=*}: updated, with the time of the scan" all su_scan 'bo_says "$SU_WAITS"' 'su_named "$su_now"'
    su_report "$(date +%s)"
    check "status, updated, the dump has ${f%%=*}, then the Play Store started: active" bo_says "$BO_ACTIVE"
done
# The clock was a day ahead when the Play Store was updated
su_phone
su_dump 84200 $((su_now + 86400))
check "status, updated at a time that is still to come: updated" all su_scan 'bo_says "$SU_WAITS"'
su_report "$(date +%s)"
check "status, updated at a time that is still to come, then the Play Store started: active" bo_says "$BO_ACTIVE"
# The updates of the Play Store were removed: the version of the system image
# is back, with the time of its files
su_phone
su_dump 80000000 1230768000
check "status, back to the version of the system image, whose time is years ago: updated" all su_scan 'bo_says "$SU_WAITS"'
su_report "$(date +%s)"
check "status, back to the version of the system image, then the Play Store started: active" bo_says "$BO_ACTIVE"

# ---------------------------------------------------------------------------
# The status with no app detached: the module stays out of the Play Store and
# reports nothing, so the status says that no app is detached. It never says
# that a change still has to be applied, or "Active".
# ---------------------------------------------------------------------------

NA_NONE="No app is detached."
na_phone() { # one app, the Play Store started with it and the module works
    su_phone
    su_report $((su_now - 100))
}
na_phone
check "status, one app detached: active, not that no app is detached" bo_says "$BO_ACTIVE"
pd clear
rc=$?
check "clear: exit 0, its message, the Play Store is restarted" all 'rc_is 0' 'out_is "All apps re-attached"' store_restarted
check "status right after clear: no app is detached" bo_says "$NA_NONE"
na_keys() {
    for k in "loaded=$((su_now - 100))" loaded_packages=1 detached=0 hook=ok api=36 store_version=84100.0-21 store_changed=0 \
        "store_uid=$SU_UID" autodetach=off store_started=0 not_loaded=0; do
        grep -qx "$k" "$C/out" || return 1
    done
    [ "$(su_key list_changed)" = "$(stat -c %Y "$PD_DATA_DIR/detach.list")" ] && grep -q '^zygisk=' "$C/out"
}
check "status after clear: its values are those of the last report, no app detached" na_keys
touch -d "@$((su_now - 50))" "$PD_DATA_DIR/detach.list"
sleep 60 &
su_store=$!
check "status after clear, the Play Store runs with the empty list: no app is detached" su_running "$NA_NONE"
kill "$su_store"
wait "$su_store" 2>/dev/null
pd add com.example.app
touch -d "@$su_now" "$PD_DATA_DIR/detach.list"
check "status after clear and an add: the list changed" bo_says "$SU_CHANGED"
pd remove com.example.app
check "status after the last app was re-attached: no app is detached" bo_says "$NA_NONE"
na_phone
pd set
check "status after set without an app: no app is detached" bo_says "$NA_NONE"
na_phone
printf '# my apps\r\n\r\n   \n' >"$PD_DATA_DIR/detach.list"
touch -d "@$((su_now - 200))" "$PD_DATA_DIR/detach.list"
check "status, a list with only a comment and blank lines: no app is detached" bo_says "$NA_NONE"
fresh
mkdir -p "$C/noproc"
check "status of a new installation, no app was ever detached: no app is detached" bo_says "$NA_NONE"
na_phone
: >"$PD_DATA_DIR/detach.list"
su_dump 84200 $((su_now - 20))
check "status, no app detached and the Play Store was updated: no app is detached" all su_scan 'bo_says "$NA_NONE"'
for step in plt reverted; do
    case "$step" in
        plt) su_problem="Problem: the module could not start in the Play Store (step: plt)." ;;
        *) su_problem="Problem: your Zygisk undid the module's hook in the Play Store. Update ReZygisk or use Zygisk Next." ;;
    esac
    na_phone
    su_report $((su_now - 100)) $step
    pd clear
    check "status after clear, the step of the last start was $step: the problem comes first" bo_says "$su_problem"
done
na_phone
failing na-tr tr
PATH="$STUBS/na-tr:$PATH" PD_PROC=$C/noproc pd status
rc=$?
check "status, a list that cannot be read: exit 1, the error, not that no app is detached" \
    all 'rc_is 1' 'err_has "Error: cannot read $PD_DATA_DIR/detach.list"' 'not out_has "$NA_NONE"'

# ---------------------------------------------------------------------------
# The reader of the output ends early, as in "add ... | head -n 1". The change
# is made all the same (list, automatic backup, restart of the Play Store), and
# the next one works at once: no lock and no temporary file is left.
# (Most shells end a command without its EXIT trap then, bash does not.)
# ---------------------------------------------------------------------------

# unread <arguments>: play-detach with an output nobody reads any more: it
# starts once the other end of the pipe is closed. Exit status in $C/rc
unread() {
    "$REAL_RM" -f "$C/closed" "$C/rc"
    {
        until [ -e "$C/closed" ]; do sleep 0.02; done
        PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" "$@" 2>"$C/err"
        echo $? >"$C/rc"
    } | (
        exec <&-
        : >"$C/closed"
    )
    i=0
    while [ ! -s "$C/rc" ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i + 1)); done
}
ur_free() { [ -z "$(ls -A "$PD_DATA_DIR" | grep -e lock -e '\.tmp\.')" ] && [ -z "$(ls -A "$PD_STORAGE/Play-Detach" | grep '^\.')" ]; }
# the next change, only when no lock is there (it would wait for ten seconds)
ur_next() { ur_free && pd add com.example.next && grep -qx com.example.next "$PD_DATA_DIR/detach.list"; }
ur_saved() { [ "$(grep -v '^#' "$PD_STORAGE/Play-Detach/play-detach-auto.txt")" = "$1" ]; }
ur_phone() {
    fresh
    hand_list 'com.example.old\ncom.example.two\n'
    printf 'com.example.a\ncom.example.b\n' >"$C/in.txt"
}
OLD_TWO="com.example.old
com.example.two"
# Where SIGPIPE is ignored already, a shell prints an error for each line it cannot write
if [ "$("$SH" -c 'kill -PIPE $$; echo lives' 2>/dev/null)" = lives ]; then UR_IGNORED=1; else UR_IGNORED=; fi
ur_case() { # ur_case <name> <new list> <arguments>
    ur_name=$1
    ur_list=$2
    shift 2
    ur_phone
    unread "$@"
    check "$ur_name, nobody reads its output: the list, the automatic backup and the restart are done" \
        all 'list_lines_are "$ur_list"' 'ur_saved "$ur_list"' store_restarted
    if [ -n "$UR_IGNORED" ]; then
        skipped "$ur_name, nobody reads its output: no error text for each line (SIGPIPE is ignored here)"
    else
        check "$ur_name, nobody reads its output: no error text for each line" [ "$(wc -l <"$C/err")" -le 1 ]
    fi
    check "$ur_name, nobody reads its output: no lock is left, the next change works" ur_next
}
ur_case add "com.example.a
com.example.b
com.example.c
$OLD_TWO" add com.example.a com.example.b com.example.c
ur_case remove com.example.two remove com.example.old com.example.x com.example.y
ur_case set "$AB2" set com.example.a com.example.b
ur_case import "$AB2
$OLD_TWO" import "$C/in.txt"
ur_case restore "$AB2" restore "$C/in.txt"
ur_phone
unread clear
check "clear, nobody reads its output: the list is empty, the Play Store is restarted" all '[ ! -s "$PD_DATA_DIR/detach.list" ]' store_restarted
check "clear, nobody reads its output: no lock is left, the next change works" ur_next
ur_phone
echo "1700000000 detach user com.example.old" >"$PD_DATA_DIR/history.log"
unread history clear
check "history clear, nobody reads its output: cleared, no lock is left, the next change works" all '[ ! -s "$PD_DATA_DIR/history.log" ]' ur_next
ur_phone
echo "1700000000 com.example.old" >"$PD_DATA_DIR/auto.log"
unread autolog clear
check "autolog clear, nobody reads its output: cleared, no lock is left, it works again" all '[ ! -s "$PD_DATA_DIR/auto.log" ]' ur_free 'pd autolog clear'
ur_phone
unread autoskip add com.example.shop
check "autoskip add, nobody reads its output: added, no lock is left, the next change works" \
    all 'ur_free' 'pd autoskip add com.example.tool' 'out_is "com.example.shop
com.example.tool"'
su_phone
unread autodetach on
check "autodetach on, nobody reads its output: on, no lock is left, a scan works" all '[ -e "$PD_DATA_DIR/auto-detach" ]' ur_free 'pd scan'
su_phone
pd autodetach on
ad_apps com.example.app com.example.new
unread scan
check "scan that detaches an app, nobody reads its output: the list, the automatic backup and the restart are done" \
    all 'list_lines_are "com.example.app
com.example.new"' 'ur_saved "com.example.app
com.example.new"' store_restarted
check "scan that detaches an app, nobody reads its output: no lock is left, the next scan and change work" all ur_free 'pd scan' ur_next

# The real head, and more messages than a pipe holds: the command is still
# writing when head ends
fresh
awk 'BEGIN { for (i = 1; i <= 2000; i++) printf "com.example.n%018d\n", i }' >"$C/names"
# shellcheck disable=SC2046 # one argument per name
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add $(cat "$C/names") 2>"$C/err" | head -n 1 >"$C/out"
check "add of many apps with head -n 1: its first message, every app on the list and in the automatic backup, the restart" \
    all 'out_is "Detached: com.example.n000000000000000001"' 'cmp -s "$C/names" "$PD_DATA_DIR/detach.list"' 'ur_saved "$(cat "$C/names")"' store_restarted
check "add of many apps with head -n 1: no lock is left, the next change works" ur_next
ur_phone
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" list 2>"$C/err" | head -n 1 >"$C/out"
check "list with head -n 1: the first app" all 'out_is com.example.old' as_edited ur_free

# Another change waits for the lock while the reader ends
ur_phone
: >"$C/h.wait"
(
    PD_TEST_SORT_FLAG=$C/h
    export PD_TEST_SORT_FLAG
    unread add com.example.a com.example.b
) &
ur_first=$!
i=0
while [ ! -s "$C/h.reached" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
PATH="$STUBS:$PATH" PD_BB=1 "$SH" "$ROOT/module/play-detach" add com.example.c >"$C/second.out" 2>&1 &
ur_second=$!
"$REAL_RM" -f "$C/h.wait"
wait "$ur_first"
i=0
while kill -0 "$ur_second" 2>/dev/null && [ $i -lt 40 ]; do sleep 0.1; i=$((i + 1)); done
kill "$ur_second" 2>/dev/null
wait "$ur_second" 2>/dev/null
rc=$?
check "add, nobody reads its output, another add waits meanwhile: that one works at once, both are on the list" \
    all 'rc_is 0' 'list_lines_are "$AB2
com.example.c
$OLD_TWO"' ur_free

# What stays: a change that fails or is ended, whether its output is read or not
ur_phone
unread add "bad name"
check "add of a bad name, nobody reads its output: exit 1, the error, nothing changed" all '[ "$(cat "$C/rc")" = 1 ]' 'err_has "invalid package name"' as_edited ur_free
ur_phone
PD_TEST_SORT_FAIL=1
export PD_TEST_SORT_FAIL
unread add com.example.a
unset PD_TEST_SORT_FAIL
check "add, a stage of the change fails and nobody reads its output: exit 1, the error, nothing changed" \
    all '[ "$(cat "$C/rc")" = 1 ]' 'err_has "Error: cannot write"' as_edited ur_free
for s in TERM INT HUP; do
    if [ "$("$SH" -c "trap 'exit 7' $s; kill -$s \$\$; exit 0"; echo $?)" != 7 ]; then
        skipped "add ended by $s, nobody reads its output ($s is ignored here)"
        continue
    fi
    ur_phone
    "$REAL_RM" -f "$C/m.reached" "$C/m.pid"
    : >"$C/m.wait"
    kill_at "$C/m" "$s" "$C/m.pid"
    ur_killer=$!
    PATH="$STUBS:$PATH" PD_BB=1 PD_TEST_MKDIR_FLAG=$C/m "$SH" -c 'echo $$ >"$1"; shift; exec "$@"' sh "$C/m.pid" \
        "$SH" "$ROOT/module/play-detach" add com.example.a 2>"$C/err" | (exec <&-; exit 0)
    wait "$ur_killer"
    i=0
    while kill -0 "$(cat "$C/m.pid")" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
    check "add ended by $s before the list is written, nobody reads its output: nothing changed, no lock is left" all '[ -e "$C/m.reached" ]' as_edited ur_free
done
# Started with SIGPIPE ignored, as a service of a root manager can be
ur_quiet() { (trap '' PIPE; pd "$@"); }
ur_phone
ur_quiet add com.example.a com.example.old
rc=$?
check "add started with SIGPIPE ignored: exit 0, its messages, no error text, backed up and restarted" \
    all 'rc_is 0' 'out_is "Detached: com.example.a
Already detached: com.example.old"' '[ ! -s "$C/err" ]' 'ur_saved "com.example.a
$OLD_TWO"' store_restarted ur_next
su_phone
su_dump 84200 $((su_now - 20))
ur_quiet scan
rc=$?
check "scan started with SIGPIPE ignored: exit 0, its message, no error text" all 'rc_is 0' 'out_is "Scan done, auto-detach is off"' '[ ! -s "$C/err" ]' ur_free
ur_phone
(trap '' PIPE; unread add com.example.a com.example.b)
check "add started with SIGPIPE ignored, nobody reads its output: the change is done, no lock is left, the next one works" \
    all 'list_lines_are "$AB2
$OLD_TWO"' 'ur_saved "$AB2
$OLD_TWO"' store_restarted ur_next

# ---------------------------------------------------------------------------
# backup to a folder of shared storage typed in upper or lower case. Shared
# storage ignores the case on Android: /data/media is a folder that does
# (casefold), and its view under /storage finds a folder under any case. The
# file lands in the folder that is there, or the command says what is wrong
# with the path. Elsewhere two names that differ in case are two folders.
# ---------------------------------------------------------------------------

# A folder that ignores the case, made by a normal user in a name space of its
# own (tmpfs with casefold, Linux 6.13). The view under /storage gives back a
# name as it was typed: folders of each case stand for it. (PD_FS_ROOT)
cat >"$WORK/anycase.sh" <<'EOF2'
# anycase.sh <root folder> <results> <play-detach>
R=$1
mount -t tmpfs -o casefold any "$R/data/media" || exit 77
for c in chattr /usr/bin/chattr /usr/sbin/chattr; do "$c" +F "$R/data/media" 2>/dev/null && break; done
mkdir -p "$R/data/media/0/Download/Lists" "$R/data/media/10/Download" || exit 77
[ -d "$R/data/media/0/download/LISTS" ] || exit 77
try() { # try <name> <results> <play-detach> <folder of the backup>
    mkdir "$2/$1.d" || return
    "$SH" "$3" backup "$4/$1.txt" >"$2/$1.d/out" 2>"$2/$1.d/err"
    echo $? >"$2/$1.d/rc"
    (cd "$R" && find data/media storage -name "$1.txt" -o -name '.play-detach*') >"$2/$1.d/files"
    f=$(find "$R/data/media" -name "$1.txt")
    [ -z "$f" ] || { cat "$f" >"$2/$1.d/saved"; stat -c %a "$f" >"$2/$1.d/mode"; }
}
try exact "$2" "$3" "$R/sdcard/Download"
try direct "$2" "$3" "$R/data/media/0/download"
try nowhere "$2" "$3" "$R/sdcard/nothing"
try lower "$2" "$3" "$R/sdcard/download"
try upper "$2" "$3" "$R/sdcard/DOWNLOAD"
try emulated "$2" "$3" "$R/storage/emulated/0/download"
try primary "$2" "$3" "$R/storage/self/primary/download"
try inner "$2" "$3" "$R/sdcard/download/lists"
try user10 "$2" "$3" "$R/storage/emulated/10/download"
exit 0
EOF2
fresh
pd add com.example.app
AC=$C/anycase
mkdir -p "$AC" "$C/r/data/media" "$C/r/storage/self"
for d in 0/Download/Lists 0/download/lists 0/DOWNLOAD 10/Download 10/download; do mkdir -p "$C/r/storage/emulated/$d"; done
ln -s "$C/r/storage/emulated/0" "$C/r/storage/self/primary"
ln -s "$C/r/storage/self/primary" "$C/r/sdcard"
if have unshare; then
    SH=$SH PD_BB=1 PD_FS_ROOT=$C/r PATH="$STUBS:$PATH" unshare -Urm "$SH" "$WORK/anycase.sh" "$C/r" "$AC" "$ROOT/module/play-detach" >"$AC/log" 2>&1
    ac_rc=$?
else
    ac_rc=77
fi
ac_typed() { # ac_typed <name>: the folder as it was given
    case "$1" in
        exact) echo "$C/r/sdcard/Download" ;;
        direct) echo "$C/r/data/media/0/download" ;;
        nowhere) echo "$C/r/sdcard/nothing" ;;
        lower) echo "$C/r/sdcard/download" ;;
        upper) echo "$C/r/sdcard/DOWNLOAD" ;;
        emulated) echo "$C/r/storage/emulated/0/download" ;;
        primary) echo "$C/r/storage/self/primary/download" ;;
        inner) echo "$C/r/sdcard/download/lists" ;;
        user10) echo "$C/r/storage/emulated/10/download" ;;
    esac
}
ac_saved() { # ac_saved <name> <the folder under data/media>: the file is there only, readable for the apps
    [ "$(cat "$AC/$1.d/rc")" = 0 ] && [ "$(cat "$AC/$1.d/out")" = "Saved 1 package(s) to $(ac_typed "$1")/$1.txt" ] &&
        [ ! -s "$AC/$1.d/err" ] && [ "$(cat "$AC/$1.d/files")" = "data/media/$2/$1.txt" ] &&
        grep -qx com.example.app "$AC/$1.d/saved" && [ "$(cat "$AC/$1.d/mode")" = 664 ]
}
ac_refused() { # ac_refused <name>: exit 1 with an error, nothing is written
    [ "$(cat "$AC/$1.d/rc")" = 1 ] && [ ! -s "$AC/$1.d/out" ] && [ ! -s "$AC/$1.d/files" ] && grep -q '^Error: ' "$AC/$1.d/err"
}
ac_told() { ac_refused "$1" && grep -qi 'no such folder' "$AC/$1.d/err" && grep -qi 'upper and lower case' "$AC/$1.d/err"; }
if [ "$ac_rc" = 0 ]; then
    check "backup to /sdcard/Download, storage that ignores the case: saved there" ac_saved exact 0/Download
    check "backup to /data/media/0/download, storage that ignores the case: saved in Download" ac_saved direct 0/Download
    check "backup to /sdcard/nothing, storage that ignores the case: exit 1 with an error, nothing written" ac_refused nowhere
    for f in lower:/sdcard/download=0/Download upper:/sdcard/DOWNLOAD=0/Download emulated:/storage/emulated/0/download=0/Download \
        primary:/storage/self/primary/download=0/Download inner:/sdcard/download/lists=0/Download/Lists \
        user10:/storage/emulated/10/download=10/Download; do
        ac_name=${f%%:*}
        ac_path=${f#*:}
        ac_real=${f#*=}
        check "backup to ${ac_path%=*}, storage that ignores the case: saved in the ${ac_real#*/} of that user or told what is wrong with the path" \
            eval 'ac_saved "$ac_name" "$ac_real" || ac_told "$ac_name"'
    done
else
    skipped "backup to a folder typed in another case (needs unshare and a tmpfs with casefold)"
fi

# What stays, on file systems that tell upper and lower case apart
fresh
pd add com.example.app
mkdir "$C/Lists" "$C/lists"
pd backup "$C/Lists/x.txt"
pd backup "$C/lists/y.txt"
check "backup to two folders outside shared storage that differ in case: each file in its own" \
    all '[ "$(ls -A "$C/Lists")" = x.txt ]' '[ "$(ls -A "$C/lists")" = y.txt ]'
cw_nothing() { # cw_nothing <file>: refused with an error, nothing is made
    pd backup "$1"
    rc=$?
    rc_is 1 && err_has "Error: " && [ ! -s "$C/out" ] && [ ! -e "$1" ] && [ ! -d "${1%/*}" ]
}
check "backup to a third case of them: exit 1 with an error, nothing written" \
    all 'cw_nothing "$C/LISTS/z.txt"' '[ "$(ls -A "$C/Lists" "$C/lists" | grep -c txt)" = 2 ]'
check "backup to a folder that is not there: exit 1 with an error, nothing written" cw_nothing "$C/nowhere/z.txt"
CW=$C/r
mkdir -p "$CW/data/media/0/Music" "$CW/data/media/0/music" "$CW/storage/emulated/0/Music" "$CW/storage/emulated/0/music" "$CW/storage/AB12-CD34/Download"
ln -s "$CW/storage/emulated/0" "$CW/sdcard"
PD_FS_ROOT=$CW pd backup "$CW/sdcard/Music/x.txt"
PD_FS_ROOT=$CW pd backup "$CW/sdcard/music/y.txt"
check "backup to two folders of storage that tells the case apart: each file in its own" \
    all '[ "$(ls -A "$CW/data/media/0/Music")" = x.txt ]' '[ "$(ls -A "$CW/data/media/0/music")" = y.txt ]'
PD_FS_ROOT=$CW pd backup "$CW/storage/AB12-CD34/Download/x.txt"
check "backup to an SD card: written as given" \
    all 'out_is "Saved 1 package(s) to $CW/storage/AB12-CD34/Download/x.txt"' 'grep -qx com.example.app "$CW/storage/AB12-CD34/Download/x.txt"'
check "backup to a folder that is not in shared storage: exit 1 with an error, nothing written" \
    all '(PD_FS_ROOT=$CW; export PD_FS_ROOT; cw_nothing "$CW/sdcard/nothing/x.txt")' '[ ! -e "$CW/data/media/0/nothing" ]'
# A link in /data/media is not followed, whatever its name looks like
mkdir -p "$C/behind" "$CW/data/media/0/Download"
for n in Papers download; do
    mkdir -p "$CW/storage/emulated/0/$n"
    ln -s "$C/behind" "$CW/data/media/0/$n"
    PD_FS_ROOT=$CW pd backup "$CW/sdcard/$n/x.txt"
    check "backup to a folder that is a link in /data/media ($n): nothing written behind it" [ -z "$(ls -A "$C/behind")" ]
done

# ---------------------------------------------------------------------------
# An update of the module and its removal, each as a root manager does them.
#   - an update with a detach.list that holds no app leaves the automatic
#     backup alone; with one app or more the list is saved, as before
#   - the module is removed while the phone starts, before the first unlock:
#     nothing in the folder of Termux can be found by its name then. Once the
#     phone was unlocked the command play-detach in Termux is gone, or it takes
#     itself away at its first use and says so. A command of something else and
#     the one of a newer installation stay, and the start is not held up
# The real customize.sh and uninstall.sh run from a copy of module/ in which
# only the fixed folders of the phone point into the case folder.
# ---------------------------------------------------------------------------

UP_C=$WORK/case
UP_ROOT=$WORK/updown
UP_BIN=$UP_C/dd/com.termux/files/usr/bin
UP_CMD=$UP_BIN/play-detach
UP_NOKEY=3vGkLmQ2pXwZ,a8TfR0bYc # a name as it looks without the key
# (a shell can have a sleep of its own: the program is looked up in PATH)
UP_SLEEP=sleep
old_ifs=$IFS
IFS=:
for d in $PATH; do [ -x "$d/sleep" ] && UP_SLEEP=$d/sleep && break; done
IFS=$old_ifs

mkdir -p "$UP_ROOT"
cp -R "$ROOT/module" "$UP_ROOT/module"
for f in customize.sh uninstall.sh; do
    sed -e "s|/data/adb|$UP_C/adb|g" -e "s|/data/data|$UP_C/dd|g" -e "s|/data/user/0|$UP_C/dd|g" \
        -e "s|/data/media/0|$UP_C/storage|g" "$ROOT/module/$f" >"$UP_ROOT/module/$f"
done
# reached only when the script neither ended the installer nor set -e in it
printf '%s\n' 'case $- in *e*) ;; *) ui_print "the installer goes on" ;; esac' >>"$UP_ROOT/module/customize.sh"
# a pause of uninstall.sh is the stand-in below, also where sleep is built in
{
    echo '#!/system/bin/sh'
    echo "sleep() { \"$UP_C/bin/sleep\" \"\$@\"; }"
    sed 1d "$UP_ROOT/module/uninstall.sh"
} >"$UP_ROOT/un.sh"
mv "$UP_ROOT/un.sh" "$UP_ROOT/module/uninstall.sh"
# the command of the module: the real one, each start is noted
printf '#!/bin/sh\necho "$*" >>"%s/starts"\nexec %s "%s/module/play-detach" "$@"\n' "$UP_C" "$SH" "$ROOT" \
    >"$UP_ROOT/module/play-detach"
"$REAL_CHMOD" 755 "$UP_ROOT/module/play-detach"

# what uninstall.sh left running (its environment has the mark; a process that
# starts another program has none for a moment, so none is left after two looks)
up_look() { cat /proc/[0-9]*/environ 2>/dev/null | tr '\0' '\n' | grep -qxF "PD_TEST_UNINSTALL=$WORK"; }
up_left() { up_look || { "$UP_SLEEP" 0.02; up_look; }; }
up_kill() {
    up_left || return 0
    for p in /proc/[0-9]*; do
        tr '\0' '\n' 2>/dev/null <"$p/environ" | grep -qxF "PD_TEST_UNINSTALL=$WORK" && kill -9 "${p#/proc/}" 2>/dev/null
    done
    return 0
}

# An unlocked phone without Termux and without the module. Files in the case
# folder say how far it is: booted (the start is complete), open (unlocked).
up_phone() {
    up_kill
    [ ! -d "$UP_C/adb" ] || "$REAL_CHMOD" 700 "$UP_C/adb"
    fresh
    rmdir "${C:?}/data"
    mkdir -p "$C/adb/modules" "$C/dd" "$C/bin" "$C/storage/Android"
    PD_DATA_DIR=$C/adb/play-detach
    : >"$C/booted"
    : >"$C/open"
    # Android: this property is set once the storage of the user is open
    cat >"$C/bin/getprop" <<STUB
#!/bin/sh
case "\$1" in
    sys.boot_completed | dev.bootcomplete) [ -e "$C/booted" ] && echo 1 || echo ;;
    sys.user.0.ce_available) [ -e "$C/open" ] && echo true || echo ;;
    ro.crypto.state) echo encrypted ;;
    ro.crypto.type) echo file ;;
    *) echo ;;
esac
STUB
    cat >"$C/bin/am" <<STUB
#!/bin/sh
[ -e "$C/booted" ] || { echo "cmd: Can't find service: activity" >&2; exit 20; }
[ "\$1" = get-started-user-state ] || exit 0
[ -e "$C/open" ] && echo RUNNING_UNLOCKED || echo RUNNING_LOCKED
STUB
    # any pause is short, but lasts while ticks.hold is there (at most 20 s)
    cat >"$C/bin/sleep" <<STUB
#!/bin/sh
echo tick >>"$C/ticks"
i=0
while [ -e "$C/ticks.hold" ] && [ \$i -lt 400 ]; do "$UP_SLEEP" 0.05; i=\$((i + 1)); done
exec "$UP_SLEEP" 0.01
STUB
    # su as in Termux: root's sh gets the words after -c as one line. Only it
    # sees /data/adb. A request that is refused, a phone without su: the
    # words and the status of the real ones
    cat >"$C/bin/su" <<STUB
#!/bin/sh
case "\$(cat "$C/su.no" 2>/dev/null)" in
    refused) echo "Permission denied" >&2; exit 13 ;;
    none) echo "No su program found on this device. Termux"; exit 1 ;;
esac
[ "\$1" = -c ] || exit 9
shift
"$REAL_CHMOD" 700 "$C/adb"
sh -c "\$*"
rc=\$?
"$REAL_CHMOD" 000 "$C/adb"
exit \$rc
STUB
    "$REAL_CHMOD" 755 "$C/bin/getprop" "$C/bin/am" "$C/bin/sleep" "$C/bin/su"
    : >"$C/ticks"
    : >"$C/starts"
}
up_termux() {
    mkdir -p "$UP_BIN"
    echo 'echo another tool' >"$UP_BIN/other"
}
# The phone starts again: locked, and without the key the names in the
# storage of the user are not the real ones
up_start() {
    rm -f "$C/booted" "$C/open"
    mkdir -p "$C/closed/dd" "$C/closed/storage"
    for d in dd storage; do
        for f in "$C/$d"/*; do [ ! -e "$f" ] || mv "$f" "$C/closed/$d/"; done
        mkdir "$C/$d/$UP_NOKEY"
    done
}
up_booted() {
    : >"$C/booted"
    # scripts of the root manager's service.d run at every start
    for f in "$C/adb/service.d"/*; do
        [ -x "$f" ] || continue
        rm -f "$C/service.on"
        PATH="$C/bin:$STUBS:$PATH" PD_TEST_UNINSTALL=$WORK \
            sh -c ': >"$1"; exec "$2" "$3"' sh "$C/service.on" "$SH" "$f" </dev/null >/dev/null 2>&1 &
        i=0
        while [ ! -e "$C/service.on" ] && [ $i -lt 100 ]; do "$UP_SLEEP" 0.05; i=$((i + 1)); done
    done
}
up_unlock() {
    for d in dd storage; do
        rmdir "${C:?}/${d:?}/${UP_NOKEY:?}"
        for f in "$C/closed/$d"/*; do [ ! -e "$f" ] || mv "$f" "$C/$d/"; done
    done
    : >"$C/open"
}
# what is left running has looked at the locked phone a few times (or 2 s)
up_looks() {
    n=$(($(wc -l <"$C/ticks") + 3))
    i=0
    while [ "$(wc -l <"$C/ticks")" -lt "$n" ] && [ $i -lt 40 ] && up_left; do "$UP_SLEEP" 0.05; i=$((i + 1)); done
}
# from here on what is left running stands still in a pause, until ticks.hold
# goes: a pause that began after the file was made keeps it (or 2 s)
up_hold() {
    : >"$C/ticks.hold"
    n=$(wc -l <"$C/ticks")
    i=0
    while [ "$(wc -l <"$C/ticks")" -le "$n" ] && [ $i -lt 40 ] && up_left; do "$UP_SLEEP" 0.05; i=$((i + 1)); done
}
# nothing of uninstall.sh runs any more (at most 15 s)
up_settled() {
    i=0
    while up_left; do
        [ $i -lt 300 ] || { echo "     still running 15 s after the unlock"; return 1; }
        "$UP_SLEEP" 0.05
        i=$((i + 1))
    done
}

# The installation, and what the root manager does before and after it: the
# new module lies in modules_update until the next start, and modules has only
# its module.prop and a mark
up_unpack() {
    mkdir -p "$C/adb/modules_update"
    rm -rf "${C:?}/adb/modules_update/play-detach"
    cp -R "$UP_ROOT/module" "$C/adb/modules_update/play-detach"
    (
        ROOT=$UP_ROOT TBIN=$UP_BIN
        install_module
    )
}
up_marked() {
    mkdir -p "$C/adb/modules/play-detach"
    cp "$C/adb/modules_update/play-detach/module.prop" "$C/adb/modules/play-detach/module.prop"
    : >"$C/adb/modules/play-detach/update"
    rm -f "$C/adb/modules/play-detach/remove"
}
up_install() { up_unpack && up_marked; }
# at the next start the new module is put in place
up_placed() {
    rm -rf "${C:?}/adb/modules/play-detach"
    mv "$C/adb/modules_update/play-detach" "$C/adb/modules/play-detach"
}
up_ended() { ! grep -q ABORT "$C/install.log" && grep -q 'Manage apps from' "$C/install.log" && grep -qx 'the installer goes on' "$C/install.log"; }
# The module goes: its uninstall.sh runs in its folder, the root manager waits
# for it (here 8 s), then the folder is deleted
up_remove() {
    : >"$C/adb/modules/play-detach/remove"
    (
        cd "$C/adb/modules/play-detach" || exit 1
        PATH=$C/bin:$STUBS:$PATH PD_TEST_UNINSTALL=$WORK PD_TERMUX_BIN=$UP_BIN
        export PATH PD_TEST_UNINSTALL PD_TERMUX_BIN
        timeout 8 "$SH" "$C/adb/modules/play-detach/uninstall.sh" </dev/null >"$C/un.out" 2>&1
    )
    rc=$?
    rm -rf "${C:?}/adb/modules/play-detach"
}
# play-detach typed in Termux, which cannot look into /data/adb itself
up_use() {
    "$REAL_CHMOD" 000 "$C/adb"
    PATH="$C/bin:$STUBS:$PATH" sh "$UP_CMD" "$@" </dev/null >"$C/out" 2>"$C/err"
    rc=$?
    "$REAL_CHMOD" 700 "$C/adb"
}
up_there() { [ -e "$UP_CMD" ] || [ -L "$UP_CMD" ]; }
# the command is gone, or goes at its first use: an error status and a line
# that is not just the one of the shell about the missing file of the module
up_goes() {
    i=0
    while up_there && up_left && [ $i -lt 300 ]; do "$UP_SLEEP" 0.05; i=$((i + 1)); done
    if up_there; then
        up_use list
        [ "$rc" != 0 ] || { echo "     used after the removal: exit 0"; return 1; }
        cat "$C/out" "$C/err" | grep -vE 'modules/play-detach/play-detach.*(not found|No such file)' | grep -q '[A-Za-z][A-Za-z]* .*[A-Za-z]' ||
            { echo "     used after the removal: no message but the one of the shell"; return 1; }
    fi
    ! up_there || { echo "     the command is still in Termux"; return 1; }
    [ "$(ls -A "$UP_BIN")" = other ] || { echo "     in Termux: $(ls -A "$UP_BIN" | tr '\n' ' ')"; return 1; }
}
# a phone with Termux and the module, installed and started, with two apps
up_module() {
    up_phone
    up_termux
    up_install
    up_placed
    printf '%s\n' "$AB2" >"$PD_DATA_DIR/detach.list"
}

# --- an update and the automatic backup ---

UP_AUTO=$UP_C/storage/Play-Detach/play-detach-auto.txt
UP_LINE="- Detached apps saved to Play-Detach/play-detach-auto.txt"
# up_list <text>: the module is there with this list (printf %b) and an
# automatic backup of two apps
up_list() {
    up_phone
    up_install
    up_placed
    printf '%b' "$1" >"$PD_DATA_DIR/detach.list"
    { bk_line 2 && printf '\n%s\n' "$AB2"; } >"$UP_AUTO"
    cp "$UP_AUTO" "$C/before.txt"
    up_was=$(stat -c %i.%Y "$UP_AUTO")
    : >"$C/starts"
}
# the file is still that one, and nothing says that it was saved
up_kept() {
    up_ended || { echo "     the installer did not end well"; return 1; }
    cmp -s "$C/before.txt" "$UP_AUTO" && [ "$(stat -c %i.%Y "$UP_AUTO")" = "$up_was" ] ||
        { echo "     the backup now: $(tr '\n' ';' <"$UP_AUTO")"; return 1; }
    not grep -qF "play-detach-auto.txt" "$C/install.log"
}
up_saved() { # up_saved <names>: saved with these, and said once
    up_ended && [ "$(grep -v '^#' "$UP_AUTO")" = "$1" ] && [ "$(grep -cxF -- "$UP_LINE" "$C/install.log")" = 1 ]
}

for e in "one empty line=\\n" "three empty lines=\\n\\n\\n" "empty lines with CR line ends=\\r\\n\\r\\n" "only spaces and a tab=  \\t" \
    "every app commented out=# com.example.a\\n# com.example.b\\n" "a comment without a line end=#com.example.a" \
    "a comment after spaces and an empty line=  # com.example.a\\n\\n" "only a byte order mark=$mark_" \
    "a byte order mark before a comment, CR line ends=$mark_# my apps\\r\\n"; do
    up_list "${e#*=}"
    up_install
    check "update with a list that holds ${e%%=*}: the automatic backup stays as it is" up_kept
done
up_list '# com.example.a\n'
rm -f "$UP_AUTO"
up_install
check "update with every app commented out and no automatic backup: none without an app is made" all up_ended '[ ! -e "$UP_AUTO" ]'

up_list ''
up_install
check "update with an empty list file: the automatic backup stays as it is" up_kept
up_list ''
rm -f "$PD_DATA_DIR/detach.list"
up_install
check "update without a list file: the automatic backup stays as it is" up_kept
for e in "one app=com.example.own\\n" "one app without a line end=com.example.own" \
    "one app between comments and empty lines=# my apps\\n\\n  com.example.own \\n# com.example.a\\n" \
    "a byte order mark and one app, CR line ends=${mark_}com.example.own\\r\\n"; do
    up_list "${e#*=}"
    up_install
    check "update with a list that holds ${e%%=*}: saved as the automatic backup, with the line on the screen" up_saved com.example.own
done
check "update with one app: the backup says how many it holds, mode 664, no staging folder left" \
    all 'grep -qF ", 1 package(s)" "$UP_AUTO"' '[ "$(stat -c %a "$UP_AUTO")" = 664 ]' \
    '[ "$(ls -A "$PD_STORAGE/Play-Detach")" = play-detach-auto.txt ]'
up_list 'com.example.dot.\n'
up_install
check "update with only a name with a dot at its end, from an earlier version: saved as the automatic backup" up_saved com.example.dot.
up_list '# com.example.a\n'
printf 'com.example.zip\n' >"$C/detach.txt"
up_install
rm -f "$C/detach.txt"
check "update with every app commented out and a detach.txt: the app of that file is saved" up_saved com.example.zip

# The time of an update: no pause, and the command is started at most twice
up_quick() { [ ! -s "$C/ticks" ] && [ "$(wc -l <"$C/starts")" -le 2 ]; }
for e in "an app=com.example.own\\n" "no app=# com.example.a\\n"; do
    up_list "${e#*=}"
    cp "$C/bin/sleep" "$STUBS/sleep"
    up_install
    rm -f "${STUBS:?}/sleep"
    check "update with ${e%%=*} on the list: no pause, the command is started twice at most" all up_ended up_quick
done
# Another command changes the list in the same moment and holds its lock
up_list 'com.example.own\n'
mkdir "$PD_DATA_DIR/list.lock"
up_install
check "update while another command holds the list: saved all the same, the lock of that command stays" \
    all 'up_saved com.example.own' '[ -d "$PD_DATA_DIR/list.lock" ]'

for e in "an app=com.example.own\\n" "no app=# com.example.a\\n"; do
    up_list "${e#*=}"
    : >"$PD_DATA_DIR/no-auto-backup"
    up_install
    check "update with the automatic backup off and ${e%%=*} on the list: the old backup stays, off stays off" \
        all up_kept '[ -e "$PD_DATA_DIR/no-auto-backup" ]'
done
up_list 'com.example.own\n'
mv "$PD_STORAGE/Play-Detach" "$C/behind"
ln -s "$C/behind" "$PD_STORAGE/Play-Detach"
up_install
check "update with Play-Detach as a link: no backup behind it, none in Download, no line about one" \
    all up_ended 'cmp -s "$C/before.txt" "$C/behind/play-detach-auto.txt"' '[ -z "$(ls -A "$PD_STORAGE/Download")" ]' \
    'not grep -qF play-detach-auto.txt "$C/install.log"'
up_list 'com.example.own\n'
mv "$PD_STORAGE" "$C/away"
up_install
check "update without shared storage: no copy, no line about one, the list stays" \
    all up_ended '[ ! -e "$PD_STORAGE" ]' 'not grep -qF play-detach-auto.txt "$C/install.log"' 'list_is com.example.own'

# A backup that cannot be made
up_list 'com.example.own\n'
rm -f "$UP_AUTO"
mkdir "$UP_AUTO"
up_install
check "update, a folder has the name of the automatic backup: the installer goes on, no line about a backup" \
    all up_ended '[ -d "$UP_AUTO" ]' '[ -z "$(ls -A "$UP_AUTO")" ]' 'not grep -qF play-detach-auto.txt "$C/install.log"'
failing up-tr tr
up_list 'com.example.own\n'
(
    PATH=$STUBS/up-tr:$PATH
    up_install
)
check "update while the list cannot be read: the installer goes on, the old backup stays" up_kept

# --- the module is removed ---

up_module
up_start
up_remove
up_booted
up_looks
up_unlock
check "module removed while the phone is locked: after the unlock the command in Termux is gone, or goes at its first use with a message" up_goes
up_module
up_start
up_remove
up_unlock
up_booted
check "module removed, a phone without a screen lock: the command in Termux is gone, or goes at its first use with a message" up_goes
up_module
up_start
up_remove
up_booted
up_unlock
up_settled
up_install
up_start
up_placed
up_booted
up_unlock
up_start
up_remove
up_booted
up_looks
up_unlock
check "module removed, installed again and removed again: the command in Termux is gone, or goes at its first use with a message" up_goes

# removed on an unlocked phone (a root manager can remove all modules so)
up_module
up_remove
check "module removed on an unlocked phone: the command in Termux is gone" all up_settled 'not up_there' '[ "$(ls -A "$UP_BIN")" = other ]'
up_module
up_first() { # the command as the first version wrote it
    printf '%s\n' '#!/data/data/com.termux/files/usr/bin/sh' "exec su -c $C/adb/modules/play-detach/play-detach \"\$@\"" >"$UP_CMD"
}
up_first
up_remove
check "module removed on an unlocked phone, the command in Termux is of the first version: gone too" all up_settled 'not up_there'

# the start of the phone: each pause lasts until uninstall.sh has ended
up_module
echo com.example.kept >"$UP_AUTO"
up_start
: >"$C/ticks.hold"
up_remove
check "module removed while the phone is locked: uninstall.sh ends, it does not wait for the unlock" [ "$rc" -lt 124 ]
check "module removed while the phone is locked: its data folder is gone at once" [ ! -e "$PD_DATA_DIR" ]
rm -f "$C/ticks.hold"
up_booted
up_unlock
up_settled
check "module removed: the backups in Play-Detach stay" sh -c '[ "$(cat "$1")" = com.example.kept ]' sh "$UP_AUTO"
check "module removed: nothing is left running after the unlock, and nothing in the folders of the root manager" \
    all up_settled '[ -z "$(find "$C/adb" ! -type d)" ]'

# no Termux, or one without the command
for e in "without Termux" "with a Termux that never had the command"; do
    up_module
    rm -rf "${C:?}/dd/com.termux"
    [ "$e" = "without Termux" ] || up_termux
    find "$C/dd" | sort >"$C/dd.before"
    up_start
    up_remove
    up_booted
    up_looks
    up_unlock
    check "module removed on a phone $e: nothing is made there, nothing waits on after the unlock" \
        all up_settled 'find "$C/dd" | sort | cmp -s - "$C/dd.before"'
done

# a command of that name that is not ours
up_foreign() {
    [ "$(cat "$UP_CMD" 2>/dev/null)" = 'echo my own command' ] && [ "$(stat -c %a "$UP_CMD")" = 700 ]
}
up_own_file() {
    rm -f "$UP_CMD"
    echo 'echo my own command' >"$UP_CMD"
    "$REAL_CHMOD" 700 "$UP_CMD"
}
up_module
up_own_file
up_remove
up_settled
check "module removed on an unlocked phone: another command named play-detach stays" up_foreign
up_module
up_own_file
up_start
up_remove
up_booted
up_looks
up_unlock
up_settled
up_use
check "module removed while the phone is locked: another command named play-detach stays and works" \
    all up_foreign 'rc_is 0' 'out_is "my own command"'
up_module
rm -f "$UP_CMD"
echo 'echo my own command' >"$C/dd/com.termux/files/mine"
ln -s ../../mine "$UP_CMD"
up_start
up_remove
up_booted
up_looks
up_unlock
up_settled
check "module removed while the phone is locked: a link named play-detach to another command stays, and what it points to" \
    all '[ -L "$UP_CMD" ]' '[ "$(cat "$UP_CMD")" = "echo my own command" ]'

# --- removed and installed again ---

# the command of the new installation is there, before the restart also after
# it was used (the module is not in place yet, so it cannot work)
up_new_stays() {
    up_there || { echo "     the command is gone"; return 1; }
    up_use list
    up_there || { echo "     the command is gone after its use before the restart"; return 1; }
    grep -qF modules/play-detach/play-detach "$UP_CMD"
}
up_new_data() { # the data folder of the new installation, with its list
    printf 'com.example.new\n' >"$PD_DATA_DIR/detach.list"
}
# after the restart it works
up_new_works() {
    up_start
    up_placed
    up_booted
    up_unlock
    up_settled || return 1
    up_new_data
    up_use list
    rc_is 0 && out_is com.example.new && up_there
}
up_phone
up_termux
up_install
check "module installed, not restarted yet: a command used too early stays in Termux" up_new_stays
check "module installed and restarted: the command in Termux works" up_new_works

# a root manager with its modules in an image (KernelSU before 3.0): nothing of
# a first installation is in modules or modules_update until the restart
up_phone
up_termux
up_unpack
mv "$C/adb/modules_update/play-detach" "$C/in-image"
check "module installed, not restarted yet and in no folder of the root manager: a command used too early stays in Termux" up_new_stays
mv "$C/in-image" "$C/adb/modules_update/play-detach"
check "module installed and restarted, in no folder before: the command in Termux works" up_new_works

up_module
up_start
up_remove
up_booted
up_looks
up_install
up_new_data
up_unlock
up_settled
check "module removed and installed again before the unlock: the command in Termux stays" up_new_stays
check "module removed and installed again before the unlock: the new list stays" list_is com.example.new
check "module removed and installed again before the unlock: the command works after the restart" up_new_works

# the storage opens and the module is installed again between two looks of
# whatever uninstall.sh left running
up_module
up_start
up_remove
up_booted
up_looks
up_hold
up_unlock
up_install
up_new_data
rm -f "$C/ticks.hold"
up_settled
check "module installed again in the moment of the unlock: the command in Termux and the new list stay" \
    all up_new_stays 'list_is com.example.new'
check "module installed again in the moment of the unlock: the command works after the restart" up_new_works

# the same while the root manager has the new module only in modules_update
up_module
up_start
up_remove
up_booted
up_looks
up_hold
up_unlock
up_unpack
rm -f "$C/ticks.hold"
up_settled
up_marked
check "module installed again in the moment of the unlock, the root manager not done with it: the command in Termux stays" up_new_stays

# --- the command in Termux while the module is there ---

# up_answers <status>: the module's command prints its arguments, one a line,
# an error, and ends with that status
up_answers() {
    printf '#!/bin/sh\nfor a in "$@"; do printf "[%%s]\\n" "$a"; done\necho "Error: a test" >&2\nexit %s\n' "$1" \
        >"$C/adb/modules/play-detach/play-detach"
    "$REAL_CHMOD" 755 "$C/adb/modules/play-detach/play-detach"
}
up_passes() {
    for up_s in 0 1 2 13 126 127 255; do
        up_answers "$up_s"
        up_use backup "$@"
        rc_is "$up_s" && err_has "Error: a test" && [ "$(sed -n 1p "$C/out")" = "[backup]" ] &&
            [ "$(wc -l <"$C/out")" = $(($# + 1)) ] && up_there || { echo "     status $up_s: exit $rc"; return 1; }
    done
}
up_module
check "Termux command: its caller sees the exit status, the output and the error of the module's command, whatever they are" \
    up_passes "/sdcard/My list.txt" "it's" '$HOME;*' ''
up_module
for e in "refused=13" "none=1"; do
    echo "${e%%=*}" >"$C/su.no"
    up_use list
    check "Termux command, su ${e%%=*}: its message and its status, the command stays" \
        all "rc_is ${e#*=}" 'cat "$C/out" "$C/err" | grep -q -e "^Permission denied" -e "^No su program found"' up_there
done
rm -f "$C/su.no"
up_use list
check "Termux command after a refused su: works again" all 'rc_is 0' 'out_is "$AB2"' up_there

# the command as the first version wrote it, with the module of now
up_first
up_use add com.example.c com.example.d
check "Termux command of the first version: its arguments arrive, the apps are on the list" all 'rc_is 0' 'list_is "$AB2
com.example.c
com.example.d"'
up_use import
check "Termux command of the first version: exit status and error arrive" all 'rc_is 1' 'err_has "Error: use: import <file>"' up_there

up_kill
"$REAL_CHMOD" 700 "$C/adb"
rm -rf "${UP_ROOT:?}"

# ---------------------------------------------------------------------------
# The status when the list has a time in the future: it was changed while the
# clock was ahead, then the clock was set right. What the status says of other
# things stays, and a second or two between two clocks is no such time: that is
# a list that was just changed.
# ---------------------------------------------------------------------------

# fl_report <seconds from now> [<step> | -]: the module reported from a start
# then, with that self-check (-: none saved yet)
fl_report() {
    at=$(($(date +%s) + $1))
    echo "loaded=$at packages=1" >"$PD_DATA_DIR/status"
    if [ "$2" = - ]; then "$REAL_RM" -f "$PD_DATA_DIR/hook"; else echo "hook=${2:-ok} api=36 at=$at" >"$PD_DATA_DIR/hook"; fi
}
fl_listed() { touch -d "@$(($(date +%s) + $1))" "$PD_DATA_DIR/detach.list"; } # fl_listed <seconds from now>
# fl_phone <time of the list> [<time of the report> [<step> | -]], in seconds from now
fl_phone() {
    fresh
    mkdir -p "$C/noproc"
    echo com.example.app >"$PD_DATA_DIR/detach.list"
    fl_listed "$1"
    [ -z "$2" ] || fl_report "$2" "$3"
}
fl_loaded() { grep -qx not_loaded=0 "$C/out"; }
FL_CHANGED="The list changed, it applies when the Play Store opens."
sleep 60 & # plays the running Play Store
bo_store=$!

# a normal change, also with a clock that is a little behind that of the file
for s in 0 1 2; do
    fl_phone "$s" -60
    check "status, the list changed after the last report, its time $s s ahead: it applies when the Play Store opens" \
        eval 'bo_says "$FL_CHANGED" && fl_loaded'
done
check "status, the list changed a moment ago, the Play Store that runs is from before that: no alarm" \
    eval 'fl_listed 2 && bo_running "$FL_CHANGED" && fl_loaded'
fl_phone 3600 -60
pd add com.example.two
check "status, a list with a time ahead is changed again: it applies when the Play Store opens" bo_says "$FL_CHANGED"
fl_report 0
check "status, a list with a time ahead was changed again, then the Play Store started: active" bo_says "$BO_ACTIVE"

# the clock was set right after the Play Store started: both times are ahead
fl_phone 3600 3660
check "status, the list and a later report have times ahead: active" eval 'bo_says "$BO_ACTIVE" && bo_running "$BO_ACTIVE" && fl_loaded'
fl_phone 3600
at=$(stat -c %Y "$PD_DATA_DIR/detach.list")
echo "loaded=$at packages=1" >"$PD_DATA_DIR/status"
echo "hook=ok api=36 at=$at" >"$PD_DATA_DIR/hook"
check "status, the list and a report of the same second have times ahead: active" bo_says "$BO_ACTIVE"
fl_phone 3660 3600
check "status, the list changed after the report, both times ahead: it applies when the Play Store opens" bo_says "$FL_CHANGED"

# what comes before the list stays first
fl_phone 3600
check "status, the list has a time ahead, the Play Store never started: not loaded yet" bo_says "The Play Store has not loaded the list yet."
bo_boot
fl_phone 3600 $((boot - $(date +%s) - 3600))
check "status, the list has a time ahead, the last report is from before the boot: the list is not in force yet" bo_waits
fl_phone 3600 0 plt
check "status, the list has a time ahead, the start failed: the failed step" \
    bo_says "Problem: the module could not start in the Play Store (step: plt)."
fl_phone 3600 0 reverted
check "status, the list has a time ahead, the hook was undone: that is said" \
    bo_says "Problem: your Zygisk undid the module's hook in the Play Store. Update ReZygisk or use Zygisk Next."
fl_phone 3600 -60
echo "code=84021 name=44.1 changed=$(date +%s)" >"$PD_DATA_DIR/store"
check "status, the list has a time ahead, the Play Store was updated since its start: that is said" \
    bo_says "The Play Store was updated, the module is checked when it opens."
fl_phone 3600 -3600
: >"$PD_DATA_DIR/detach.list"
fl_listed 3600
check "status, the list is empty and has a time ahead, the Play Store runs without the module: no app is detached" \
    bo_running "No app is detached."

fl_phone 2592000 0
fl_file() { stat -c '%i %Y %s %a' "$PD_DATA_DIR/detach.list"; }
fl_before=$(fl_file)
fl_keys() {
    for k in "loaded=$at" loaded_packages=1 detached=1 hook=ok api=36 store_changed=0 autodetach=off store_started=0 not_loaded=0; do
        grep -qx "$k" "$C/out" || { echo "     no $k"; return 1; }
    done
    for k in list_changed store_version store_uid apps_changed history_changed boot zygisk; do
        grep -q "^$k=" "$C/out" || { echo "     no $k"; return 1; }
    done
}
pd status
check "status, the list has a time ahead: every value is there" fl_keys
check "status, the list has a time ahead: the list file stays as it is" [ "$(fl_file)" = "$fl_before" ]
PD_PROC=$C/noproc pd check
check "check, the list has a time ahead: no notification, the list file stays as it is" \
    eval '[ "$(bo_notes)" = 0 ] && [ "$(fl_file)" = "$fl_before" ]'
kill "$bo_store"
wait "$bo_store" 2>/dev/null

# ---------------------------------------------------------------------------
# The background watcher while the module is switched off in the root manager
# (file disable) and after it is switched on again without a reboot: an app
# installed meanwhile is looked for soon, not at the next hourly scan. While it
# is off nothing is done and the phone is not woken all the time.
# The real service.sh runs on a clock that goes 20 times as fast: its
# /proc/uptime is a file here, and read -t and sleep take a 20th of their time.
# All times below are seconds of that clock. /data/app is a folder of the case.
# inotifyd is a stand-in: it prints an event as busybox and toybox do, for the
# folders and events it was asked for; what happens is told to it by sw_event.
# Each watcher has its own folder, and all of them run at the same time.
# ---------------------------------------------------------------------------

SW=$WORK/switched
mkdir -p "$SW/bin"
: >"$SW/ticks"
sw_ticks() {
    read -r sw_up _ </proc/uptime
    sw_from=${sw_up%.*}${sw_up#*.}
    while [ -e "$SW/ticks" ]; do
        read -r sw_up _ </proc/uptime
        echo "$((100000 + (${sw_up%.*}${sw_up#*.} - sw_from) / 5)).00 1.00" >"$SW/uptime.new"
        "$REAL_MV" -f "$SW/uptime.new" "$SW/uptime"
        sleep 0.05
    done
}
cat >"$SW/fast" <<'EOF2'
read() {
    fast_p=
    for fast_a; do
        shift
        case "$fast_p" in -*t)
            echo "$fast_a" >>"$PD_TEST_WATCH/sleeps"
            fast_c=$((fast_a * 5))
            fast_a=$((fast_c / 100)).$((fast_c / 10 % 10))$((fast_c % 10))
            ;;
        esac
        fast_p=$fast_a
        set -- "$@" "$fast_a"
    done
    command read "$@"
}
sleep() {
    echo "$1" >>"$PD_TEST_WATCH/sleeps"
    fast_c=$(($1 * 5))
    command sleep "$((fast_c / 100)).$((fast_c / 10 % 10))$((fast_c % 10))"
}
EOF2
# inotifyd - <file>[:<events>]...: ends when one of the files is not there, or
# when the case tells it to
cat >"$SW/bin/busybox" <<'EOF2'
#!/bin/sh
W=$PD_TEST_WATCH
[ ! -e "$W/no-inotifyd" ] || exit 1
[ "$1" != --list ] || { echo inotifyd; exit 0; }
[ "$1 $2" = "inotifyd -" ] && [ $# -gt 2 ] || exit 1
shift 2
for a; do
    [ -e "${a%%:*}" ] || { echo "inotifyd: add watch (${a%%:*}) failed: No such file or directory" >&2; exit 1; }
done
exec 4<"$W/events"
while read -r e d n <&4; do :; done
echo >>"$W/watching"
while [ -d "$W" ]; do
    while read -r e d n <&4; do
        for a; do
            [ "${a%%:*}" = "$d" ] || continue
            case "$a" in *:*) case "${a#*:}" in *"$e"*) ;; *) continue ;; esac ;; esac
            if [ -n "$n" ]; then printf '%s\t%s\t%s\n' "$e" "$d" "$n"; else printf '%s\t%s\n' "$e" "$d"; fi
        done
    done
    [ ! -e "$W/inotifyd-ends" ] || { rm -f "$W/inotifyd-ends"; exit 0; }
    sleep 0.1
done
EOF2
printf '#!/bin/sh\nexit 1\n' >"$SW/bin/toybox"
# play-detach: each call with its time; the check saves its result
cat >"$SW/cli" <<EOF2
#!/bin/sh
read -r t _ <"$SW/uptime"
echo "\${t%.*} \$1" >>"\$PD_TEST_WATCH/calls"
[ "\$1" != check ] || { read -r l _ <"\$PD_DATA_DIR/status"; echo "hook=ok api=36 at=\${l#loaded=}" >"\$PD_DATA_DIR/hook"; } 2>/dev/null
exit 0
EOF2
"$REAL_CHMOD" 755 "$SW/bin/busybox" "$SW/bin/toybox" "$SW/cli"

sw_event() { echo "$1 $2 $3" >>"$W/events"; } # sw_event <event> <folder> [<name>]
sw_now() { read -r t _ <"$SW/uptime"; t=${t%.*}; }
# sw_until <seconds> <command...>: until it is true, that long at most
sw_until() {
    sw_now
    sw_end=$((t + $1))
    shift
    until "$@"; do
        sw_now
        [ "$t" -lt "$sw_end" ] || return 1
        sleep 0.1
    done
}
sw_pause() { sw_until "$1" false; :; }
sw_lines() { [ -f "$W/$1" ] && wc -l <"$W/$1" || echo 0; }
sw_count() { grep -c " $1\$" "$W/calls"; }          # sw_count scan | check
sw_more() { [ "$(sw_count "$1")" -gt "$2" ]; }      # sw_more scan <than so many>
sw_calls() { sed 's/.* //' "$W/calls" | tr '\n' ' '; }
sw_start() { # the watcher starts, and inotifyd watches
    mkdir -p "$W/mod" "$W/data" "$W/app"
    : >"$W/events"
    : >"$W/calls"
    { cat "$SW/fast"; sed -e "s#/proc/uptime#$SW/uptime#g" -e "s#/data/app#$W/app#g" "$ROOT/module/service.sh"; } >"$W/mod/service.sh"
    cp "$SW/cli" "$W/mod/play-detach"
    PATH="$SW/bin:$STUBS:$PATH" PD_DATA_DIR=$W/data PD_TEST_WATCH=$W "$SH" "$W/mod/service.sh" </dev/null >/dev/null 2>&1
    [ -e "$W/no-inotifyd" ] || sw_until 60 [ -e "$W/watching" ]
}
sw_off() { : >"$W/mod/${1:-disable}"; for e in n r w; do sw_event $e "$W/mod" "${1:-disable}"; done; }
sw_on() { "$REAL_RM" "$W/mod/disable"; sw_event d "$W/mod" disable; }
sw_install() { mkdir "$W/app/$1"; sw_event n "$W/app" "$1"; }
sw_store_starts() { # the module writes its status file
    echo "loaded=$1 packages=1" >"$W/data/status.new"
    "$REAL_MV" "$W/data/status.new" "$W/data/status"
    sw_event y "$W/data" status
}
sw_scanned() { # the watcher works: an app was installed, the scan ran
    sw_install first
    sw_until 60 sw_more scan 0
}
sw_is() { # sw_is <name> <command...>: one row of the results
    name=$1
    shift
    if "$@"; then echo "ok $name"; else echo "no $name"; fi
}
# after the module is switched on: a scan within about a minute
sw_soon() {
    n=$(sw_count scan)
    sw_on
    sw_until 120 sw_more scan "$n"
}

sw_case_app() {
    sw_scanned && sw_off && sw_pause 5
    sw_install second
    sw_pause 10
    sw_is "watcher, an app installed while the module is switched off: a scan soon after it is switched on again" sw_soon
}
sw_case_moment() {
    sw_scanned
    sw_install second
    sw_off
    sw_pause 10
    sw_is "watcher, an app installed in the moment the module is switched off: a scan soon after it is switched on again" sw_soon
}
sw_case_early() {
    sw_off
    sw_install first
    sw_pause 10
    sw_is "watcher, the module switched off before the first scan and an app installed: a scan soon after it is switched on again" sw_soon
}
sw_case_twice() {
    sw_scanned && sw_off && sw_pause 5
    sw_install second
    sw_pause 10
    sw_on
    sw_off
    sw_pause 10
    sw_is "watcher, the module switched on, off and on again after an app was installed: a scan soon after that" sw_soon
}
sw_restarted() { [ "$(sw_lines watching)" -ge 2 ]; }
sw_case_ended() {
    : >"$W/inotifyd-ends"
    sw_is "watcher, inotifyd ended: it is started again, and a scan runs" eval 'sw_until 120 sw_restarted && sw_until 60 sw_more scan 0'
    sw_off
    sw_pause 5
    sw_install second
    sw_pause 10
    sw_is "watcher, inotifyd was started again, then an app installed while the module is switched off: a scan soon after it is switched on" sw_soon
}
sw_sleeps_long() { [ "$(tail -n 1 "$W/sleeps")" -ge 600 ]; }
sw_case_on() {
    sw_now
    began=$t
    sw_until 100 sw_more scan 1
    first=$(sed -n '1s/ .*//p' "$W/calls")
    sw_is "watcher, a normal start: a scan and a check after half a minute, one more scan after that" \
        eval '[ "$(sw_calls)" = "scan check scan " ] && [ $((first - began)) -ge 25 ]'
    sw_until 40 sw_sleeps_long
    woken=$(sw_lines sleeps)
    sw_pause 80
    sw_is "watcher, nothing was switched and nothing happened: no more scans" [ "$(sw_calls)" = "scan check scan " ]
    sw_is "watcher, nothing was switched and nothing happened: it sleeps on" [ "$(sw_lines sleeps)" = "$woken" ]
    sw_install second
    sw_until 60 sw_more scan 3
    sw_is "watcher, an app installed: a scan and one more" [ "$(sw_calls)" = "scan check scan scan scan " ]
}
# without the pipe of the events: each event gives it a new time
sw_data() { ls -l "$W/data" | grep -v 'events\.fifo$'; cat "$W/data/status"; }
sw_case_off() {
    sw_scanned && sw_until 200 sw_more check 0 && sw_off && sw_pause 20
    n=$(sw_lines calls)
    sw_install second
    sw_store_starts 1700000000
    before=$(sw_data)
    sw_pause 15
    woken=$(sw_lines sleeps)
    sw_pause 100
    woken=$(($(sw_lines sleeps) - woken))
    sw_is "watcher, the module is switched off: an installed app and a start of the Play Store run nothing" [ "$(sw_lines calls)" = "$n" ]
    sw_is "watcher, the module is switched off: nothing is written to its data" [ "$(sw_data)" = "$before" ]
    sw_is "watcher, the module is switched off: it does not wake up every few seconds" [ "$woken" -le 10 ]
    n=$(sw_count scan)
    sw_on
    sw_install third
    sw_is "watcher, an app installed in the moment the module is switched on: a scan soon" sw_until 200 sw_more scan "$n"
    n=$(sw_count check)
    sw_store_starts 1700000100
    sw_is "watcher, the Play Store starts after the module was switched on again: the self-check runs" sw_until 200 sw_more check "$n"
}
sw_case_remove() {
    sw_scanned && sw_off remove && sw_pause 5
    n=$(sw_lines calls)
    sw_install second
    sw_store_starts 1700000000
    sw_pause 40
    sw_is "watcher, the module is marked for removal: nothing runs" [ "$(sw_lines calls)" = "$n" ]
    have pgrep || { echo "skip watcher, the module is removed: it ends (no pgrep)"; return; }
    "$REAL_RM" -rf "$W/mod"
    sw_event D "$W/mod"
    sw_event n "$W/app" third
    sw_is "watcher, the module is removed: it ends" sw_until 60 not pgrep -f "$W/mod/service.sh"
}
sw_case_poll() {
    sw_until 100 sw_more scan 1
    sw_pause 40
    sw_is "watcher without inotifyd, nothing was switched: a scan and one more, no others" [ "$(sw_calls)" = "scan scan " ]
    sw_off
    sw_pause 6
    sw_install second
    sw_store_starts 1700000000
    sw_pause 20
    sw_is "watcher without inotifyd, the module is switched off: nothing runs" [ "$(sw_calls)" = "scan scan " ]
    sw_is "watcher without inotifyd, an app installed while the module is switched off: a scan soon after it is switched on again" sw_soon
    sw_is "watcher without inotifyd, the Play Store started while the module is switched off: the self-check runs after it is switched on" \
        sw_until 60 sw_more check 0
}

sw_ticks &
sw_ticker=$!
i=0
until [ -e "$SW/uptime" ] || [ $i -ge 100 ]; do sleep 0.1; i=$((i + 1)); done
sw_run= sw_pids=
"$SH" -c 'read -t 0.1 x </dev/null' 2>/dev/null
if [ $? -le 1 ]; then
    sw_run="app moment early twice ended on off remove"
else
    skipped "watcher switched off and on ($SH has no read -t for a part of a second)"
fi
for c in $sw_run poll; do
    mkdir "$SW/$c"
    [ "$c" != poll ] || : >"$SW/$c/no-inotifyd"
    (
        W=$SW/$c
        sw_start
        "sw_case_$c"
        "$REAL_RM" -rf "$W/mod"
        [ ! -e "$W/events" ] || sw_event n "$W/app" last
    ) >"$SW/$c.rows" 2>"$SW/$c.err" &
    sw_pids="$sw_pids $!"
done
for c in $sw_pids; do wait "$c"; done
for c in $sw_run poll; do
    [ -s "$SW/$c.rows" ] || no "watcher switched off and on: the case $c gave no result"
    while read -r r n; do
        case "$r" in ok) ok "$n" ;; no) no "$n" ;; skip) skipped "$n" ;; esac
    done <"$SW/$c.rows"
done
if have pkill; then pkill -f "$SW/.*/mod/service.sh" 2>/dev/null; fi
rm -f "$SW/ticks"
wait "$sw_ticker"

# ---------------------------------------------------------------------------
# Root clears away its staging folder in shared storage: the one a backup is made
# in (.play-detach-backup.<pid>) when the backup fails or is stopped, the one of
# the installer (.play-detach-folder.<pid>) always. Another app can rename that
# folder and put one of its own, or a link, at the name: that stays with all it
# holds. Nobody meddled: nothing is left behind.
# The mv here stands for both, the other app and a move that fails. Called inside
# a staging folder it does what the files in $C/st ask for:
#   app       this folder is put at the name of the staging folder
#   appears   this folder is put at the name the installer moves its folder to
#   h.wait    it waits until that file is gone (kill_at)
#   fails     it ends with status 1 and moves nothing
# The rm and rmdir here: when root starts to clear the staging folder, a link to
# the folder $C/st/behind is put at its name.
# ---------------------------------------------------------------------------

ST=$STUBS/stage
mkdir -p "$ST"
cat >"$ST/mv" <<EOF
#!/bin/sh
S=\$PD_TEST_STAGE
at=\$(pwd -P)
case "\${at##*/}" in .play-detach-backup.* | .play-detach-folder.*) ;; *) exec $REAL_MV "\$@" ;; esac
echo "\$at" >"\$S/at"
if [ -e "\$S/app" ]; then $REAL_MV "\$at" "\$S/root" && $REAL_MV "\$S/app" "\$at" || exit 1; fi
[ ! -e "\$S/appears" ] || $REAL_MV "\$S/appears" "\$PD_STORAGE/Play-Detach"
$(hold | sed 's/\$1/$S\/h/g')
[ ! -e "\$S/fails" ] || exit 1
exec $REAL_MV "\$@"
EOF
for c in rm rmdir; do
    real=$REAL_RM
    [ "$c" = rm ] || real=$REAL_RMDIR
    cat >"$ST/$c" <<EOF
#!/bin/sh
S=\$PD_TEST_STAGE
if [ -e "\$S/behind" ] && [ -e "\$S/at" ] && [ ! -e "\$S/linked" ]; then
    read -r at <"\$S/at"
    for a; do case "\$a" in "\$at" | "\$at"/* | backup | ./backup)
        $REAL_MV "\$at" "\$S/root" && ln -s "\$S/behind" "\$at" && : >"\$S/linked"
        break ;; esac; done
fi
exec $real "\$@"
EOF
done
printf '#!/bin/sh\n[ "$1" != 664 ] || [ ! -e "$PD_TEST_STAGE/nochmod" ] || exit 1\nexec %s "$@"\n' "$REAL_CHMOD" >"$ST/chmod"
printf '#!/bin/sh\necho "$*" >>"$PD_TEST_STAGE/chown.log"\nexec %s "$@"\n' "$(command -v chown)" >"$ST/chown"
"$REAL_CHMOD" 755 "$ST"/*

st_all() { (cd "$1" 2>/dev/null && find . -exec stat -c '%n %i %a %s' {} + | sort); } # st_all <folder>: all it holds
# st_folder <app | appears | behind>: a folder of another app, with files,
# folders and a Play-Detach; the one behind the link also has a file with the name
# of root's own (app: only the owner tells that one from root's, see below)
st_folder() {
    mkdir -p "$C/st/$1/sub" "$C/st/$1/Play-Detach"
    for f in notes.txt sub/deep.txt Play-Detach/play-detach-backup.txt; do echo "$1" >"$C/st/$1/$f"; done
    [ "$1" != behind ] || echo "$1" >"$C/st/$1/backup"
    "$REAL_CHMOD" 750 "$C/st/$1"
    st_before=$(st_all "$C/st/$1")
}
# st_phone [<what is in $C/st>...]: a phone with an app on the list and an older backup
st_phone() {
    fresh
    mkdir "$C/st"
    echo com.example.a >"$PD_DATA_DIR/detach.list"
    B=$PD_STORAGE/Play-Detach/play-detach-backup.txt
    echo "# an older backup" >"$B"
    for f; do case "$f" in app | appears | behind) st_folder "$f" ;; *) : >"$C/st/$f" ;; esac; done
}
st_backup() {
    PATH="$ST:$STUBS:$PATH" PD_BB=1 PD_TEST_STAGE=$C/st "$SH" "$ROOT/module/play-detach" backup >"$C/out" 2>"$C/err"
    rc=$?
}
# the same, ended by TERM while it moves the backup out of the staging folder
st_stopped() {
    : >"$C/st/h.wait"
    PATH="$ST:$STUBS:$PATH" PD_BB=1 PD_TEST_STAGE=$C/st "$SH" "$ROOT/module/play-detach" backup >"$C/out" 2>"$C/err" &
    echo $! >"$C/pid"
    kill_at "$C/st/h" TERM "$C/pid"
    st_killer=$!
    wait "$(cat "$C/pid")"
    rc=$?
    wait "$st_killer"
}
# the installer, without a folder Play-Detach yet; no app on the list: it makes no backup
st_install() {
    "$REAL_RM" -rf "$PD_STORAGE/Play-Detach"
    : >"$PD_DATA_DIR/detach.list"
    (
        STUBS=$ST:$STUBS PD_TEST_STAGE=$C/st
        export PD_TEST_STAGE
        install_module
    )
}
st_installed() { ! grep -q ABORT "$C/install.log" && grep -q 'Manage apps from' "$C/install.log"; }
st_made() { grep -qxF -- "- Backup folder created: Play-Detach" "$C/install.log"; }
# st_kept <folder>: it is there with all it held
st_kept() {
    [ -s "$C/st/at" ] || { echo "     nothing was moved out of a staging folder"; return 1; }
    [ "$(st_all "$1")" = "$st_before" ] || { echo "     left of it: $(st_all "$1" | cut -d ' ' -f 1 | tr '\n' ' ')"; return 1; }
}
# the folder put in by the other app is still at that name
st_app_kept() { [ ! -e "$C/st/app" ] && st_kept "$(cat "$C/st/at")"; }
st_older() { [ "$(cat "$B")" = "# an older backup" ]; }
st_only() { [ "$(ls -A "$1")" = "$2" ] || { echo "     there now: $(ls -A "$1" | tr '\n' ' ')"; return 1; }; } # st_only <folder> <all its names>
st_alone() { st_only "$PD_STORAGE/Play-Detach" play-detach-backup.txt; }

st_phone app fails
st_backup
check "backup fails, its staging folder was swapped for a folder of another app: that one stays with all it holds" \
    all '[ "$rc" = 1 ]' 'err_has "Error: cannot write $B"' st_older st_app_kept
st_phone app fails
st_stopped
check "backup ended by TERM, its staging folder was swapped for a folder of another app: that one stays with all it holds" \
    all '[ "$rc" = 1 ]' st_older st_app_kept
st_phone app
st_install
check "install, its staging folder was swapped for a folder of another app: that one stays with all it holds" all st_installed st_made st_app_kept
st_phone app fails
st_install
check "install, Play-Detach cannot be moved into place and the staging folder was swapped: the other app's folder stays with all it holds" \
    all st_installed st_app_kept
# an empty folder in it is the other app's too
st_phone app
"$REAL_RM" -f "$C/st/app/Play-Detach/play-detach-backup.txt"
st_before=$(st_all "$C/st/app")
st_install
check "install, its staging folder was swapped for one that holds an empty folder Play-Detach: that one stays too" all st_installed st_app_kept
# The owner tells that folder from root's own, as on a phone: not even a file with
# the name of root's one is removed (root only, where chown works, as in run.sh)
st_phone app fails
echo app >"$C/st/app/backup"
if [ "$(id -u)" = 0 ] && chown -R 1234 "$C/st/app" 2>/dev/null && [ "$(stat -c %u "$C/st/app")" = 1234 ]; then
    st_before=$(st_all "$C/st/app")
    st_backup
    check "backup fails, a folder of another owner in place of its staging folder: its file named backup stays too" all '[ "$rc" = 1 ]' st_app_kept
else
    skipped "backup fails, a folder of another owner in place of its staging folder (needs root and a working chown)"
fi

# what stays as it is
st_phone app
st_backup
check "backup, its staging folder was swapped after the file was made: saved, exit 0, the other app's folder stays" \
    all '[ "$rc" = 0 ]' 'out_has "Saved 1 package(s) to $B"' 'grep -qx com.example.a "$B"' st_app_kept
# the owner: the chown here logs what it is asked for (as root the folder has another owner)
st_phone
chown 1234:1234 "$PD_STORAGE/Play-Detach" 2>/dev/null
st_owner=$(stat -c %u:%g "$PD_STORAGE/Play-Detach")
"$REAL_RM" -f "$B"
st_backup
check "backup: it gets the owner and group of its folder and mode 664" \
    all '[ "$rc" = 0 ]' 'grep -q "^$st_owner " "$C/st/chown.log"' '[ "$(stat -c "%u:%g %a" "$B")" = "$st_owner 664" ]' st_alone
for e in "its mode cannot be set=nochmod" "it cannot be moved into place=fails"; do
    st_phone "${e#*=}"
    st_backup
    check "backup, ${e%=*}: exit 1, the message, the older backup stays, nothing is left behind" \
        all '[ "$rc" = 1 ]' '[ ! -s "$C/out" ]' '[ "$(cat "$C/err")" = "Error: cannot write $B" ]' st_older st_alone
done
st_phone fails
st_stopped
check "backup ended by TERM with its file still in the staging folder: exit 1, the older backup stays, nothing is left behind" \
    all '[ -e "$C/st/h.reached" ]' '[ "$rc" = 1 ]' st_older st_alone
for how in backup stopped; do
    st_phone behind fails
    "st_$how"
    e=fails
    [ "$how" = backup ] || e="ended by TERM"
    check "backup $e, a link put at the name of its staging folder as root clears it: what is behind it stays" \
        all '[ "$rc" = 1 ]' '[ -e "$C/st/linked" ]' 'st_kept "$C/st/behind"'
done
st_phone fails
st_install
check "install, Play-Detach cannot be moved into place: the installer goes on, does not say it was made, nothing is left behind" \
    all st_installed 'not st_made' 'st_only "$PD_STORAGE" Download'
st_phone appears
st_install
check "install, a folder Play-Detach appeared meanwhile: it stays as it is, nothing else is left behind" \
    all st_installed 'not st_made' 'st_kept "$PD_STORAGE/Play-Detach"' 'st_only "$PD_STORAGE" "Download
Play-Detach"'

# ---------------------------------------------------------------------------
# build.sh: where the zip lands. OUT_DIR may be a relative path, seen from the
# folder the build was started in; an older zip stays until a new one can take
# its place; "Done" only when the zip is there. The real build.sh packs a copy
# of module/ with the real zip; ndk-build is a stand-in (-C and NDK_LIBS_OUT
# as the real one takes them, status 2 on an error, as make ends).
# ---------------------------------------------------------------------------

# bo_run <folder to start in> <OUT_DIR, or "default" for none> [folder of stand-ins]
bo_run() {
    (
        cd "$1" || exit 99
        if [ "$2" = default ]; then unset OUT_DIR; else OUT_DIR=$2 && export OUT_DIR; fi
        PATH=${3:+$3:}$PATH ANDROID_NDK_HOME=$BO/${BO_NDK:-ndk} bash "$BO_P/build.sh"
    ) </dev/null >"$C/out" 2>"$C/err"
    rc=$?
}
# removes the results of the row before, makes the folder to start in
bo_clean() {
    rm -rf "${BO:?}/start" "${BO_P:?}/dist" "${BO_P:?}/${BO_Z:?}" "${BO_P:?}/out/${BO_Z:?}"
    mkdir -p "$BO/start/sub"
}
# an older zip of the same version, which holds a file that is gone since
bo_older() { mkdir -p "$1" && cp "$BO/older.zip" "$1/$BO_Z"; }
bo_older_stays() { cmp -s "$BO/older.zip" "$1/$BO_Z"; }
bo_names() { ls -A "$1" 2>/dev/null | grep -vxF "$BO_Z"; }
# bo_new <folder>: the build passed and the folder has the new zip
bo_new() { [ "$rc" = 0 ] && cmp -s "$BO/ref/$BO_Z" "$1/$BO_Z"; }
# the build ended with an error and does not say "Done"
bo_failed() { [ "$rc" != 0 ] && ! grep -q "==> Done" "$C/out" "$C/err"; }
# bo_lands <folder to start in> <OUT_DIR> <folder that gets the zip>: builds;
# the new zip is there, and nothing else is new beside it
bo_lands() {
    bo_before=$(bo_names "$3")
    bo_run "$1" "$2"
    bo_new "$3" && [ "$(bo_names "$3")" = "$bo_before" ] ||
        { echo "     exit $rc, last line: $(tail -n 1 "$C/out")"; return 1; }
}
# bo_done_true <folder it was started in>: "Done" was not printed, or the zip it names is there
bo_done_true() {
    grep -q "==> Done" "$C/out" || return 0
    bo_named=$(sed -n 's/^==> Done: //p' "$C/out")
    (cd "$1" && [ -n "$bo_named" ] && cmp -s "$BO/ref/$BO_Z" "$bo_named")
}

# (tests/release.sh runs this suite in a copy whose build.sh is a stub: skipped there)
if ! grep -q 'ndk-build' "$ROOT/build.sh"; then
    skipped "build.sh OUT_DIR (build.sh is a stub here)"
elif have bash && have zip; then
    fresh
    BO=$C/build
    BO_P="$BO/my project"
    BO_NDK=
    BO_Z=play-detach-$(sed -n 's/^version=//p' "$ROOT/module/module.prop").zip
    mkdir -p "$BO_P" "$BO/ndk" "$BO/ndk-fails" "$BO/ndk-empty" "$BO/zip-full" "$BO/zip-killed" "$BO/zip-other"
    cp -R "$ROOT/module" "$ROOT/src" "$ROOT/build.sh" "$ROOT/LICENSE" "$BO_P/"
    [ ! -f "$ROOT/NOTICE" ] || cp "$ROOT/NOTICE" "$BO_P/"
    cat >"$BO/ndk/ndk-build" <<'STUB'
#!/bin/sh
o= d=.
while [ $# -gt 0 ]; do
    case "$1" in
        -C) d=$2; shift ;;
        NDK_LIBS_OUT=*) o=${1#NDK_LIBS_OUT=} ;;
    esac
    shift
done
cd "$d" || exit 2
mkdir -p "$o/arm64-v8a" && printf 'library\n' >"$o/arm64-v8a/libplay-detach.so"
STUB
    # one that fails although a library is there, and one that leaves none
    { cat "$BO/ndk/ndk-build"; echo 'echo "make: *** [obj/local/arm64-v8a/libplay-detach.so] Error 1" >&2; exit 2'; } >"$BO/ndk-fails/ndk-build"
    printf '#!/bin/sh\nexit 0\n' >"$BO/ndk-empty/ndk-build"
    # zip on a full disk (its texts go to stdout, it leaves no file), zip that is killed
    cat >"$BO/zip-full/zip" <<'STUB'
#!/bin/sh
cat >/dev/null
printf '\nzip I/O error: No space left on device\nzip error: Output file write failure (write error on zip file)\n'
exit 14
STUB
    printf '#!/bin/sh\ncat >/dev/null\nkill -9 $$\n' >"$BO/zip-killed/zip"
    chmod 755 "$BO"/ndk*/ndk-build "$BO/zip-full/zip" "$BO/zip-killed/zip"

    # the zip all others are compared with
    bo_run "$BO_P" "$BO/ref"
    check "build.sh, absolute OUT_DIR that is not there yet: made, holds the zip of this version and nothing else" \
        all 'rc_is 0' '[ "$(ls -A "$BO/ref")" = "$BO_Z" ]' 'zip -sf "$BO/ref/$BO_Z" | grep -q "^ *module.prop$"' \
        'zip -sf "$BO/ref/$BO_Z" | grep -q "^ *zygisk/arm64-v8a.so$"'
    check "build.sh, absolute OUT_DIR: the last line names the zip" \
        [ "$(tail -n 1 "$C/out")" = "==> Done: $BO/ref/$BO_Z" ]
    cp "$BO/ref/$BO_Z" "$BO/older.zip"
    echo gone >"$BO/gone.txt"
    (cd "$BO" && zip -qX older.zip gone.txt)

    # --- a relative OUT_DIR ---

    bo_clean
    bo_older "$BO_P"
    check "build.sh, OUT_DIR=. in the project: the new zip takes the place of the older one there" bo_lands "$BO_P" . "$BO_P"
    check "build.sh, OUT_DIR=. in the project: Done only with the zip it names" bo_done_true "$BO_P"
    bo_clean
    bo_older "$BO_P/dist"
    check "build.sh, relative OUT_DIR with an older zip: the new one takes its place" bo_lands "$BO_P" dist "$BO_P/dist"
    bo_clean
    check "build.sh, relative OUT_DIR that is not there yet: made, holds the zip and nothing else" bo_lands "$BO_P" dist "$BO_P/dist"
    bo_clean
    check "build.sh, OUT_DIR=out in the project: the zip is there" bo_lands "$BO_P" out "$BO_P/out"
    bo_clean
    check "build.sh, relative OUT_DIR, started in another folder: the zip is in that folder, not in the project" \
        all 'bo_lands "$BO/start" dist "$BO/start/dist"' '[ ! -e "$BO_P/dist" ]'
    bo_clean
    check "build.sh, OUT_DIR=., started in another folder: the zip is in that folder" bo_lands "$BO/start" . "$BO/start"
    bo_clean
    check "build.sh, OUT_DIR=..: the zip is in the folder above the one it was started in" bo_lands "$BO/start/sub" .. "$BO/start"
    check "build.sh, OUT_DIR=..: Done only with the zip it names" bo_done_true "$BO/start/sub"
    bo_clean
    check "build.sh, relative OUT_DIR of two new folders, with spaces and a slash at its end: the zip is there" \
        bo_lands "$BO/start/sub" "../my builds/of today/" "$BO/start/my builds/of today"

    # --- an older zip when the build fails while it packs ---

    for bo_how in "full:the disk is full" "killed:zip is killed"; do
        bo_clean
        bo_older "$BO/start/abs"
        bo_run "$BO_P" "$BO/start/abs" "$BO/zip-${bo_how%%:*}"
        check "build.sh, ${bo_how#*:}: ends with an error, no Done" bo_failed
        check "build.sh, ${bo_how#*:}: the older zip stays" bo_older_stays "$BO/start/abs"
    done
    bo_clean
    bo_older "$BO_P/out"
    bo_run "$BO_P" default "$BO/zip-full"
    check "build.sh without OUT_DIR, the disk is full: the older zip stays" all bo_failed 'bo_older_stays "$BO_P/out"'
    bo_clean
    bo_older "$BO/start/dist"
    bo_run "$BO/start" dist "$BO/zip-full"
    check "build.sh, relative OUT_DIR, the disk is full: the older zip stays" all bo_failed 'bo_older_stays "$BO/start/dist"'
    bo_clean
    bo_run "$BO_P" "$BO/start/abs" "$BO/zip-full"
    check "build.sh, the disk is full, no older zip: ends with an error, nothing in OUT_DIR" \
        all bo_failed '[ -z "$(ls -A "$BO/start/abs" 2>/dev/null)" ]'

    # --- what stays as it is ---

    for bo_dir in default ""; do
        bo_clean
        bo_older "$BO_P/out"
        bo_run "$BO/start" "$bo_dir"
        check "build.sh, OUT_DIR ${bo_dir:-empty}, started in another folder: the new zip in out of the project, nothing in that folder" \
            all 'bo_new "$BO_P/out"' '[ "$(ls -A "$BO/start")" = sub ]'
    done
    bo_clean
    bo_older "$BO/start/my builds"
    echo other >"$BO/start/my builds/play-detach-v0.1.zip"
    echo note >"$BO/start/my builds/note.txt"
    check "build.sh, absolute OUT_DIR with a space and an older zip: nothing of the older one in the new one" \
        bo_lands "$BO/start" "$BO/start/my builds/" "$BO/start/my builds"
    check "build.sh, absolute OUT_DIR: the zip of another version and other files there stay" \
        all '[ "$(cat "$BO/start/my builds/play-detach-v0.1.zip")" = other ]' '[ "$(cat "$BO/start/my builds/note.txt")" = note ]'
    bo_clean
    bo_older "$BO/start/abs"
    chmod 444 "$BO/start/abs/$BO_Z"
    check "build.sh, a write-protected older zip: the new one takes its place" bo_lands "$BO_P" "$BO/start/abs" "$BO/start/abs"
    bo_clean
    mkdir "$BO/start/abs"
    echo kept >"$BO/start/kept"
    ln -s ../kept "$BO/start/abs/$BO_Z"
    check "build.sh, a link at the name of the zip: replaced by the zip, the file it points to stays" \
        all 'bo_lands "$BO_P" "$BO/start/abs" "$BO/start/abs"' '[ ! -L "$BO/start/abs/$BO_Z" ]' '[ "$(cat "$BO/start/kept")" = kept ]'
    for bo_mask in 022:644 077:600; do
        bo_clean
        bo_umask=$(umask)
        umask "${bo_mask%:*}"
        bo_run "$BO_P" "$BO/start/abs"
        umask "$bo_umask"
        check "build.sh, umask ${bo_mask%:*}: the zip has mode ${bo_mask#*:}" \
            all 'bo_new "$BO/start/abs"' '[ "$(stat -c %a "$BO/start/abs/$BO_Z")" = "${bo_mask#*:}" ]'
    done
    # what a build that was cut off left in out, a zip in the staging folder too
    bo_clean
    mkdir -p "$BO_P/out/stage/zygisk" "$BO_P/out/build/libs/arm64-v8a"
    cp "$BO/older.zip" "$BO_P/out/stage/$BO_Z"
    echo old >"$BO_P/out/stage/zygisk/old.so"
    echo old >"$BO_P/out/build/libs/arm64-v8a/libplay-detach.so"
    check "build.sh after a build that was cut off: nothing of it in the zip" bo_lands "$BO_P" "$BO/start/abs" "$BO/start/abs"
    # another copy, of another version, builds into the same folder while this one packs
    cp -R "$BO_P" "$BO/other"
    sed 's/^version=.*/version=v0.2/' "$BO_P/module/module.prop" >"$BO/other/module/module.prop"
    {
        echo '#!/bin/sh'
        echo "PATH=\${PATH#*:} bash \"$BO/other/build.sh\" </dev/null >\"$C/other.log\" 2>&1 || echo failed >\"$C/other.failed\""
        echo "exec \"$(command -v zip)\" \"\$@\""
    } >"$BO/zip-other/zip"
    chmod 755 "$BO/zip-other/zip"
    bo_clean
    bo_run "$BO_P" "$BO/start/abs" "$BO/zip-other"
    check "build.sh, two copies build into one folder at the same time: both zips and nothing else there" \
        all 'bo_new "$BO/start/abs"' '[ ! -e "$C/other.failed" ]' '[ "$(bo_names "$BO/start/abs")" = play-detach-v0.2.zip ]' \
        'zip -sf "$BO/start/abs/play-detach-v0.2.zip" | grep -q "^ *module.prop$"'

    for bo_how in "fails:ndk-build fails" "empty:ndk-build leaves no library" "none:no NDK"; do
        for bo_dir in "$BO/start/dist" dist; do
            bo_clean
            bo_older "$BO/start/dist"
            BO_NDK=ndk-${bo_how%%:*}
            bo_run "$BO/start" "$bo_dir"
            BO_NDK=
            case "$bo_dir" in /*) bo_kind=absolute ;; *) bo_kind=relative ;; esac
            check "build.sh, ${bo_how#*:}, $bo_kind OUT_DIR: ends with an error, no Done, the older zip stays" \
                all bo_failed 'bo_older_stays "$BO/start/dist"' '[ -z "$(bo_names "$BO/start/dist")" ]'
        done
    done
    for bo_dir in "$BO/start/file" file file/dist; do
        bo_clean
        echo kept >"$BO/start/file"
        bo_run "$BO/start" "$bo_dir"
        case "$bo_dir" in /*) bo_kind="absolute OUT_DIR is a file" ;; file) bo_kind="relative OUT_DIR is a file" ;; *) bo_kind="relative OUT_DIR below a file" ;; esac
        check "build.sh, $bo_kind: ends with an error, no Done, the file stays" \
            all bo_failed '[ "$(cat "$BO/start/file")" = kept ]'
    done
    if [ "$(id -u)" != 0 ]; then
        bo_clean
        bo_older "$BO/start/abs"
        chmod 555 "$BO/start/abs"
        bo_run "$BO_P" "$BO/start/abs"
        chmod 755 "$BO/start/abs"
        check "build.sh, OUT_DIR without the right to write: ends with an error, no Done, the older zip stays" \
            all bo_failed 'bo_older_stays "$BO/start/abs"'
    else
        skipped "build.sh, OUT_DIR without the right to write (root may write everywhere)"
    fi
    rm -rf "${BO:?}"
else
    skipped "build.sh OUT_DIR (needs bash and zip)"
fi

# ---------------------------------------------------------------------------
# Locks left by an ended command while the clock was ahead, a hook that was
# undone while the phone's logging is off, "autodetach on" and "autobackup on"
# given again or in the same moment as something else.
#
# How far ahead a lock is "left over": as far as an old one, by the same number
# of seconds (30 for the list, 120 for a scan). A command that runs makes its
# lock with the time of now, so its lock is ahead only when the clock was set
# back meanwhile. The network time does that by some seconds after a boot, and
# such a lock is never taken over. The rows ask for less than that number: a
# lock 10 s ahead is kept, one 5 minutes ahead is taken over.
#
# Each case has its own folder, and all of them run at the same time: some of
# them wait for a lock.
# ---------------------------------------------------------------------------

CM=$WORK/same-moment
mkdir -p "$CM/bin" "$CM/fail-tr"
# (sleep is built into mksh: the program is looked for in the folders of PATH)
CM_SLEEP=$(IFS=:; for d in $PATH; do [ ! -x "$d/sleep" ] || { echo "$d/sleep"; break; }; done)
# notes each wait for a lock; with CM_FAST it takes a tenth of the time, for a
# command that waits for a lock nobody gives back
cat >"$CM/bin/sleep" <<EOF
#!/bin/sh
[ "\$1" = 0.1 ] || exec $CM_SLEEP "\$@"
echo >>"\$CM_CASE/waits"
[ -z "\$CM_FAST" ] || set -- 0.01
exec $CM_SLEEP "\$@"
EOF
# CM_NOW: the clock stands at that second
cat >"$CM/bin/date" <<EOF
#!/bin/sh
[ -z "\$CM_NOW" ] || [ "\$*" != +%s ] || { echo "\$CM_NOW"; exit 0; }
exec $(command -v date) "\$@"
EOF
# logcat -d: the lines in the file log. With logging off it finds none, prints
# nothing and ends with 0; without the log service it ends with 1
cat >"$CM/bin/logcat" <<'EOF'
#!/bin/sh
echo "logcat $*" >>"$CM_CASE/calls"
[ ! -e "$CM_CASE/no-logd" ] || { echo "logcat: Unexpected EOF!" >&2; exit 1; }
[ ! -s "$CM_CASE/log" ] || { echo "--------- beginning of main"; cat "$CM_CASE/log"; }
exit 0
EOF
for c in su cmd am; do
    printf '#!/bin/sh\necho "%s $*" >>"$CM_CASE/calls"\n' "$c" >"$CM/bin/$c"
done
printf '#!/bin/sh\nexit 1\n' >"$CM/bin/pidof"
cat >"$CM/bin/dumpsys" <<'EOF'
#!/bin/sh
echo "    versionCode=84021 minSdk=29 targetSdk=35"
echo "    versionName=44.1.20-31"
echo "    userId=10123"
EOF
printf '#!/bin/sh\ncat >/dev/null\nexit 1\n' >"$CM/fail-tr/tr"
# mkdir that, the first time a waiter makes the takeover folder of a lock,
# lets another waiter be faster: the old lock is gone, and that one holds a new
# one for half a second. In "between": was it still there at the end of that
cat >"$CM/bin/mkdir" <<EOF
#!/bin/sh
case "\$CM_SWAP \$*" in "1 "*.lock.takeover.*)
    if [ ! -e "\$CM_CASE/swapped" ]; then
        : >"\$CM_CASE/swapped"
        for a; do :; done
        l=\${a%%.takeover.*}
        $REAL_RMDIR "\$l"
        $REAL_MKDIR "\$l"
        id=\$(stat -c %i.%Y "\$l")
        (
            $CM_SLEEP 0.5
            if [ "\$(stat -c %i.%Y "\$l" 2>/dev/null)" = "\$id" ]; then echo kept; else echo lost; fi >"\$CM_CASE/between"
            $REAL_RMDIR "\$l"
        ) >/dev/null 2>&1 &
    fi ;;
esac
exec "$STUBS/mkdir" "\$@"
EOF
# rm and rmdir that, with CM_NEXT, let another command make the list lock the
# moment it is given back (once, noted in "next")
for c in rm rmdir; do
    cat >"$CM/bin/$c" <<EOF
#!/bin/sh
"$STUBS/$c" "\$@"
r=\$?
if [ -n "\$CM_NEXT" ] && [ ! -e "\$CM_CASE/next" ]; then
    for a; do case "\$a" in */list.lock)
        [ -e "\$a" ] || { $REAL_MKDIR "\$a" && : >"\$CM_CASE/next"; } ;;
    esac; done
fi
exit \$r
EOF
done
"$REAL_CHMOD" 755 "$CM/bin"/* "$CM/fail-tr/tr"

# cm_pd [VAR=value...] <command...>: play-detach for the case in $D; output in
# $D/out, error output in $D/err (CM_OUT=<name>: $D/<name>.out and .err).
# cm_exec the same in place of the shell: "cm_exec ... &", then $! is the command
cm_exec() {
    CM_OUT=
    while :; do case "$1" in [A-Z]*=*) export "$1"; shift ;; *) break ;; esac; done
    PATH="${CM_PATH:+$CM_PATH:}$CM/bin:$STUBS:$PATH" PD_BB=1 PD_DATA_DIR=$D/data PD_STORAGE=$D/storage PD_FS_ROOT=$D/root \
        PD_TEST_PM=$D/pm.txt PD_PROC=${CM_PROC:-$D/memory/none} CM_CASE=$D
    export PATH PD_BB PD_DATA_DIR PD_STORAGE PD_FS_ROOT PD_TEST_PM PD_PROC CM_CASE
    exec "$SH" "$ROOT/module/play-detach" "$@" >"$D/${CM_OUT:+$CM_OUT.}out" 2>"$D/${CM_OUT:+$CM_OUT.}err"
}
cm_pd() { (cm_exec "$@"); }
cm_apps() { for a; do echo "package:com.example.$a  installer=com.google.android.packageinstaller"; done >"$D/pm.txt"; }
cm_list() { tr '\n' ' ' <"$D/data/detach.list" 2>/dev/null; }
cm_has() { grep -qx "com.example.$1" "$D/data/detach.list" 2>/dev/null; }
cm_backup() { grep -v '^#' "$D/storage/Play-Detach/play-detach-auto.txt" 2>/dev/null | tr '\n' ' '; }
cm_out() { grep -qxF -- "$1" "$D/out"; }
cm_clean() { [ -z "$(ls -A "$D/data" | grep -e lock -e '\.tmp\.')" ] && [ -z "$(ls -A "$D/storage/Play-Detach" | grep '^\.')" ]; }
# cm_wait <tenths of a second> <command...>: until it is true, that long at most
cm_wait() {
    i=$1
    shift
    until "$@"; do
        [ "$i" -gt 0 ] || return 1
        sleep 0.1
        i=$((i - 1))
    done
}
cm_ended() { ! kill -0 "$1" 2>/dev/null; }
# cm_there <flag> <pid>: that command stopped at the flag, or it ended
cm_there() { [ -e "$1.reached" ] || cm_ended "$2"; }
# cm_time <seconds from now> <path>
cm_time() { touch -d "@$(($(date +%s) + $1))" "$2"; }
cm_id() { stat -c %i.%Y "$1" 2>/dev/null; }
# cm_lock <list|scan|skip> <seconds from now>: a lock whose command was killed
cm_lock() {
    L=$D/data/$1.lock
    mkdir "$L"
    cm_time "$2" "$L"
}
# cm_case <case> <name of the row>: runs cm_do_<case>
cm_case() {
    (
        D=$CM/case-$1
        mkdir -p "$D/data" "$D/storage/Download" "$D/storage/Play-Detach" "$D/memory/none" "$D/root"
        : >"$D/calls"
        cm_apps old
        "cm_do_$1"
        r=$?
        echo "$r" >"$CM/ended-$1"
        exit "$r"
    ) </dev/null >/dev/null 2>&1 &
    echo "$!:$1 $2" >>"$CM/cases"
}

# --- a lock from the future ---

cm_add_ahead() { cm_lock list "$1" && cm_pd CM_FAST=1 add com.example.a && cm_out "Detached: com.example.a" && cm_has a && cm_clean; }
cm_do_ahead5m() { cm_add_ahead 300; }
cm_case ahead5m "a list lock left while the clock was 5 minutes ahead: the next add takes it over"
cm_do_ahead1h() { cm_add_ahead 3600; }
cm_case ahead1h "a list lock left while the clock was an hour ahead: the next add takes it over"
cm_do_ahead30d() { cm_add_ahead 2592000; }
cm_case ahead30d "a list lock left while the clock was 30 days ahead: the next add takes it over"
cm_do_killed() {
    cm_pd add com.example.old || return 1
    : >"$D/h.wait"
    cm_exec PD_TEST_SORT_FLAG="$D/h" CM_OUT=held add com.example.lost &
    p=$!
    cm_wait 100 [ -s "$D/h.reached" ] || return 1
    kill -9 "$p" "$(cat "$D/h.reached")"
    wait "$p"
    [ -d "$D/data/list.lock" ] || return 1
    cm_time 3600 "$D/data/list.lock"
    cm_pd CM_FAST=1 add com.example.new && [ "$(cm_list)" = "com.example.new com.example.old " ] && [ ! -e "$D/data/list.lock" ]
}
cm_case killed "a change is killed, then the clock is set back an hour: the next change works, the list is whole"
cm_do_aheadscan() { cm_lock scan 3600 && cm_pd scan && grep -q '^Scan done' "$D/out" && [ -s "$D/data/seen.list" ] && cm_clean; }
cm_case aheadscan "a scan lock left while the clock was an hour ahead: the next scan takes it over"
cm_do_aheadscan5m() { cm_lock scan 300 && cm_pd scan && grep -q '^Scan done' "$D/out" && cm_clean; }
cm_case aheadscan5m "a scan lock left while the clock was 5 minutes ahead: the next scan takes it over"
cm_do_aheadon() { cm_lock scan 3600 && cm_pd CM_FAST=1 autodetach on && cm_out "Auto-detach: on" && [ -e "$D/data/auto-detach" ] && cm_clean; }
cm_case aheadon "a scan lock left while the clock was an hour ahead: autodetach on works"
cm_do_aheadlog() {
    echo "1700000000 com.example.a" >"$D/data/auto.log"
    cm_lock scan 3600 && cm_pd CM_FAST=1 autolog clear && [ ! -s "$D/data/auto.log" ] && cm_clean
}
cm_case aheadlog "a scan lock left while the clock was an hour ahead: autolog clear works"
cm_do_aheadskip() { cm_lock skip 3600 && cm_pd CM_FAST=1 autoskip add com.example.store && [ "$(cat "$D/data/auto-skip")" = com.example.store ] && cm_clean; }
cm_case aheadskip "a lock of the auto-skip list left while the clock was an hour ahead: autoskip add works"
cm_do_aheadclear() {
    cm_pd add com.example.a && [ -s "$D/data/history.log" ] || return 1
    cm_lock list 3600 && cm_pd CM_FAST=1 history clear && [ ! -s "$D/data/history.log" ] && cm_has a && cm_clean
}
cm_case aheadclear "a list lock left while the clock was an hour ahead: history clear works"
cm_do_aheadboth() {
    cm_pd autodetach on || return 1
    cm_apps old new
    cm_lock scan 3600 && cm_lock list 3600 && cm_pd CM_FAST=1 scan && [ "$(cm_list)" = "com.example.new " ] && cm_clean
}
cm_case aheadboth "both locks left while the clock was an hour ahead: a scan detaches the new app"
cm_history() { awk 'BEGIN { for (i = 1; i <= 201; i++) print 1700000000 + i " detach user com.example.a" }' >"$D/data/history.log"; }
cm_cut() { [ "$(wc -l <"$D/data/history.log")" = "$1" ]; }
cm_do_aheadtrim() { cm_history && cm_lock list 3600 && cm_pd scan && cm_cut 200 && cm_clean; }
cm_case aheadtrim "a list lock left while the clock was an hour ahead: a scan cuts a long history again"

# the takeover folder a waiter left that was killed as well
cm_do_takeover() {
    cm_lock scan -3600
    g=$L.takeover.$(cm_id "$L")
    mkdir "$g" && cm_time 3600 "$g"
    cm_pd scan && grep -q '^Scan done' "$D/out" && cm_clean
}
cm_case takeover "an old lock and its takeover folder from an hour ahead: the next command takes the lock over"
cm_do_takeovernew() {
    cm_lock scan 3600
    g=$L.takeover.$(cm_id "$L")
    mkdir "$g" && cm_time 3610 "$g"
    cm_pd scan && grep -q '^Scan done' "$D/out" && cm_clean
}
cm_case takeovernew "a lock and its takeover folder, both from an hour ahead: the next command takes the lock over"
cm_do_takeovertwo() {
    cm_lock list 3600
    g=$L.takeover.$(cm_id "$L")
    mkdir -p "$g/x" && cm_time 3620 "$g/x" && cm_time 3610 "$g"
    cm_pd CM_FAST=1 add com.example.a && cm_has a && cm_clean
}
cm_case takeovertwo "a lock from an hour ahead, two waiters killed in their takeover: the next command takes the lock over"

# b stops where it would remove that folder (alone, or with the left lock), a
# comes meanwhile and stops where it would remove the lock (if it gets that
# far); b goes on and stops while it holds the lock, then a goes on
cm_do_takeoverrace() {
    cm_lock list -3600
    g=$L.takeover.$(cm_id "$L")
    mkdir "$g" && cm_time 3600 "$g"
    for f in a b held; do : >"$D/$f.wait"; done
    cm_exec CM_OUT=b PD_TEST_RM_BLOCK="$g" PD_TEST_RM_FLAG="$D/b" PD_TEST_RMDIR_BLOCK="$g" PD_TEST_RMDIR_FLAG="$D/b" \
        PD_TEST_SORT_FLAG="$D/held" add com.example.b &
    b=$!
    cm_wait 50 cm_there "$D/b" "$b"
    cm_exec CM_OUT=a PD_TEST_RM_BLOCK="$L" PD_TEST_RM_FLAG="$D/a" add com.example.a &
    a=$!
    cm_wait 30 cm_there "$D/a" "$a"
    # a that waits must not stop later
    [ -e "$D/a.reached" ] || "$REAL_RM" -f "$D/a.wait"
    "$REAL_RM" -f "$D/b.wait"
    cm_wait 50 cm_there "$D/held" "$b"
    id=$(cm_id "$L")
    "$REAL_RM" -f "$D/a.wait"
    # (one that removed the lock ends, one that waits for it does not)
    if [ -e "$D/a.reached" ]; then cm_wait 100 cm_ended "$a"; else sleep 0.3; fi
    r=0
    [ -n "$id" ] && [ "$(cm_id "$L")" = "$id" ] || r=1
    "$REAL_RM" -f "$D/held.wait"
    wait "$a" || r=1
    wait "$b" || r=1
    [ "$r" = 0 ] && [ "$(cm_list)" = "com.example.a com.example.b " ] && cm_clean
}
cm_case takeoverrace "an old lock and its takeover folder from an hour ahead, two waiters: one takes the lock over, the other does not remove its new lock"

# two waiters: b stops where it would remove the left lock, a comes meanwhile
# and stops while it holds the lock (if it gets it), then b goes on
cm_two() {
    cm_lock list "$1"
    : >"$D/a.wait"
    : >"$D/b.wait"
    cm_exec CM_OUT=b PD_TEST_RM_BLOCK="$L" PD_TEST_RM_FLAG="$D/b" add com.example.b &
    b=$!
    cm_wait 20 cm_there "$D/b" "$b"
    cm_exec CM_OUT=a PD_TEST_SORT_FLAG="$D/a" add com.example.a &
    a=$!
    cm_wait 10 cm_there "$D/a" "$a"
    # a that waits must not stop later, b would wait for it
    [ -e "$D/a.reached" ] || "$REAL_RM" -f "$D/a.wait"
    "$REAL_RM" -f "$D/b.wait"
    [ ! -e "$D/a.reached" ] || sleep 0.5
    "$REAL_RM" -f "$D/a.wait"
    wait "$a"
    ra=$?
    wait "$b"
    rb=$?
    [ "$ra$rb" = 00 ] && [ "$(cm_list)" = "com.example.a com.example.b " ] && cm_clean
}
cm_do_twoahead() { cm_two 3600; }
cm_case twoahead "a list lock from an hour ahead, two waiters: one takes it over, no change is lost"
cm_do_manyahead() {
    cm_lock list 3600
    p=
    for n in 1 2 3 4 5; do
        cm_exec CM_OUT=$n add com.example.n$n &
        p="$p $!"
    done
    r=
    for n in $p; do wait "$n" || r=1; done
    [ -z "$r" ] && [ "$(cm_list)" = "com.example.n1 com.example.n2 com.example.n3 com.example.n4 com.example.n5 " ] && cm_clean
}
cm_case manyahead "a list lock from an hour ahead, five changes at the same moment: all of them are on the list"
cm_between() { cm_lock list "$1" && cm_pd CM_SWAP=1 add com.example.a && [ "$(cat "$D/between")" = kept ] && cm_has a && cm_clean; }
cm_do_betweenahead() { cm_between 3600; }
cm_case betweenahead "a lock from an hour ahead, another command was faster: its new lock is waited for, not removed"

# --- locks: what stays ---

cm_do_between() { cm_between -3600; }
cm_case between "an old lock, another command was faster: its new lock is waited for, not removed"
cm_refused() { ! cm_pd "$@" scan && grep -qxF "Error: a scan is already running" "$D/err" && [ "$(cm_id "$L")" = "$id" ]; }
cm_scan_kept() { cm_lock scan "$1" && id=$(cm_id "$L") && cm_refused; }
cm_do_scan0() { cm_scan_kept 0; }
cm_case scan0 "a scan lock of now: a scan is already running"
cm_do_scan2() { cm_scan_kept 2; }
cm_case scan2 "a scan lock 2 s ahead, by a clock corrected since: a scan is already running"
cm_do_scan10() { cm_scan_kept 10; }
cm_case scan10 "a scan lock 10 s ahead, by a clock corrected since: a scan is already running"
cm_now() { now=$(date +%s); }
# cm_aged <lock> <seconds>: a lock that old for a clock that stands still at $now
cm_aged() {
    cm_now
    L=$D/data/$1.lock
    mkdir "$L" && touch -d "@$((now - $2))" "$L" && id=$(cm_id "$L")
}
cm_do_scan119() { cm_aged scan 119 && cm_refused CM_NOW="$now"; }
cm_case scan119 "a scan lock 119 s old: a scan is already running"
cm_do_scan120() { cm_aged scan 120 && cm_refused CM_NOW="$now"; }
cm_case scan120 "a scan lock 120 s old: a scan is already running"
cm_do_scan121() { cm_aged scan 121 && cm_pd CM_NOW="$now" scan && grep -q '^Scan done' "$D/out" && cm_clean; }
cm_case scan121 "a scan lock 121 s old: taken over"
cm_trim_kept() { cm_pd CM_NOW="$now" scan && cm_cut 201 && [ "$(cm_id "$L")" = "$id" ]; }
cm_do_list29() { cm_history && cm_aged list 29 && cm_trim_kept; }
cm_case list29 "a list lock 29 s old: a scan leaves it and the long history alone"
cm_do_list30() { cm_history && cm_aged list 30 && cm_trim_kept; }
cm_case list30 "a list lock 30 s old: a scan leaves it and the long history alone"
cm_do_list31() { cm_history && cm_aged list 31 && cm_pd CM_NOW="$now" scan && cm_cut 200 && cm_clean; }
cm_case list31 "a list lock 31 s old: a scan takes it over and cuts the history"
cm_do_list10() { cm_history && cm_aged list -10 && cm_trim_kept; }
cm_case list10 "a list lock 10 s ahead, by a clock corrected since: a scan leaves it and the long history alone"
cm_do_skip30() {
    cm_aged skip 30 && ! cm_pd CM_NOW="$now" CM_FAST=1 autoskip add com.example.store && grep -qxF "Error: busy, try again" "$D/err" &&
        [ -d "$L" ] && [ ! -e "$D/data/auto-skip" ]
}
cm_case skip30 "a lock of the auto-skip list 30 s old: autoskip add is refused"
cm_do_skip31() { cm_aged skip 31 && cm_pd CM_NOW="$now" autoskip add com.example.store && [ "$(cat "$D/data/auto-skip")" = com.example.store ] && cm_clean; }
cm_case skip31 "a lock of the auto-skip list 31 s old: taken over"
# another waiter is just taking the old lock over, the clock was corrected meanwhile
cm_taking() {
    cm_lock scan -3600
    id=$(cm_id "$L")
    g=$L.takeover.$id
    mkdir "$g" && cm_time "$1" "$g"
    cm_refused && [ -d "$g" ] && [ -z "$(ls -A "$g")" ]
}
cm_do_taking0() { cm_taking 0; }
cm_case taking0 "an old lock that another command is taking over: left to that one"
cm_do_taking10() { cm_taking 10; }
cm_case taking10 "an old lock that another command is taking over, its folder 10 s ahead by a clock corrected since: left to that one"

# a change that runs, and the clock is corrected meanwhile: for the clock its
# lock is then from <seconds from now>
cm_running() {
    : >"$D/h.wait"
    cm_exec PD_TEST_SORT_FLAG="$D/h" CM_OUT=held add com.example.first &
    p=$!
    cm_wait 100 [ -s "$D/h.reached" ] || return 1
    cm_time "$1" "$D/data/list.lock"
    id=$(cm_id "$D/data/list.lock")
    cm_exec add com.example.second &
    q=$!
    sleep 1
    r=0
    kill -0 "$q" && ! cm_has second && [ "$(cm_id "$D/data/list.lock")" = "$id" ] || r=1
    "$REAL_RM" -f "$D/h.wait"
    wait "$p" || r=1
    wait "$q" || r=1
    [ "$r" = 0 ] && [ "$(cm_list)" = "com.example.first com.example.second " ] && cm_clean
}
cm_do_back() { cm_running 10; }
cm_case back "the clock is set back 10 s while a change runs: the next one waits for it, both are on the list"
cm_do_forward() { cm_running -10; }
cm_case forward "the clock is set forward 10 s while a change runs: the next one waits for it, both are on the list"
cm_do_backscan() {
    : >"$D/h.wait"
    cm_exec PD_TEST_SORT_FLAG="$D/h" CM_OUT=held scan &
    p=$!
    cm_wait 100 [ -s "$D/h.reached" ] || return 1
    L=$D/data/scan.lock
    r=0
    for s in 10 -10; do
        cm_time $s "$L"
        id=$(cm_id "$L")
        cm_refused || r=1
    done
    "$REAL_RM" -f "$D/h.wait"
    wait "$p" && [ "$r" = 0 ] && grep -q '^Scan done' "$D/held.out" && cm_clean
}
cm_case backscan "the clock is set back or forward 10 s while a scan runs: a second one is refused, the first one ends well"

# --- the hook was undone, and the log says nothing ---

CM_UNDONE="Problem: your Zygisk undid the module's hook in the Play Store. Update ReZygisk or use Zygisk Next."
CM_ACTIVE="Active: the Play Store uses the current list."
# cm_hook <hooked|reverted|none>: the processes of the phone from now on
cm_hook() {
    CM_PROC=$D/memory/$1
    [ -d "$CM_PROC" ] || fake_proc "$CM_PROC" "$1" 7fd0600000
}
# cm_store <seconds since the Play Store started> <hooked|reverted|none>: the
# clock stands still at $now
cm_store() {
    cm_now
    at=$((now - $1))
    echo com.example.app >"$D/data/detach.list"
    touch -d "@$((at - 60))" "$D/data/detach.list"
    echo "loaded=$at packages=1" >"$D/data/status"
    cm_hook "$2"
}
cm_status() { cm_pd CM_NOW="$now" status; }
cm_check() { cm_pd CM_NOW="$now" check; }
# cm_says <step> <last line>: that is what status says
cm_says() { cm_status && [ ! -s "$D/err" ] && cm_out "hook=$1" && [ "$(tail -n 1 "$D/out")" = "$2" ]; }
cm_notes() { [ "$(grep -c '^su 2000 -c cmd notification post' "$D/calls")" = "$1" ]; }
cm_undo_notes() { cm_notes "$1" && [ "$(grep -c '^su 2000 -c cmd notification post.*your Zygisk undid its hook' "$D/calls")" = "$1" ]; }
cm_log_reads() { grep -c '^logcat' "$D/calls"; }
# the uid of the Play Store as a scan saved it
cm_uid() { echo "code=84021 name=44.1.20-31 changed=0 uid=10123" >"$D/data/store"; }

cm_do_undone() { cm_store 100 reverted && cm_says reverted "$CM_UNDONE" && cm_says reverted "$CM_UNDONE"; }
cm_case undone "status, logging is off and the hook was undone: that is said, on every call"
cm_do_undone61() { cm_store 61 reverted && cm_says reverted "$CM_UNDONE"; }
cm_case undone61 "status 61 s after the start, logging is off and the hook was undone: that is said"
cm_do_undonenote() { cm_store 100 reverted && cm_check && cm_check && cm_undo_notes 1; }
cm_case undonenote "check, logging is off and the hook was undone: one notification"
cm_do_undonelate() {
    cm_store 100 hooked && cm_says unknown "$CM_ACTIVE" && cm_check && cm_notes 0 || return 1
    cm_hook reverted
    cm_says reverted "$CM_UNDONE" && cm_check && cm_check && cm_undo_notes 1
}
cm_case undonelate "logging is off, the hook is undone after a check that found it in place: status and check say so"
cm_do_undoneold() {
    cm_store 3600 reverted
    echo "hook=unknown api=0 at=$at" >"$D/data/hook"
    cm_says reverted "$CM_UNDONE" && cm_check && cm_undo_notes 1
}
cm_case undoneold "the hook was undone, an older version saved that there was no line in the log: status and check say so"
cm_do_undoneother() {
    cm_store 100 reverted
    cm_uid
    echo "$at.500 10999  6666  6666 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$D/log"
    cm_says reverted "$CM_UNDONE"
}
cm_case undoneother "status, the log has only a line of another app and the hook was undone: that is said"
cm_do_undonelogd() { : >"$D/no-logd" && cm_store 100 reverted && cm_status && cm_out hook=reverted && cm_out "$CM_UNDONE"; }
cm_case undonelogd "status, the log cannot be read and the hook was undone: that is said"
cm_do_undoneonce() { cm_store 100 reverted && cm_status && cm_check && cm_status && cm_out hook=reverted && [ "$(cm_log_reads)" -le 1 ]; }
cm_case undoneonce "logging is off and the hook was undone: the slow log is read once for a start"

# --- the self-check without a line: what stays ---

cm_quiet() { cm_says unknown "$CM_ACTIVE" && cm_check && cm_notes 0 && cm_says unknown "$CM_ACTIVE"; }
cm_do_inplace() { cm_store 100 hooked && cm_quiet && [ "$(cm_log_reads)" = 1 ]; }
cm_case inplace "logging is off, the hook is in place: the words stay, no notification, the log is read once for a start"
cm_do_inplaceold() {
    cm_store 3600 hooked
    echo "hook=unknown api=0 at=$at" >"$D/data/hook"
    cm_quiet && [ "$(cm_log_reads)" = 0 ]
}
cm_case inplaceold "the hook is in place, an older version saved that there was no line in the log: the words stay, the log is not read"
cm_do_noprocess() { cm_store 100 none && cm_quiet; }
cm_case noprocess "logging is off, no Play Store runs: the words stay, no notification"
cm_do_nomaps() { cm_store 100 reverted && "$REAL_RM" "$CM_PROC/1234/maps" && cm_quiet; }
cm_case nomaps "logging is off, the memory map of the Play Store cannot be read: the words stay, no notification"
cm_do_nomem() { cm_store 100 reverted && "$REAL_RM" "$CM_PROC/1234/mem" && cm_quiet; }
cm_case nomem "logging is off, the memory of the Play Store cannot be read: the words stay, no notification"
cm_do_hidden() {
    cm_store 100 reverted
    sed 's|/data/adb/modules/play-detach/zygisk/arm64-v8a.so|/memfd:jit-cache (deleted)|' "$CM_PROC/1234/maps" >"$D/maps"
    cat "$D/maps" >"$CM_PROC/1234/maps"
    cm_quiet
}
cm_case hidden "logging is off, the module's library is not in the memory map by name: the words stay, no notification"
cm_do_foreign() {
    cm_store 100 reverted
    cm_uid
    printf 'Name:\tcom.android.vending\nUid:\t10999\t10999\t10999\t10999\n' >"$CM_PROC/1234/status"
    cm_quiet
}
cm_case foreign "logging is off, another app has given its process the name of the Play Store: the words stay, no notification"
cm_young() { cm_store "$1" reverted && cm_quiet && [ ! -e "$D/data/hook" ]; }
cm_do_young5() { cm_young 5; }
cm_case young5 "5 s after the start, no line in the log yet and no hook: the words stay, nothing is saved, no notification"
cm_do_young60() { cm_young 60; }
cm_case young60 "60 s after the start, no line in the log and no hook: the words stay, nothing is saved, no notification"
cm_do_lateline() {
    cm_store 5 hooked && cm_says unknown "$CM_ACTIVE" || return 1
    echo "$at.900  root  1234  1234 I PlayDetach: active in Play Store, 1 package(s) detached, API 36" >"$D/log"
    cm_says ok "$CM_ACTIVE" && cm_out api=36 && grep -qx "hook=ok api=36 at=$at" "$D/data/hook"
}
cm_case lateline "the line in the log comes after the first look: active, with the API level, saved for that start"
cm_do_stepfirst() {
    cm_store 100 reverted
    echo "$at.900  root  1234  1234 E PlayDetach: PLT hook on IPCThreadState::transact failed" >"$D/log"
    cm_plt() { cm_says plt "Problem: the module could not start in the Play Store (step: plt)."; }
    cm_plt && cm_check && cm_check && cm_notes 1 && grep -q 'notification post.*(step: plt)' "$D/calls" && cm_plt
}
cm_case stepfirst "the log names a failed step and there is no hook: the step is said and notified once, not the Zygisk"
cm_do_notekept() { cm_store 100 none && echo reverted >"$D/data/notified" && cm_check && cm_notes 0 && [ "$(cat "$D/data/notified")" = reverted ]; }
cm_case notekept "logging is off, no Play Store runs after a start where the hook was undone: no notification, what was notified stays"
cm_do_undoneagain() {
    cm_store 300 reverted && cm_check && cm_check && cm_notes 1 || return 1
    cm_store 200 hooked && cm_check && cm_check && cm_notes 1 && cm_says unknown "$CM_ACTIVE" || return 1
    cm_store 100 reverted && cm_check && cm_check && cm_notes 2
}
cm_case undoneagain "logging is off, the hook was undone, is in place at the next start and is undone at the one after: notified again"

# --- autodetach on, given again ---

cm_do_onagain() {
    cm_pd autodetach on || return 1
    cm_apps old new
    cm_pd autodetach on && cm_out "Auto-detach: on" && cm_pd scan && [ "$(cm_list)" = "com.example.new " ] && cm_clean
}
cm_case onagain "autodetach on given again between an installation and its scan: exit 0, on, the new app is detached"
cm_do_onseen() {
    cm_pd autodetach on || return 1
    cm_apps old new
    cm_pd autodetach on && [ "$(cat "$D/data/seen.list")" = com.example.old ] && [ ! -s "$D/data/detach.list" ]
}
cm_case onseen "autodetach on given again after an installation: what was remembered stays as it is"
# cm_onmeanwhile <command...>: it stops after it read the installed apps,
# autodetach on is given, an app is installed, then the first command goes on
cm_onmeanwhile() {
    : >"$D/h.wait"
    cm_exec PD_TEST_SORT_FLAG="$D/h" CM_OUT=held "$@" &
    p=$!
    cm_wait 100 [ -s "$D/h.reached" ] || return 1
    cm_exec autodetach on &
    q=$!
    sleep 0.3
    cm_apps old new
    "$REAL_RM" -f "$D/h.wait"
    wait "$p" && wait "$q" && cm_out "Auto-detach: on" && cm_pd scan && [ "$(cm_list)" = "com.example.new " ] && cm_clean
}
cm_do_onscan() { cm_pd autodetach on && cm_onmeanwhile scan; }
cm_case onscan "an app is installed while a scan runs and autodetach on is given again: the next scan detaches it"
cm_do_ontwice() { cm_onmeanwhile autodetach on; }
cm_case ontwice "autodetach on given twice in the same moment and an app installed after that: the next scan detaches it"

# --- autodetach on: what stays ---

cm_do_onagainquiet() {
    cm_pd autodetach on && before=$(stat -c '%Y %s %a' "$D/data/seen.list") && cm_pd autodetach on && cm_out "Auto-detach: on" && [ ! -s "$D/err" ] &&
        [ "$(stat -c '%Y %s %a' "$D/data/seen.list")" = "$before" ] && cm_pd scan && [ ! -s "$D/data/detach.list" ] && cm_clean
}
cm_case onagainquiet "autodetach on given again, no app installed since: exit 0, on, nothing is detached"
cm_do_offon() {
    cm_pd autodetach on && cm_pd autodetach off || return 1
    cm_apps old new
    cm_pd autodetach on && cm_pd scan && [ ! -s "$D/data/detach.list" ] || return 1
    cm_apps old new newer
    cm_pd scan && [ "$(cm_list)" = "com.example.newer " ]
}
cm_case offon "autodetach off and on again: an app installed while it was off is not detached, one installed later is"
# it is on, but what was remembered is lost
cm_onlost() {
    cm_apps old other
    cm_pd autodetach on && cm_out "Auto-detach: on" && [ "$(cat "$D/data/seen.list")" = "com.example.old
com.example.other" ] && cm_pd scan && [ ! -s "$D/data/detach.list" ] || return 1
    cm_apps old other new
    cm_pd scan && [ "$(cm_list)" = "com.example.new " ] && cm_clean
}
cm_do_onmissing() { : >"$D/data/auto-detach" && cm_onlost; }
cm_case onmissing "autodetach on while it is on and the remembered apps are missing: they are remembered now"
cm_do_onempty() { : >"$D/data/auto-detach" && : >"$D/data/seen.list" && cm_onlost; }
cm_case onempty "autodetach on while it is on and the file of the remembered apps is empty: they are remembered now"
if [ "$(id -u)" != 0 ]; then
    cm_do_onunread() { cm_pd autodetach on && "$REAL_CHMOD" 000 "$D/data/seen.list" && cm_onlost; }
    cm_case onunread "autodetach on while it is on and the remembered apps cannot be read: they are remembered now"
else
    skipped "autodetach on, the remembered apps cannot be read (root may read everything)"
fi

# --- autobackup on in the same moment as a change ---

# autobackup on stops where its file takes the place of the old one; the change
# starts; once it ended or waits for a while, autobackup on goes on
cm_meanwhile() {
    : >"$D/h.wait"
    cm_exec PD_TEST_MV_FLAG="$D/h" CM_OUT=held autobackup on &
    p=$!
    cm_wait 100 cm_there "$D/h" "$p"
    cm_exec "$@" &
    q=$!
    cm_wait 30 cm_ended "$q"
    "$REAL_RM" -f "$D/h.wait"
    wait "$p" && wait "$q" && grep -q '^Automatic backup: on' "$D/held.out" && [ "$(cm_backup)" = "$(cm_list)" ] && cm_clean
}
cm_do_bkadd() { cm_pd add com.example.old && cm_pd autobackup off && cm_meanwhile add com.example.new && cm_has new && cm_has old; }
cm_case bkadd "autobackup on in the same moment as an add: the automatic backup has the added app"
cm_do_bkremove() { cm_pd add com.example.old com.example.two && cm_meanwhile remove com.example.two && [ "$(cm_list)" = "com.example.old " ]; }
cm_case bkremove "autobackup on again in the same moment as a remove: the automatic backup is the list without that app"
cm_do_bkscan() {
    cm_pd add com.example.listed && cm_pd autodetach on && cm_pd autobackup off || return 1
    cm_apps old new
    cm_meanwhile scan && cm_has new
}
cm_case bkscan "autobackup on in the same moment as a scan that detaches an app: the automatic backup has that app"

# --- autobackup on: what stays ---

cm_do_bkafter() {
    cm_pd add com.example.old && cm_pd autobackup off || return 1
    : >"$D/h.wait"
    cm_exec PD_TEST_SORT_FLAG="$D/h" CM_OUT=held add com.example.new &
    p=$!
    cm_wait 100 [ -s "$D/h.reached" ] || return 1
    cm_exec autobackup on &
    q=$!
    cm_wait 10 cm_ended "$q"
    "$REAL_RM" -f "$D/h.wait"
    wait "$p" && wait "$q" && cm_has new && [ "$(cm_backup)" = "com.example.new com.example.old " ] && cm_clean
}
cm_case bkafter "autobackup on while a change runs: once both have ended the automatic backup has that change"
cm_do_bkbusy() {
    cm_pd add com.example.old && cm_pd autobackup off && cm_pd add com.example.new && cm_lock list 0 || return 1
    id=$(cm_id "$L")
    cm_pd CM_FAST=1 autobackup on && [ ! -e "$D/data/no-auto-backup" ] &&
        cm_out "Automatic backup: on, $D/storage/Play-Detach/play-detach-auto.txt" && [ "$(cm_id "$L")" = "$id" ] || return 1
    # saved, or said that it is not
    [ "$(cm_backup)" = "$(cm_list)" ] || [ -s "$D/err" ] || return 1
    rmdir "$L"
    cm_pd add com.example.newer && [ "$(cm_backup)" = "com.example.new com.example.newer com.example.old " ]
}
cm_case bkbusy "autobackup on, the list is busy for the whole wait: turned on, the backup is saved or a text says that it is not, the lock stays"
cm_do_bkahead() {
    cm_pd add com.example.old && cm_pd autobackup off && cm_pd add com.example.new && cm_lock list 3600 &&
        cm_pd autobackup on && [ "$(cm_backup)" = "com.example.new com.example.old " ]
}
cm_case bkahead "autobackup on with a list lock from an hour ahead: turned on and saved"
cm_do_bkempty() {
    cm_pd add com.example.old && cm_pd clear && cm_pd autobackup off && cm_pd autobackup on && [ "$(cm_backup)" = "com.example.old " ] && cm_clean
}
cm_case bkempty "autobackup on with an empty list: the automatic backup stays"
cm_do_bkunread() {
    cm_pd add com.example.old && cm_pd autobackup off || return 1
    CM_PATH=$CM/fail-tr
    cm_pd autobackup on
    [ ! -e "$D/data/no-auto-backup" ] && [ "$(cm_backup)" = "com.example.old " ] && cm_clean
}
cm_case bkunread "autobackup on, the list cannot be read: the automatic backup stays"
cm_do_bksignal() {
    cm_pd add com.example.old && : >"$D/h.wait" || return 1
    cm_exec PD_TEST_MV_FLAG="$D/h" CM_OUT=held autobackup on &
    p=$!
    cm_wait 100 [ -s "$D/h.reached" ] || return 1
    kill -TERM "$p"
    "$REAL_RM" -f "$D/h.wait"
    ! wait "$p" && cm_clean && cm_pd CM_FAST=1 add com.example.new && [ "$(cm_backup)" = "com.example.new com.example.old " ]
}
cm_case bksignal "autobackup on ended by a signal: no lock and no temporary folder is left, the next change is saved"
cm_do_bkoff() {
    cm_pd add com.example.old && cm_lock list 0 && cm_pd autobackup && grep -q '^Automatic backup: on' "$D/out" &&
        cm_pd autobackup off && cm_out "Automatic backup: off" && [ ! -e "$D/waits" ]
}
cm_case bkoff "autobackup and autobackup off, the list is busy: they do not wait for it"
# a command that holds the lock and makes the backup does not wait for itself
cm_alone() { cm_pd "$@" && [ ! -s "$D/err" ] && [ ! -e "$D/waits" ] && [ "$(cm_backup)" = "${want-$(cm_list)}" ] && cm_clean; }
cm_do_alone() {
    unset want
    echo com.example.i >"$D/file.txt"
    cm_pd autodetach on && cm_alone add com.example.a com.example.b && cm_alone remove com.example.b && cm_alone set com.example.c || return 1
    cm_alone import "$D/file.txt" && cm_alone restore "$D/file.txt" && cm_alone autobackup on || return 1
    cm_apps old new
    cm_alone scan && cm_has new || return 1
    want=$(cm_list)
    cm_alone clear && [ -z "$(cm_list)" ]
}
# add shows that the stand-in made the lock of the next command
cm_do_bknext() {
    L=$D/data/list.lock
    cm_pd CM_NEXT=1 add com.example.a && [ -e "$D/next" ] && [ -d "$L" ] && rmdir "$L" && "$REAL_RM" "$D/next" || return 1
    cm_pd CM_NEXT=1 autobackup on && cm_out "Automatic backup: on, $D/storage/Play-Detach/play-detach-auto.txt" || return 1
    [ ! -e "$D/next" ] || [ -d "$L" ]
}
cm_case bknext "add and autobackup on, another command takes the list lock the moment it is given back: that lock is not removed"
cm_case alone "add, remove, set, import, restore, clear, a scan and autobackup on, nothing else runs: none of them waits, the automatic backup is right"

# --- the watcher: a start of the Play Store with logging off ---
# The real service.sh and the real command, on the fast clock of the rows
# above ("switched off"): the last look at the log comes half a minute after
# the start, when a missing line says nothing yet.

"$SH" -c 'read -t 0.1 x </dev/null' 2>/dev/null
if [ $? -le 1 ]; then
    mkdir -p "$SW/undone" "$SW/poll" "$SW/quiet" "$SW/ahead"
    : >"$SW/ticks"
    "$REAL_RM" -f "$SW/uptime"
    sw_ticks &
    sw_ticker=$!
    cm_wait 100 [ -e "$SW/uptime" ]
    sw_now
    cm_now
    CM_BASE=$((now - t))
    cat >"$SW/cli" <<EOF
#!/bin/sh
read -r t _ <"$SW/uptime"
echo "\${t%.*} \$1" >>"\$PD_TEST_WATCH/calls"
W=\$PD_TEST_WATCH
export PATH="$CM/bin:\$PATH" PD_BB=1 PD_STORAGE="\$W/storage" PD_FS_ROOT="\$W/root" PD_PROC="\$W/memory" PD_TEST_PM="\$W/pm.txt"
export CM_CASE="\$W/said" CM_NOW=\$(($CM_BASE + \${t%.*}))
exec "$SH" "$ROOT/module/play-detach" "\$@"
EOF
    # cm_watch <hooked|reverted> [<seconds>]: the watcher runs and the Play
    # Store starts (for its report the clock is that far ahead)
    cm_watch() {
        mkdir -p "$W/said" "$W/storage/Download" "$W/storage/Play-Detach" "$W/root" "$W/data"
        : >"$W/said/calls"
        echo "package:com.example.old  installer=com.android.vending" >"$W/pm.txt"
        echo com.example.app >"$W/data/detach.list"
        touch -d @1700000000 "$W/data/detach.list"
        fake_proc "$W/memory" "$1" 7fd0600000
        sw_start
        sw_now
        sw_store_starts $((CM_BASE + t + ${2:-0}))
    }
    cm_noted() { grep -q '^su 2000 -c cmd notification post.*your Zygisk undid its hook' "$W/said/calls"; }
    cm_do_watchundone() { cm_watch reverted; sw_until 150 cm_noted; }
    cm_do_watchpoll() {
        : >"$W/no-inotifyd"
        cm_watch reverted
        sw_until 200 cm_noted
    }
    # cm_few <seconds>: a few checks in that time and no notification
    cm_few() {
        sw_pause "$1"
        n=$(sw_count check)
        [ "$n" -ge 1 ] && [ "$n" -le 8 ] && ! grep -q 'notification post' "$W/said/calls"
    }
    cm_do_watchquiet() { cm_watch hooked; cm_few 150; }
    # the result of such a start is not saved: its first minute does not end
    cm_do_watchahead() { cm_watch hooked 86400; cm_few 300; }
    for c in undone poll quiet ahead; do
        (
            W=$SW/$c
            "cm_do_watch$c"
            r=$?
            "$REAL_RM" -rf "${W:?}/mod"
            sw_event n "$W/app" last
            exit $r
        ) </dev/null >/dev/null 2>&1 &
        case $c in
            poll) echo "$! watcher without inotifyd, logging is off and the hook was undone after the Play Store started: the notification comes" ;;
            ahead) echo "$! watcher, logging is off and the Play Store started while the clock was a day ahead: a few checks and no more" ;;
            undone) echo "$! watcher, logging is off and the hook was undone after the Play Store started: the notification comes" ;;
            quiet) echo "$! watcher, logging is off and the hook is in place: no notification, a few checks and no more" ;;
        esac >>"$CM/cases"
    done
else
    sw_ticker=
    skipped "watcher with logging off ($SH has no read -t for a part of a second)"
fi

while read -r p n; do
    check "$n" case_right "$p" "$CM"
done <"$CM/cases"
rm -f "$SW/ticks"
[ -z "$sw_ticker" ] || wait "$sw_ticker"
if have pkill; then pkill -f "$SW/.*/mod/service.sh" 2>/dev/null; fi
"$REAL_CHMOD" -R u+rwX "$CM"

# ---------------------------------------------------------------------------
# src/zygisk/main.cpp: a whole start of the library in the Play Store. A
# Zygisk places the waiting hooks of all modules at once and answers for all
# of them: when one of another module fails, the hook of this module can be in
# its place all the same. Then the library stays and works; it is unloaded only
# when its own hook is not there. The real main.cpp is built with the host C++
# compiler and stand-ins of the Android headers (tests/native_hook.cpp says
# more), then the real command reads the log and the status file of such a
# start. The module build is untouched.
# ---------------------------------------------------------------------------

if have c++; then
    NH=$WORK/native-hook
    mkdir -p "$NH/inc/android" "$NH/32"
    cat >"$NH/inc/jni.h" <<'EOF2'
#pragma once
#include <stdint.h>
typedef int32_t jint;
typedef int64_t jlong;
typedef uint8_t jboolean;
struct _jobject {};
typedef _jobject *jobject;
typedef jobject jclass, jstring, jintArray, jobjectArray;
struct _jfieldID {};
typedef _jfieldID *jfieldID;
struct JNINativeMethod { const char *name; const char *signature; void *fnPtr; };
enum { JNI_FINE, JNI_NO_CLASS, JNI_NO_FIELD, JNI_ZERO };
struct JNIEnv {
    int mode;
    jint code;
    jclass FindClass(const char *) { return mode == JNI_NO_CLASS ? nullptr : reinterpret_cast<jclass>(8); }
    void ExceptionClear() {}
    jfieldID GetStaticFieldID(jclass, const char *, const char *) { return mode == JNI_NO_FIELD ? nullptr : reinterpret_cast<jfieldID>(8); }
    jint GetStaticIntField(jclass, jfieldID) { return mode == JNI_ZERO ? 0 : code; }
    void DeleteLocalRef(jobject) {}
    const char *GetStringUTFChars(jstring s, jboolean *) { return reinterpret_cast<const char *>(s); }
    void ReleaseStringUTFChars(jstring, const char *) {}
};
EOF2
    echo 'extern "C" int android_get_device_api_level();' >"$NH/inc/android/api-level.h"
    cat >"$NH/inc/android/log.h" <<'EOF2'
#pragma once
enum { ANDROID_LOG_VERBOSE = 2, ANDROID_LOG_DEBUG, ANDROID_LOG_INFO, ANDROID_LOG_WARN, ANDROID_LOG_ERROR, ANDROID_LOG_FATAL };
extern "C" int __android_log_print(int prio, const char *tag, const char *fmt, ...);
EOF2
    # The data folder of the rows ($WORK/case, see fresh) for the one of the
    # phone; the folder of the Play Store belongs to the user of the test
    mkdir -p "$NH/store"
    sed -e "s|\"/data/adb/play-detach/|\"$WORK/case/data/|g" -e "s|\"/data/user_de/0/com.android.vending\"|\"$NH/store\"|g" \
        "$ROOT/src/zygisk/main.cpp" >"$NH/main.cpp"
    cp "$ROOT/src/zygisk/zygisk.hpp" "$NH/zygisk.hpp"
    # nh_build <folder> [compiler flag]: the library as Android.mk builds it
    # (no C++ library: APP_STL is none), so that closing it removes it (g++
    # keeps a library with a unique symbol loaded)
    nh_build() {
        nh_unique=
        echo 'int x;' >"$NH/try.cpp"
        c++ -fno-gnu-unique -c -o "$NH/try.o" "$NH/try.cpp" >/dev/null 2>&1 && nh_unique=-fno-gnu-unique
        c++ $2 -std=c++20 -fPIC -shared -DBINDER -o "$1/libbinder.so" "$ROOT/tests/native_hook.cpp" &&
            c++ $2 $nh_unique -std=c++20 -fno-exceptions -fno-rtti -fno-threadsafe-statics -nostdinc++ -D_FILE_OFFSET_BITS=64 \
                -fPIC -shared -I "$NH/inc" -o "$1/library.so" "$NH/main.cpp" &&
            c++ $2 -std=c++20 -Wall -Wextra -D_FILE_OFFSET_BITS=64 -rdynamic -I "$NH/inc" -I "$NH" \
                -o "$1/native_hook" "$ROOT/tests/native_hook.cpp" -ldl
    }
    # nh_start <folder> <kind of start>: a start with the list of the fake phone
    nh_start() { "$1/native_hook" start "$1/libbinder.so" "$1/library.so" "$PD_DATA_DIR" "$LOGSTUB" "$2" >"$C/start" 2>&1; }
    nh_came() { [ "$(tail -n 1 "$C/start")" = "$1" ]; }
    # the self-check after a start and what the status says then
    nh_check() { PD_PROC=$C/noproc pd check && [ ! -s "$C/err" ]; }
    nh_hook() { grep -q "^hook=$1 at=[0-9]*\$" "$PD_DATA_DIR/hook"; }
    nh_says() { PD_PROC=$C/noproc pd status && [ ! -s "$C/err" ] && [ "$(tail -n 1 "$C/out")" = "$1" ]; }
    nh_notes() { grep -c '^su 2000 -c cmd notification post' "$WORK/calls.log"; }
    NH_ACTIVE="Active: the Play Store uses the current list."
    NH_PLT="Problem: the module could not start in the Play Store (step: plt)."
    stub logcat <<EOF2
[ -f "$LOGSTUB" ] && cat "$LOGSTUB"
exit 0
EOF2

    if nh_build "$NH" >"$NH/build.log" 2>&1; then
        fresh
        rm -f "$LOGSTUB"
        "$NH/native_hook" rows "$NH/libbinder.so" "$NH/library.so" "$PD_DATA_DIR" "$NH/log" >"$NH/out" 2>&1
        nrc=$?
        while read -r r n; do
            case "$r" in
                ok) ok "native start: $n" ;;
                FAIL) no "native start: $n" ;;
            esac
        done <"$NH/out"
        grep -q '^ok a start without an error, API 36: ' "$NH/out" || no "native start: test ran"
        [ "$nrc" = 0 ] || grep -q '^FAIL' "$NH/out" || no "native start: test ended with $nrc"

        # --- the command after such a start ---

        # nh_phone: three detached apps, the Play Store was not started yet
        nh_phone() {
            fresh
            rm -f "$LOGSTUB"
            pd add com.example.app com.example.other com.example.two
            : >"$WORK/calls.log"
        }
        nh_phone
        nh_start "$NH" clean
        check "self-check after a start without an error: the hook is in place, no notification" \
            all 'nh_came works' nh_check 'nh_hook "ok api=36"' '[ "$(nh_notes)" = 0 ]' 'nh_says "$NH_ACTIVE"'
        nh_phone
        nh_start "$NH" other
        check "self-check after another module's waiting hook failed: the hook is in place, no notification" \
            all nh_check 'nh_hook "ok api=36"' '[ "$(nh_notes)" = 0 ]'
        check "status after another module's waiting hook failed: active" nh_says "$NH_ACTIVE"
        for nh_kind in "missing:the hook was not placed" "both:the hook was not placed and another module's failed too"; do
            nh_phone
            nh_start "$NH" "${nh_kind%%:*}"
            check "self-check after ${nh_kind#*:}: the step is named, one notification" \
                all 'nh_came unloaded' nh_check nh_check 'nh_hook "plt api=0"' '[ "$(nh_notes)" = 1 ]' 'nh_says "$NH_PLT"'
        done
        # the start before, a while ago, could not place the hook
        nh_phone
        now=$(($(date +%s) - 100))
        echo "$now.100  root  1234  1234 E PlayDetach: PLT hook on IPCThreadState::transact failed" >"$LOGSTUB"
        echo "loaded=$now packages=3" >"$PD_DATA_DIR/status"
        nh_check
        nh_noted=$(nh_notes)
        nh_start "$NH" other
        check "self-check, the hook was not placed, then a start where only another module's failed: in place, the note is cleared" \
            all '[ "$nh_noted" = 1 ]' nh_check 'nh_hook "ok api=36"' '[ "$(nh_notes)" = 1 ]' '[ ! -e "$PD_DATA_DIR/notified" ]'

        # --- the same in a 32-bit process ---

        # a compiler can build them on a machine that cannot run them: without
        # arguments the test ends with 2
        if nh_build "$NH/32" -m32 >"$NH/build32.log" 2>&1 && { "$NH/32/native_hook" >/dev/null 2>&1; [ $? = 2 ]; }; then
            nh_phone
            nh_start "$NH/32" other
            check "32-bit process, another module's waiting hook fails: the module works" nh_came works
            nh_phone
            nh_start "$NH/32" clean
            check "32-bit process, a start without an error: the module works" nh_came works
            nh_phone
            nh_start "$NH/32" both
            check "32-bit process, the hook is not placed: the library is unloaded" nh_came unloaded
        else
            skipped "native start in a 32-bit process (c++ builds none here)"
        fi
    else
        sed 's/^/    /' "$NH/build.log"
        no "native start: the library built from main.cpp with the host compiler"
    fi
    rm -f "$LOGSTUB"
else
    skipped "native start (no c++)"
fi

# ---------------------------------------------------------------------------
# play-detach backup with an empty list (what stays as it is): the command saves
# the list it is told to save, also an empty one and over another file, and says so.
# Only the automatic backup is never replaced by an empty list, and a list that
# cannot be read is not an empty one. The WebUI's rows are in tests/webui.js.
# ---------------------------------------------------------------------------

# bk_saved <file> <number of apps> <names>: exit 0, only the line that tells it, and
# the file has a first line with that number and then the names, nothing else
bk_saved() {
    rc_is 0 && out_is "Saved $2 package(s) to $1" && [ ! -s "$C/err" ] &&
        sed -n 1p "$1" | grep -q "^# Play Detach backup, .*, $2 package(s)\$" && [ "$(sed 1d "$1")" = "$3" ]
}
bk_old='# Play Detach backup, 2001-02-03 04:05, 2 package(s)
com.example.old
com.example.older'
for bk_how in "cleared" "never made" "only comments and empty lines"; do
    fresh
    bk_f="$PD_STORAGE/Download/My list.txt"
    case "$bk_how" in
        cleared)
            pd add com.example.app
            pd clear
            ;;
        only*) printf '# com.example.app\r\n\n  \n' >"$PD_DATA_DIR/detach.list" ;;
    esac
    pd backup "$bk_f"
    rc=$?
    check "backup, empty list ($bk_how), a new file: saved with 0 packages, exit 0" bk_saved "$bk_f" 0 ""
    printf '%s\n' "$bk_old" >"$bk_f"
    pd backup "$bk_f"
    rc=$?
    check "backup, empty list ($bk_how), over a file: saved with 0 packages, exit 0" bk_saved "$bk_f" 0 ""
done
bk_f=$PD_STORAGE/Play-Detach/play-detach-backup.txt
pd backup
rc=$?
check "backup without a file, empty list: the default backup is saved with 0 packages, exit 0" bk_saved "$bk_f" 0 ""
pd add com.example.one
pd backup
rc=$?
check "backup without a file, one app: replaces the one with 0 packages, exit 0" bk_saved "$bk_f" 1 com.example.one
pd add com.example.two
pd backup
rc=$?
check "backup without a file, two apps: replaces the one with 1 package, exit 0" bk_saved "$bk_f" 2 "com.example.one
com.example.two"

# the automatic backup, by each command that leaves an empty list or finds one
fresh
bk_a=$PD_STORAGE/Play-Detach/play-detach-auto.txt
bk_kept() { rc_is 0 && [ "$(cat "$bk_a")" = "$bk_old" ] && [ ! -s "$C/err" ]; }
for bk_how in clear set "remove com.example.app" "autobackup on"; do
    printf 'com.example.app\n' >"$PD_DATA_DIR/detach.list"
    [ "$bk_how" != "autobackup on" ] || : >"$PD_DATA_DIR/detach.list"
    printf '%s\n' "$bk_old" >"$bk_a"
    # shellcheck disable=SC2086 # a command and its argument
    pd $bk_how
    rc=$?
    check "$bk_how, the list is empty then: the automatic backup stays" all bk_kept '[ -z "$(cat "$PD_DATA_DIR/detach.list")" ]'
done

# a list that cannot be read (tr fails) is not an empty one
printf 'com.example.app\n' >"$PD_DATA_DIR/detach.list"
bk_f=$PD_STORAGE/Download/b.txt
printf '%s\n' "$bk_old" >"$bk_f"
for bk_to in "$bk_f" "$PD_STORAGE/Download/new.txt"; do
    PATH="$STUBS/fail-tr:$PATH" pd backup "$bk_to"
    rc=$?
    case "$bk_to" in */b.txt) bk_how="over a file: it stays" ;; *) bk_how="a new file: none is made" ;; esac
    check "backup, the list cannot be read, $bk_how, exit 1, only an error" \
        all 'rc_is 1' '[ ! -s "$C/out" ]' 'err_has "Error: cannot read $PD_DATA_DIR/detach.list"' \
        '[ "$(cat "$bk_f")" = "$bk_old" ]' '[ "$(ls -A "$PD_STORAGE/Download")" = b.txt ]'
done

# ---------------------------------------------------------------------------
# What the module reports when the clock of the phone is wrong or set, and a
# start of the Play Store in which the library got no list.
#
# The library writes one line at each start that has a list: loaded=<clock>
# packages=<n> uptime=<seconds since the boot> boot_id=<of the running system>
# list=<inode>.<time> of the list it read. An older library writes the first two
# only. The clock can be put right after that: by the network some seconds after
# a boot, or by years when it was lost. The time since the boot, the id of the
# boot and the file of the list do not change with it.
#
# A start without a list (the root companion is gone) writes no report, only a
# line in the log. Lines are in the log in the order they came, whatever their
# times say, and none of them is left after a restart of the phone.
#
# Each case has its own folder, and all of them run at the same time. The real
# command runs with the stand-ins of the rows above ("same moment").
# ---------------------------------------------------------------------------

RP=$WORK/reports
mkdir -p "$RP/bin" "$RP/quiet"
RP_CLOCK=$(command -v date)
# (cat is built into mksh: the program is looked for in the folders of PATH)
RP_CAT=$(IFS=:; for d in $PATH; do [ ! -x "$d/cat" ] || { echo "$d/cat"; break; }; done)
RP_UID=$(sed -n 's/^Uid:[[:space:]]*\([0-9]*\).*/\1/p' /proc/$$/status)
read -r RP_BOOT </proc/sys/kernel/random/boot_id
RP_OTHER=6fd5a44b-35f4-4ad4-a9b9-6b9be13e1fe9 # the id of an earlier boot
# the Play Store that runs is the process in the file pid; its uid is that of the test
cat >"$RP/bin/pidof" <<'EOF2'
#!/bin/sh
[ -s "$CM_CASE/pid" ] || exit 1
cat "$CM_CASE/pid"
EOF2
printf '#!/bin/sh\necho "    versionCode=84021 minSdk=29 targetSdk=35"\necho "    versionName=44.1.20-31"\necho "    appId=%s"\n' "$RP_UID" >"$RP/bin/dumpsys"
# the clock is that many seconds ahead of the one of the test (file ahead)
cat >"$RP/bin/date" <<EOF2
#!/bin/sh
[ "\$*" = +%s ] && [ -s "\$CM_CASE/ahead" ] || exec $RP_CLOCK "\$@"
read -r a <"\$CM_CASE/ahead"
echo \$((\$($RP_CLOCK +%s) + a))
EOF2
# with the file sets-clock the clock is put forward while the log is read
cat >"$RP/bin/logcat" <<EOF2
#!/bin/sh
"$CM/bin/logcat" "\$@"
r=\$?
[ ! -s "\$CM_CASE/sets-clock" ] || cat "\$CM_CASE/sets-clock" >"\$CM_CASE/ahead"
exit \$r
EOF2
# no notification can be posted
for c in su cmd; do printf '#!/bin/sh\necho "%s: inaccessible or not found" >&2\nexit 127\n' "$c" >"$RP/quiet/$c"; done
"$REAL_CHMOD" 755 "$RP/bin"/* "$RP/quiet"/*

RP_CHANGED="The list changed, it applies when the Play Store opens."
RP_NEVER="The Play Store has not loaded the list yet."
RP_UPDATED="The Play Store was updated, the module is checked when it opens."
RP_NOLIST="Problem: the module could not start in the Play Store (step: list)."
RP_GOOD="active in Play Store, 1 package(s) detached, API 36"
RP_REFUSED="connectCompanion failed"
RP_CLOSED="could not read the detach list from the companion"

# rp_case <case> <name of the row>: runs rp_do_<case> with one detached app
rp_case() {
    (
        D=$RP/case-$1
        mkdir -p "$D/data" "$D/storage/Download" "$D/storage/Play-Detach" "$D/root" "$D/store" "$D/memory/none/sys/kernel/random"
        ln -s /proc/sys/kernel/random/boot_id "$D/memory/none/sys/kernel/random/boot_id"
        ln -s /proc/uptime "$D/memory/none/uptime"
        CM_PATH=$RP/bin
        CM_PROC=
        step=
        : >"$D/calls"
        cm_apps old
        echo com.example.app >"$D/data/detach.list"
        cm_time -7200 "$D/data/detach.list"
        "rp_do_$1"
        r=$?
        rp_closed
        echo "$r" >"$RP/ended-$1"
        exit $r
    ) </dev/null >"$RP/$1.log" 2>&1 &
    echo "$!:$1 $2" >>"$RP/cases"
}
rp_list() { cm_id "$D/data/detach.list"; }
rp_listed() { cm_time "$1" "$D/data/detach.list"; } # rp_listed <seconds from now>: when the list was saved
# rp_up: $up is the time since the boot, in whole seconds
rp_up() {
    read -r up _ </proc/uptime
    up=${up%.*}
}
# rp_line <fields>: the report, and the self-check of that start (step $step,
# ok without it, none: not made yet)
rp_line() {
    echo "loaded=$at packages=1${1:+ $1}" >"$D/data/status"
    [ "$step" = none ] || echo "hook=${step:-ok} api=36 at=$at" >"$D/data/hook"
}
# rp_report <clock, seconds from now> [<seconds since that start> [<id of the
# boot> [<list it read>]]]: the last start with a list
rp_report() {
    rp_up
    at=$(($(date +%s) + $1))
    rp_line "uptime=$((up - ${2:-0})) boot_id=${3:-$RP_BOOT} list=${4:-$(rp_list)}"
}
rp_old() { at=$(($(date +%s) + $1)) && rp_line; } # the same by an older library
# rp_log <I|E> <time> <text> [<uid>]: a line as logcat -v epoch -v uid prints it
rp_log() { printf '%19s.467 %5s  1234  1234 %s PlayDetach: %s\n' "$2" "${4:-root}" "$1" "$3" >>"$D/log"; }
# the Play Store starts and runs on (a sleep stands for it); $began: when, since the boot
rp_runs() {
    sleep 60 &
    echo $! >"$D/pid"
    read -r l <"/proc/$!/stat"
    # shellcheck disable=SC2086 # the fields of the line
    set -- $l
    began=$((${22} / 100))
}
rp_closed() {
    [ ! -s "$D/pid" ] || kill "$(cat "$D/pid")"
    : >"$D/pid"
}
rp_store() { echo "code=84021 name=44.1.20-31 changed=$(($(date +%s) + $1)) uid=$RP_UID" >"$D/data/store"; } # updated then
# rp_says <text>: that is the last line of status, and nothing went wrong
rp_says() {
    cm_pd status && [ ! -s "$D/err" ] && [ "$(tail -n 1 "$D/out")" = "$1" ] || {
        cat "$D/out" "$D/err" "$D/data/status"
        return 1
    }
}
rp_active() { rp_says "$CM_ACTIVE" && cm_out not_loaded=0 && cm_out hook=ok; }
rp_changed() { rp_says "$RP_CHANGED" && cm_out not_loaded=0; }
rp_unloaded() { rp_says "$BO_NOTLOADED" && cm_out not_loaded=1; }
# neither active nor an alarm: a start of the Play Store is waited for
rp_waits() { { rp_says "$RP_NEVER" || rp_says "$RP_CHANGED"; } && cm_out not_loaded=0; }

# --- the list was saved while the clock was ahead, then the clock was put right ---

rp_ahead() { rp_listed "$1" && rp_report 0 && rp_active && rp_active; }
rp_do_aheadhour() { rp_ahead 3600; }
rp_case aheadhour "status, the list was saved with the clock an hour ahead, the Play Store started since: active, on every call"
rp_do_aheadmonth() { rp_ahead 2592000; }
rp_case aheadmonth "status, the list was saved with the clock 30 days ahead, the Play Store started since: active, on every call"
rp_do_aheadruns() { rp_listed 2592000 && rp_runs && rp_report 0 && rp_active && rp_closed && rp_active; }
rp_case aheadruns "status, the list was saved with the clock ahead, the Play Store started since and runs, then it is closed: active"
rp_do_aheadlater() { rp_listed -30 && rp_report -60 60 && rp_active; }
rp_case aheadlater "status, the clock comes to the time the list was saved at, the Play Store started before: still active"
rp_do_aheadpast() {
    rp_listed 3600 && rp_runs && rp_report 0 || return 1
    echo 3700 >"$D/ahead"
    rp_active
}
rp_case aheadpast "status, the clock is put forward past the time the list was saved at, the Play Store runs: still active"
rp_do_aheadlost() { rp_listed 2592000 && rp_report -60 60 && rp_runs && rp_unloaded; }
rp_case aheadlost "status, a list saved with the clock ahead was in use, the Play Store runs now without the module: not loaded"
rp_do_aheadlostboot() { rp_listed 2592000 && rp_report -86400 0 "$RP_OTHER" && rp_runs && rp_unloaded; }
rp_case aheadlostboot "status, the same after a restart of the phone: not loaded"

# --- the list is another one than the one that was read, whatever its time says ---

# rp_samesecond <command...>: the list is saved, the Play Store starts and the
# list is changed, all of it in one second
rp_samesecond() {
    echo com.example.other >"$D/in.txt"
    rp_up
    at=$(($(date +%s) - 60))
    touch -d "@$at" "$D/data/detach.list"
    rp_line "uptime=$((up - 60)) boot_id=$RP_BOOT list=$(rp_list)"
    rp_active || return 1
    cm_pd "$@" && touch -d "@$at" "$D/data/detach.list" && rp_changed && rp_report 0 && rp_active
}
rp_do_sameadd() { rp_samesecond add com.example.other; }
rp_case sameadd "status, the list was changed, read and changed again in one second: it applies when the Play Store opens"
rp_do_samerestore() { rp_samesecond restore "$D/in.txt"; }
rp_case samerestore "status, a backup was restored in the second the list was read: it applies when the Play Store opens"
rp_do_olderfile() {
    rp_report -60 60
    echo com.example.other >"$D/data/new"
    cm_time -86400 "$D/data/new"
    "$REAL_MV" -f "$D/data/new" "$D/data/detach.list"
    rp_changed && rp_report 0 && rp_active
}
rp_case olderfile "status, a list with an older time was put in place: it applies when the Play Store opens, active after its start"

# --- what stays: a list that was not read yet ---

# rp_unread <time of the changed list>: the Play Store read the list before that
rp_unread() { rp_report -60 60 && cm_pd add com.example.other && rp_listed "$1"; }
rp_do_unreadclosed() { rp_unread 3600 && rp_changed && rp_unread 2592000 && rp_changed; }
rp_case unreadclosed "status, the list was changed with the clock ahead, the Play Store did not start since: it applies when it opens"
rp_do_unreadruns() { rp_runs && rp_report 0 && cm_pd add com.example.other && rp_listed 3600 && rp_changed; }
rp_case unreadruns "status, the list was changed with the clock ahead, the Play Store runs on with the old one: it applies when it opens"
rp_do_unreadempty() { rp_unread 3600 && rp_runs && rp_changed; }
rp_case unreadempty "status, the list was changed with the clock ahead, the Play Store runs since it was empty: no alarm, it applies when it opens"
rp_do_unreadboot() { rp_report -86400 0 "$RP_OTHER" && cm_pd add com.example.other && rp_listed 3600 && rp_waits; }
rp_case unreadboot "status, the list was changed with the clock ahead, then the phone was restarted: the list is not in force yet"
rp_do_unreadnever() { rp_listed 3600 && rp_says "$RP_NEVER" && cm_out not_loaded=0; }
rp_case unreadnever "status, the list was saved with the clock ahead and no start was ever reported: not loaded yet"
for s in -1 0 1 2; do
    eval "rp_do_unread$((s + 1))() { rp_unread $s && rp_changed; }"
    rp_case unread$((s + 1)) "status, the list was changed a minute after it was read, its time $s s from now: it applies when the Play Store opens"
done

# rp_waitsthen <command...>: after it the list waits for a start, then it is in use
rp_waitsthen() {
    rp_listed -300
    rp_report -60 60
    rp_active && "$@" && rp_changed && rp_report 0 && rp_active
}
printf 'com.example.app\ncom.example.other\n' >"$RP/other.txt"
printf 'com.example.app\n' >"$RP/same.txt"
rp_do_restoreother() { rp_waitsthen cm_pd restore "$RP/other.txt"; }
rp_case restoreother "status after restore of another list: it applies when the Play Store opens, active after its start"
rp_do_importother() { rp_waitsthen cm_pd import "$RP/other.txt"; }
rp_case importother "status after import of one more app: it applies when the Play Store opens, active after its start"
rp_do_byhand() { rp_waitsthen eval 'echo com.example.other >>"$D/data/detach.list"'; }
rp_case byhand "status, the list was edited by hand: it applies when the Play Store opens, active after its start"
rp_do_touched() { rp_waitsthen touch "$D/data/detach.list"; }
rp_case touched "status, the file of the list was touched: it applies when the Play Store opens, active after its start"
rp_do_rewritten() { rp_waitsthen eval 'cat "$RP/same.txt" >"$D/data/detach.list"'; }
rp_case rewritten "status, the list was written over with the same apps: it applies when the Play Store opens, active after its start"
rp_do_unchanged() {
    rp_listed 3600
    rp_old 7200 && rp_active || return 1
    rp_listed -300
    rp_report -60 60
    before=$(rp_list)
    for c in "backup $D/storage/Download/b.txt" "restore $RP/same.txt" "import $RP/same.txt" "add com.example.app" "remove com.example.none"; do
        # shellcheck disable=SC2086 # a command and its argument
        cm_pd $c && rp_active || { echo "after $c"; return 1; }
    done
    [ "$(rp_list)" = "$before" ]
}
rp_case unchanged "status after backup, and after restore, import, add and remove that change nothing: active, the file of the list stays"

# --- the clock is put forward after the Play Store started ---

# rp_forward <seconds> [<how long after the start the update of the Play Store seems to be>]
rp_forward() {
    rp_listed -172800
    rp_runs
    rp_up
    at=$(($(date +%s) - up + began - $1))
    [ -z "$2" ] || rp_store $((at + $2 - $(date +%s)))
    rp_line "uptime=$began boot_id=$RP_BOOT list=$(rp_list)"
    rp_active && rp_active
}
rp_do_forward7() { rp_forward 7; }
rp_case forward7 "status, the clock is put forward by some seconds after the Play Store started: active, on every call"
rp_do_forward600() { rp_forward 600; }
rp_case forward600 "status, the clock is put forward by 10 minutes after the Play Store started: active, on every call"
rp_do_forwardyears() { rp_forward 1577880000; }
rp_case forwardyears "status, the clock is put forward by 50 years after the Play Store started: active, on every call"
rp_do_forwardupdate() { rp_forward 600 300; }
rp_case forwardupdate "status, the clock is put forward by 10 minutes, the Play Store was updated at a time between the two: active"
rp_do_forwardupdateyears() { rp_forward 1577880000 1500000000; }
rp_case forwardupdateyears "status, the clock is put forward by 50 years, the Play Store was updated at a time between the two: active"
# the time of the boot is worked out in whole seconds and can differ by one from look to look
rp_do_nextsecond() {
    lo=
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        rp_up
        at=$(($(date +%s) - up))
        [ -n "$lo" ] && [ "$at" -ge "$lo" ] || lo=$at
        sleep 0.1
    done
    at=$((lo + up - 60)) # the earlier one of the two
    rp_line "uptime=$((up - 60)) boot_id=$RP_BOOT list=$(rp_list)"
    echo "code=84021 name=44.1.20-31 changed=$((at + 1)) uid=$RP_UID" >"$D/data/store"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        rp_says "$RP_UPDATED" && cm_out list_loaded=0 || return 1
        sleep 0.1
    done
}
rp_case nextsecond "status, the Play Store was updated in the second after its last start: it was updated, on every call"
rp_do_forwardended() { rp_up && rp_listed -$((up + 90000)) && rp_report -$((up + 3600)) 5 && rp_active && rp_active; }
rp_case forwardended "status, the Play Store reported and was closed, then the clock is put forward past the length of this boot: active"
# the self-check reads the log at the first look, which can take seconds
rp_do_forwardlog() {
    rp_runs
    step=none
    rp_report 0
    rp_log I "$at" "$RP_GOOD"
    echo 600 >"$D/sets-clock"
    rp_active
}
rp_case forwardlog "status, the clock is put forward while the log is read: active"

# --- a report from before a restart of the phone, its time later than the boot ---

rp_otherboot() { for u in 0 "$up" 99999999; do rp_line "uptime=$u boot_id=$RP_OTHER list=$(rp_list)" && "$@" || return 1; done; }
rp_do_bootafter() { rp_up && at=$(($(date +%s) - 5)) && rp_otherboot rp_waits; }
rp_case bootafter "status, a report from before the restart with a time after it: the list is not in force yet"
rp_do_bootahead() { rp_up && at=$(($(date +%s) + 3600)) && rp_otherboot rp_waits; }
rp_case bootahead "status, a report from before the restart, made with the clock ahead: the list is not in force yet"
rp_do_bootaheadruns() { rp_runs && rp_up && at=$(($(date +%s) + 3600)) && rp_otherboot rp_unloaded; }
rp_case bootaheadruns "status, a report from before the restart, made with the clock ahead, the Play Store runs without the module: not loaded"

# --- what stays: the time of the report ---

rp_do_bootbefore() { rp_up && at=$(($(date +%s) - up - 3600)) && rp_otherboot rp_waits && rp_runs && rp_otherboot rp_unloaded; }
rp_case bootbefore "status, a report from before the restart with a time before it: not in force yet, not loaded when the Play Store runs"
rp_do_lost() { rp_report -60 60 && rp_runs && rp_unloaded; }
rp_case lost "status, the Play Store runs without the module, it reported a minute before: not loaded"
rp_do_lostforward() { rp_report -3660 60 && rp_runs && rp_unloaded; }
rp_case lostforward "status, the clock was put forward, then the Play Store started without the module: not loaded"
# the report is that many seconds older than the process that runs
rp_before() {
    rp_runs
    rp_up
    at=$(($(date +%s) - up + began - $1))
    rp_line "uptime=$((began - $1)) boot_id=$RP_BOOT list=$(rp_list)"
}
rp_do_before3() { rp_before 3 && rp_active; }
rp_case before3 "status, the report is 3 s older than the start of the process that runs: active"
rp_do_before8() { rp_before 8 && rp_unloaded; }
rp_case before8 "status, the report is 8 s older than the start of the process that runs: not loaded"
rp_do_back() { rp_runs && rp_report 3600 && rp_active && rp_closed && rp_active; }
rp_case back "status, the clock is put back by an hour after the Play Store started: active, also once it is closed"
rp_do_backupdate() { rp_runs && rp_report 3600 && rp_store 1800 && rp_active && rp_closed && rp_active; }
rp_case backupdate "status, the Play Store was updated and then started with the clock ahead, the clock is put back: active, also once it is closed"
rp_do_updated() { rp_report -60 60 && rp_store -20 && rp_says "$RP_UPDATED" && rp_report -3660 60 && rp_says "$RP_UPDATED" && rp_report 0 && rp_active; }
rp_case updated "status, the Play Store was updated after its last start, the clock right or put forward: that is said, active after the next start"

# --- what stays: a report with fields missing, or more than are known ---

rp_do_noboot() {
    rp_up
    for f in "uptime=$up list=$(rp_list)" "boot_id=$RP_BOOT list=$(rp_list)" "list=$(rp_list)" "next=1 more=a.b/c"; do
        rp_closed
        at=$(date +%s)
        rp_line "$f" && rp_active || return 1
        at=$((at - up - 3600))
        rp_line "$f" && rp_waits && rp_runs && rp_unloaded || return 1
    done
}
rp_case noboot "status, a report without the time since the boot or the id of the boot: its time of the clock counts, as before"
rp_do_noid() {
    mkdir "$D/module"
    sed 's|[^ "<]*/sys/kernel/random/boot_id|/nonexistent/boot_id|g' "$ROOT/module/play-detach" >"$D/module/play-detach"
    cm_pd() { (ROOT=$D && cm_exec "$@"); }
    rp_report 0 && rp_active || return 1
    rp_up
    rp_report -$((up + 3600)) && rp_waits && rp_runs && rp_unloaded
}
rp_case noid "status, the id of the running boot cannot be read: the report's time of the clock counts, as before"
rp_do_older() {
    rp_old -60 && rp_active && cm_out loaded_packages=1 && cm_out "loaded=$at" || return 1
    touch -d "@$((at + 1))" "$D/data/detach.list" && rp_changed && touch -d "@$at" "$D/data/detach.list" && rp_active || return 1
    rp_runs && rp_old 0 && rp_active
}
rp_case older "status, a report of an older library: read as before"

# --- a start of the Play Store that got no list: only the log knows ---

# a start that works, that many seconds from now, and its self-check
rp_good() {
    step=none
    rp_report "${1:-0}"
    step=
    rp_log I "$at" "$RP_GOOD"
    cm_pd check && grep -q '^hook=ok ' "$D/data/hook"
}
rp_failed() { rp_log E "$(($(date +%s) + ${2:-0}))" "$1"; } # rp_failed <text> [<seconds from now>]
rp_step_notes() { cm_notes "$1" && [ "$(grep -c '^su 2000 -c cmd notification post.*(step: list)' "$D/calls")" = "$1" ]; }
# rp_told <n>: the status names the failed step, that many notifications were posted
rp_told() { rp_says "$RP_NOLIST" && cm_out hook=list && rp_step_notes "$1"; }
rp_scan() { cm_pd scan && [ ! -s "$D/err" ] && cm_out "Scan done, auto-detach is off" || { cat "$D/out" "$D/err"; return 1; }; }
for c in check scan; do
    for t in refused closed; do
        [ "$t" = refused ] && l=$RP_REFUSED n="refuses the connection" || l=$RP_CLOSED n="ends without an answer"
        eval "rp_do_$t$c() { rp_good -60 && rp_active && cm_notes 0 && rp_failed '$l' && cm_pd $c && rp_told 1; }"
        rp_case $t$c "$c, the Play Store started again and the root companion $n: the failed step, one notification"
    done
done
rp_do_failedruns() { rp_good -60 && rp_runs && rp_failed "$RP_CLOSED" && cm_pd scan && rp_told 1 && rp_closed && rp_told 1; }
rp_case failedruns "scan, the Play Store runs since a start without a list: the failed step, also once it is closed"
rp_do_failedagain() {
    rp_good -60 && rp_failed "$RP_CLOSED" && cm_pd check && rp_told 1 || return 1
    sleep 1 # the next report has another time
    rp_good && rp_active && [ ! -e "$D/data/notified" ] && rp_step_notes 1 || return 1
    rp_failed "$RP_CLOSED" && cm_pd check && rp_told 2
}
rp_case failedagain "check, a start without a list, a good one, and one without a list again: active in between, notified for each"
rp_do_tenscans() { rp_good -60 && rp_failed "$RP_REFUSED" && for i in 1 2 3 4 5 6 7 8 9 10; do rp_scan || return 1; done && rp_told 1; }
rp_case tenscans "ten scans after a start without a list: one notification"
rp_do_failedahead() { rp_good 3600 && rp_failed "$RP_CLOSED" && rp_scan && rp_told 1; }
rp_case failedahead "scan, a good start with the clock ahead, the clock is put right, then a start without a list: the failed step, one notification"
rp_do_failedback() { rp_good -60 && rp_failed "$RP_CLOSED" -86400 && rp_scan && rp_told 1; }
rp_case failedback "scan, a good start, a start without a list with the clock put back for it: the failed step, one notification"
rp_do_failedboot() { rp_good -60 && : >"$D/log" && rp_report -86400 0 "$RP_OTHER" && rp_failed "$RP_REFUSED" && rp_scan && rp_told 1; }
rp_case failedboot "scan, a good start, a restart of the phone, then a start without a list: the failed step, one notification"
rp_do_failednew() {
    cm_pd autodetach on && rp_good -60 && rp_failed "$RP_CLOSED" && cm_apps old new || return 1
    cm_pd scan && cm_out "Detached automatically: com.example.new" && cm_out "Scan done, auto-detach is on" && cm_has new || return 1
    cm_pd status && cm_out hook=list && cm_notes 2 && grep -q 'notification post.*(step: list)' "$D/calls"
}
rp_case failednew "a scan that detaches a new app after a start without a list: the app is detached and the failed step is said"

# --- what stays: the scan and the self-check ---

rp_do_newsold() {
    rp_failed "$RP_CLOSED" -600 && rp_good -60 && rp_scan && cm_pd check && rp_active && cm_notes 0
}
rp_case newsold "scan and check, a start without a list and then a good one: active, no notification"
rp_do_newsoldahead() { rp_failed "$RP_CLOSED" 3600 && rp_good -60 && rp_scan && cm_pd check && rp_active && cm_notes 0; }
rp_case newsoldahead "scan and check, a start without a list with the clock ahead and then a good one: active, no notification"
rp_do_newsother() {
    rp_scan && rp_good -60 && rp_log E "$(date +%s)" "$RP_CLOSED" 10999 && rp_scan && cm_pd check && rp_active && cm_notes 0
}
rp_case newsother "scan and check, another app wrote such a line in the log: active, no notification"
rp_do_newslost() {
    rp_good -60 || return 1
    : >"$D/log"
    rp_scan && cm_pd check && rp_active && cm_notes 0 || return 1
    : >"$D/no-logd"
    rp_scan && cm_pd check && rp_active && cm_notes 0
}
rp_case newslost "scan and check, the log lost its lines, then it cannot be read: active, no notification"
rp_do_keptundone() {
    step=reverted
    rp_report -60 60
    echo reverted >"$D/data/notified"
    rp_log I "$at" "$RP_GOOD"
    rp_scan && cm_pd check && rp_says "$CM_UNDONE" && cm_out hook=reverted && cm_notes 0
}
rp_case keptundone "scan and check, the hook was undone in the last start, the Play Store is closed: that is still said, no second notification"
rp_do_keptstep() {
    step=plt
    rp_old -60
    echo plt >"$D/data/notified"
    rp_scan && cm_pd check && rp_says "Problem: the module could not start in the Play Store (step: plt)." && cm_notes 0
}
rp_case keptstep "scan and check, a failed step that an older version saved and told: still said, no second notification"
rp_do_cleared() { rp_good -60 && cm_pd clear && rp_failed "$RP_REFUSED" && rp_scan && cm_pd check && cm_notes 0 && rp_says "No app is detached."; }
rp_case cleared "scan and check, no app is detached and a start got no list: no notification, no app is detached"
rp_do_clearedlater() {
    rp_good -60 && rp_failed "$RP_REFUSED" && rp_scan && cm_notes 1 && rp_says "$RP_NOLIST" || return 1
    cm_pd clear && rp_says "No app is detached." && rp_scan && cm_pd check && cm_notes 1 && rp_says "No app is detached."
}
rp_case clearedlater "a start got no list and that was told, then every app is re-attached: no app is detached"
rp_do_unreadlist() {
    rp_good -60 && rp_failed "$RP_REFUSED" && rp_scan && rp_says "$RP_NOLIST" || return 1
    CM_PATH=$CM/fail-tr:$CM_PATH
    ! cm_pd status && cm_out hook=list && [ "$(tail -n 1 "$D/out")" = "$RP_NOLIST" ]
}
rp_case unreadlist "status, a start got no list and now the list cannot be read: exit 1, the failed step is still said"
rp_do_comment() {
    rp_good -60 && printf '# com.example.app\n\n' >"$D/data/detach.list" || return 1
    rp_failed "$RP_CLOSED" && rp_scan && cm_pd check && cm_notes 0 && rp_says "No app is detached."
}
rp_case comment "scan and check, the list has only a comment and a start got no list: no notification, no app is detached"
rp_do_young() { step=none && rp_report 0 && rp_scan && [ ! -e "$D/data/hook" ] && cm_notes 0; }
rp_case young "scan right after a start, its line is not in the log yet: nothing is saved, no notification"
rp_do_none() { rp_scan && cm_notes 0 && [ ! -e "$D/data/hook" ] && rp_says "$RP_NEVER"; }
rp_case none "scan, no start was ever reported: done, no notification"
rp_do_scanfails() {
    cm_apps && rp_good -60 && rp_failed "$RP_CLOSED"
    before=$(cat "$D/data/detach.list")
    for i in 1 2; do
        ! cm_pd scan && [ ! -s "$D/out" ] && grep -qxF "Error: the scan could not finish, try again" "$D/err" || return 1
    done
    [ "$(cat "$D/data/detach.list")" = "$before" ] && cm_clean
}
rp_case scanfails "a scan that cannot read the apps, after a start without a list: exit 1 with its error, the list stays"
rp_do_scanfailsgood() { cm_apps && rp_good -60 && ! cm_pd scan && [ ! -s "$D/out" ] && grep -qxF "Error: the scan could not finish, try again" "$D/err" && rp_active; }
rp_case scanfailsgood "a scan that cannot read the apps, after a good start: exit 1 with its error, active"
rp_do_scanmute() { rp_good -60 && rp_failed "$RP_CLOSED" && CM_PATH=$RP/quiet:$RP/bin && rp_scan && rp_scan; }
rp_case scanmute "a scan after a start without a list, no notification can be posted: done, exit 0, no error"
rp_do_scanbusy() { rp_good -60 && rp_failed "$RP_CLOSED" && cm_lock scan 0 && id=$(cm_id "$L") && cm_refused; }
rp_case scanbusy "a scan while another one runs, after a start without a list: refused, exit 1, the lock stays"
rp_do_looks() {
    rp_good -60 || return 1
    n=$(cm_log_reads)
    for i in 1 2 3 4 5; do rp_active || return 1; done
    [ "$(cm_log_reads)" = "$n" ]
}
rp_case looks "status once the self-check of a start is saved: the slow log is not read again"
# the status file cannot be read, not by a cat that fails nor by its rights
case "$(id -u) $("$SH" -c 'command -v cat')" in
    "0 /"* | [!0]*)
        rp_do_unreadable() {
            cm_pd autodetach on && rp_good -60 && cm_apps old new || return 1
            mkdir "$D/bin"
            printf '#!/bin/sh\nfor a; do [ "$a" != "%s" ] || { echo "cat: $a: Input/output error" >&2; exit 1; }; done\nexec %s "$@"\n' \
                "$D/data/status" "$RP_CAT" >"$D/bin/cat"
            "$REAL_CHMOD" 755 "$D/bin/cat"
            "$REAL_CHMOD" 000 "$D/data/status"
            CM_PATH=$D/bin:$RP/bin
            cm_pd scan && cm_out "Scan done, auto-detach is on" && cm_has new && grep -qx com.example.new "$D/data/seen.list" && cm_clean &&
                ! grep -q '(step: ' "$D/calls"
        }
        rp_case unreadable "scan, the status file cannot be read: the new app is detached, done, exit 0" ;;
    *) skipped "scan, the status file cannot be read (root may read everything)" ;;
esac

# --- the same with the real library ---
# main.cpp as the module has it, with the start of a process from the rows above
# ("native start"). Its files are looked for in the folder it is started in, so
# each case has its own; there, boot_id is that of the phone.

if have c++ && [ -x "$NH/native_hook" ]; then
    sed -e 's|"/data/adb/play-detach/|"data/|g' -e 's|"/data/user_de/0/com.android.vending"|"store"|g' \
        -e 's|"/proc/sys/kernel/random/boot_id"|"boot_id"|g' "$ROOT/src/zygisk/main.cpp" >"$RP/main.cpp"
    cp "$ROOT/src/zygisk/zygisk.hpp" "$RP/zygisk.hpp"
    if c++ $nh_unique -std=c++20 -fno-exceptions -fno-rtti -fno-threadsafe-statics -nostdinc++ -D_FILE_OFFSET_BITS=64 \
        -fPIC -shared -I "$NH/inc" -o "$RP/library.so" "$RP/main.cpp" >"$RP/build.log" 2>&1; then
        # rl_start <kind of start> <works|unloaded> [<seconds the clock is ahead>
        # [<id of the boot>]]: the phone slept for an hour since its boot
        rl_start() {
            [ "$4" = none ] || echo "${4:-$RP_BOOT}" >"$D/boot_id"
            (cd "$D" && PD_TEST_CLOCK=${3:-0} PD_TEST_SLEPT=3600 "$NH/native_hook" start "$NH/libbinder.so" "$RP/library.so" "$D/data" "$D/log" "$1") >"$D/start"
            [ "$(tail -n 1 "$D/start")" = "$2" ] || { cat "$D/start"; return 1; }
        }
        rl_list() { printf 'com.example.app\ncom.example.other\ncom.example.two\n' >"$D/data/detach.list" && rp_listed "$1"; }
        rl_good() { rl_list "${1:--7200}" && rl_start clean works "$2" "$3"; }

        rl_forward() { rp_runs && rl_good -172800 "-$1" && cm_pd check && rp_active && rp_active; }
        rp_do_libforward() { rl_forward 600; }
        rp_case libforward "a start of the library, then the clock is put forward by 10 minutes: active"
        rp_do_libforwardyears() { rl_forward 1577880000; }
        rp_case libforwardyears "a start of the library, then the clock is put forward by 50 years: active"
        rp_do_libahead() { rl_good 2592000 && cm_pd check && rp_active && rp_runs && rl_start clean works && rp_active; }
        rp_case libahead "a start of the library with a list saved 30 days ahead of the clock: active"
        rp_do_libsame() {
            rl_good 0 && cm_pd check && at=$(stat -c %Y "$D/data/detach.list") || return 1
            cm_pd remove com.example.two && touch -d "@$at" "$D/data/detach.list" && rp_changed
        }
        rp_case libsame "the list is saved, read by a start of the library and changed in the same second: it applies when the Play Store opens"
        rp_do_libboot() { rp_runs && rl_good -172800 3600 "$RP_OTHER" && cm_pd check && rp_unloaded && rp_closed && rp_waits; }
        rp_case libboot "a start of the library with the clock ahead, then a restart of the phone: not in force yet, not loaded when the Play Store runs"
        for t in refused closed; do
            [ "$t" = refused ] && n="refuses the connection" || n="ends without an answer"
            eval "rp_do_lib$t() { rl_good && cm_pd check && rp_active && rl_start $t unloaded && cm_pd scan && rp_told 1; }"
            rp_case lib$t "a good start of the library, then one where the root companion $n, and a scan: the failed step, one notification"
        done

        # what stays
        rp_do_libgood() {
            rl_good -60 && read -r l _ <"$D/data/status" && cm_pd check && rp_active && rp_scan && rp_active && cm_notes 0 || return 1
            cm_out "$l" && cm_out loaded_packages=3 && [ "$(wc -l <"$D/data/status")" = 1 ] && [ "$(stat -c %a "$D/data/status")" = 600 ] &&
                grep -q '^loaded=[0-9]* packages=3\( \|$\)' "$D/data/status" && grep -q "^hook=ok api=36 at=${l#loaded=}\$" "$D/data/hook"
        }
        rp_case libgood "a start of the library: one line with the time and the number of apps, active, no notification"
        rp_do_libnoid() { rl_good "" "" none && cm_pd check && rp_active && rp_runs && rl_start clean works "" none && rp_active; }
        rp_case libnoid "a start of the library that cannot read the id of the boot: active"
        rp_do_libbig() {
            awk 'BEGIN { for (i = 0; i < 1200; i++) printf "com.example.%060d\n", i }' >"$D/data/detach.list"
            rl_start clean unloaded && cm_pd check && rp_told 1
        }
        rp_case libbig "a start of the library with a list that is too big: the failed step, one notification"
        rp_do_libempty() { : >"$D/data/detach.list" && rl_start clean unloaded && [ ! -e "$D/data/status" ] && rp_says "No app is detached."; }
        rp_case libempty "a start of the library with an empty list: no report, no app is detached"
    else
        sed 's/^/    /' "$RP/build.log"
        no "reports: the library built from main.cpp with the host compiler"
    fi
else
    skipped "reports of the real library (no c++)"
fi

while read -r p n; do
    check "$n" case_right "$p" "$RP"
done <"$RP/cases"
"$REAL_CHMOD" -R u+rwX "$RP"

# ---------------------------------------------------------------------------
# Automatic detach: an app that was removed and installed again between two scans
# is a new app, though its name was there both times. The system tells it by the
# app id: an update keeps it, whoever installs it, an app that is installed again
# gets another one (it is not given out twice before the next start of the phone).
# An app of a card that is away and comes back keeps it as well.
#
# The phone is the one of the rows about the SD card: base and inside are installed
# inside, one and two on the card, all of them from files. The rows look at what a
# scan does (the list, its output, the log, the notification, its exit status) and
# at apps_changed of status, by which the WebUI knows that it has to look at the
# apps again.
# ---------------------------------------------------------------------------

"$REAL_RM" -f "$SD/cases"
# the notifications of the case; with PD_TEST_FAST a wait for a lock takes a tenth
# of its time
cat >"$SD/bin/su" <<'EOF'
#!/bin/sh
echo "su $*" >>"$PD_TEST_PHONE/calls"
EOF
cat >"$SD/bin/sleep" <<EOF
#!/bin/sh
[ -z "\$PD_TEST_FAST" ] || [ "\$1" != 0.1 ] || set -- 0.01
exec $CM_SLEEP "\$@"
EOF
"$REAL_CHMOD" 755 "$SD/bin/su" "$SD/bin/sleep"

# sd_again <name> [from <installer>]: removed and installed again, from a file if
# no other installer is named
sd_again() {
    set -- "$1" "$(awk -v p="com.example.$1" '$1 == p { print $3 }' "$D/apps")" "${3:-$SD_FILE}"
    sd_remove "$1" && sd_install "$2" "$1" from "$3"
}
# sd_change <name> <installer> <inside|card>: updated in place or moved, it keeps its id
sd_change() {
    sed "s/^\(com\.example\.$1\) [^ ]* [^ ]* /\1 $2 $3 /" "$D/apps" >"$D/apps.new" && "$REAL_MV" "$D/apps.new" "$D/apps"
    [ ! -e "$D/card" ] || sd_in
}
sd_notes() { [ "$(grep -c '^su .*notification post' "$D/calls")" = "$1" ]; }
# the log of the automatically detached apps, without its times
sd_logged() { [ "$(sed 's/^[0-9]* //' "$D/data/auto.log" 2>/dev/null | tr '\n' ' ')" = "$1" ]; }
sd_age() { touch -d @1000000000 "$D/data"/*; }
# sd_page <old|new>: does a scan tell the WebUI that the apps changed
sd_page() {
    sd_age
    sd_scan && sd_pd status || return 1
    if grep -qx apps_changed=1000000000 "$D/out"; then [ "$1" = old ]; else [ "$1" = new ] && grep -q '^apps_changed=[1-9]' "$D/out"; fi
}
# the files a scan must leave as they are when it cannot finish
sd_files() { cat "$D/data/seen.list" "$D/data/detach.list" 2>/dev/null; }
# sd_stopped [VAR=value...]: a scan with that ends with 1, the list and the seen apps
# stay as they were
sd_stopped() {
    before=$(sd_files)
    (
        for a; do export "$a"; done
        sd_pd scan
    )
    [ $? = 1 ] && [ "$(sd_files)" = "$before" ] && [ -z "$(ls -A "$D/data" | grep '\.tmp\.')" ]
}
# sd_old: what an older version left: automatic detach is on, the names of
# the apps that are installed now
sd_old() {
    : >"$D/data/auto-detach"
    sed -n 's/^\(com\.example\.[^ ]*\) .*/\1/p' "$D/apps" | "$REAL_SORT" >"$D/data/seen.list"
}
sd_many() { for i in 0 1 2 3; do sd_install inside "m${i}0" "m${i}1" "m${i}2" "m${i}3" "m${i}4" "m${i}5" "m${i}6" "m${i}7" "m${i}8" "m${i}9"; done; }

# --- removed and installed again between two scans ---

sd_do_quick() {
    sd_install inside shop from com.android.vending && sd_on && sd_again shop && sd_scan && sd_is shop &&
        grep -qx "Detached automatically: com.example.shop" "$D/out" && sd_logged "com.example.shop " && sd_notes 1 &&
        sd_scan && sd_is shop && sd_logged "com.example.shop " && sd_notes 1 && sd_clean
}
sd_case quick "an app of the Play Store removed and installed again from a file between two scans: detached, said and notified once"
sd_do_quickfile() { sd_on && sd_again base && sd_again inside from null && sd_scan && sd_is base inside; }
sd_case quickfile "apps from files removed and installed again between two scans, from a file and by adb: detached"
sd_do_quickcard() { sd_on && sd_again one && sd_scan && sd_is one; }
sd_case quickcard "an app on an SD card removed and installed again from a file between two scans: detached"
sd_do_quickon() {
    sd_pd add com.example.inside && sd_on && sd_again inside && sd_scan && sd_is inside &&
        grep -qx "Still detached: com.example.inside" "$D/out" && sd_logged "com.example.inside " && sd_notes 1
}
sd_case quickon "a detached app removed and installed again between two scans: still detached, and said so"
sd_do_quicktwice() {
    sd_on && sd_again inside && sd_scan && sd_is inside && sd_pd remove com.example.inside && sd_scan && sd_is &&
        sd_again inside && sd_scan && sd_is inside
}
sd_case quicktwice "an app installed again is detached, re-attached by hand, left alone, and detached when it is installed again once more"
sd_do_alike() {
    sd_install inside app app.pro appxpro app2 && sd_on && sd_again app.pro && sd_scan && sd_is app.pro &&
        sd_again app && sd_scan && sd_is app app.pro
}
sd_case alike "apps with names that look alike, one is removed and installed again between two scans: only that one is detached"
sd_do_together() {
    sd_install inside shop from com.android.vending && sd_on || return 1
    sd_again inside && sd_install inside new && sd_change base com.example.store inside && sd_again shop from com.android.vending && sd_scan && sd_is inside new
}
sd_case together "an app installed again, a new one, an update and one from the Play Store before the same scan: the first two are detached"
sd_do_users() {
    PD_TEST_PM_UID=users
    export PD_TEST_PM_UID
    sd_on && sd_again inside && sd_scan && sd_is inside || return 1
    PD_TEST_PM_UID=turned
    sd_again base && sd_scan && sd_is base inside
}
sd_case users "pm says the ids of two users, an app is removed and installed again between two scans: detached"
sd_do_storethen() {
    sd_pd autoskip add com.example.store && sd_on || return 1
    sd_again base from com.android.vending && sd_again inside from com.example.store && sd_scan && sd_is &&
        sd_again base && sd_again inside && sd_scan && sd_is base inside
}
sd_case storethen "apps installed again by the Play Store and a skipped installer, later from a file, each time between two scans: detached then"

# --- how many at once ---

sd_do_again5() { sd_install inside a b c && sd_on && for a in base inside a b c; do sd_again "$a"; done && sd_scan && sd_is a b base c inside; }
sd_case again5 "five apps removed and installed again between two scans: all are detached"
sd_do_again6() {
    sd_install inside a b c d && sd_on && for a in base inside a b c d; do sd_again "$a"; done && sd_scan && sd_is && sd_logged "skip 6 " &&
        sd_notes 1 && grep -q '6 new apps were installed at once' "$D/calls" && sd_scan && sd_is && sd_logged "skip 6 " && sd_notes 1
}
sd_case again6 "six apps removed and installed again between two scans: none is detached, one notification, also not later"
sd_do_mixed6() {
    sd_install inside a && sd_on && for a in base inside a; do sd_again "$a"; done && sd_install inside x y z && sd_scan && sd_is && sd_logged "skip 6 "
}
sd_case mixed6 "three new apps and three installed again before the same scan: six at once, none is detached"

# --- the scan cannot finish ---

sd_do_againbusy() {
    sd_on && sd_again inside && mkdir "$D/data/list.lock" && sd_stopped PD_TEST_FAST=1 && [ -d "$D/data/list.lock" ] &&
        rmdir "$D/data/list.lock" && sd_scan && sd_is inside
}
sd_case againbusy "an app installed again, the list is busy: exit 1, the seen apps stay, the next scan detaches it"
sd_do_againfull() {
    awk 'BEGIN { for (i = 1000; i < 3048; i++) print "com.example.f" i }' >"$D/data/detach.list"
    sd_on && sd_again inside && sd_stopped || return 1
    sed 1d "$D/data/detach.list" >"$D/list" && cat "$D/list" >"$D/data/detach.list"
    sd_scan && [ "$(wc -l <"$D/data/detach.list")" = 2048 ] && grep -qx com.example.inside "$D/data/detach.list"
}
sd_case againfull "an app installed again, the list is full: exit 1, the seen apps stay, the next scan with room detaches it"
if (trap '' XFSZ && ulimit -f 0) 2>/dev/null; then
    sd_do_againspace() { sd_on && sd_again inside && (trap '' XFSZ && ulimit -f 0 && sd_stopped) && sd_scan && sd_is inside; }
    sd_case againspace "an app installed again, no space left: exit 1, nothing changed, the next scan detaches it"
else
    skipped "an app installed again, no space left (no ulimit -f or trap XFSZ)"
fi
sd_do_againpm() { sd_on && sd_again inside && sd_stopped PD_TEST_PM_DOWN=1 && sd_stopped PD_TEST_PM_CUT=1 && sd_scan && sd_is inside; }
sd_case againpm "an app installed again, pm fails or its list is cut: exit 1, nothing changed, the next scan detaches it"
# sd_held: a scan that stops after it has read the installed apps ($p)
sd_held() {
    : >"$D/hold.wait"
    (
        PD_TEST_SORT_FLAG=$D/hold
        export PD_TEST_SORT_FLAG
        exec env PATH="$SD/bin:$STUBS:$PATH" PD_BB=1 PD_DATA_DIR="$D/data" PD_STORAGE="$D/storage" PD_FS_ROOT="$D/root" PD_PROC="$D/proc" \
            PD_TEST_PHONE="$D" PD_TEST_UUID="$SD_UUID" "$SH" "$ROOT/module/play-detach" scan >"$D/out" 2>"$D/err"
    ) &
    p=$!
    fo_until [ -e "$D/hold.reached" ]
}
sd_do_againwhile() {
    sd_on && sd_held && sd_again inside || return 1
    "$REAL_RM" -f "$D/hold.wait"
    wait "$p" && sd_scan && sd_is inside
}
sd_case againwhile "an app removed and installed again while a scan runs: the next scan detaches it"
sd_do_againended() {
    sd_on && sd_again inside && sd_held || return 1
    kill -TERM "$p"
    "$REAL_RM" -f "$D/hold.wait"
    wait "$p"
    [ $? = 1 ] && sd_clean && sd_scan && sd_is inside
}
sd_case againended "an app installed again, the scan is ended by a signal: the next scan detaches it"
# a command the scan uses fails for one scan
SD_TOOLS="awk cat cut grep mv sed sort tr"
for f in $SD_TOOLS; do
    if [ "$f" = grep ]; then failing "again-$f" "$f" "" 2; else failing "again-$f" "$f"; fi
done
sd_broken() ( # sd_broken <command>
    # the stand-ins of Android's commands go on with the real one
    PD_TEST_PATH=$PATH
    export PD_TEST_PATH
    STUBS=$STUBS/again-$1:$STUBS
    sd_pd scan
    cat "$D/out" >>"$D/said"
    :
)
sd_do_againtools() {
    sd_on || return 1
    for f in $SD_TOOLS; do
        sd_again inside && sd_broken "$f" && sd_scan && sd_is inside && sd_pd remove com.example.inside && sd_scan && sd_is || return 1
    done
}
sd_case againtools "an app installed again, a command of the scan fails once: it is detached by the next scan at the latest, nothing else is"

# --- autodetach on and off ---

sd_do_againon() { sd_on && sd_again inside && sd_pd autodetach on && sd_scan && sd_is inside; }
sd_case againon "an app installed again, then autodetach on is given again while it is on: the next scan detaches it"
sd_do_againoff() {
    sd_on && sd_pd autodetach off && sd_again inside && sd_pd autodetach on && sd_scan && sd_is && sd_again inside && sd_scan && sd_is inside
}
sd_case againoff "an app installed again while autodetach is off is not detached, installed again after it was turned on it is"

# --- the seen apps of an older version ---

sd_do_older() { sd_many && sd_old && sd_scan && sd_is && sd_again m17 && sd_again inside && sd_scan && sd_is inside m17; }
sd_case older "the seen apps of an older version: the first scan detaches nothing, an app installed again after it is detached"
sd_do_backolder() { sd_on && sd_old && sd_scan && sd_is && sd_again inside && sd_scan && sd_is inside; }
sd_case backolder "an older version was used for a while: the first scan after it detaches nothing, an app installed again after that is detached"
sd_do_olderaway() { sd_old && sd_out && sd_scan && sd_in && sd_scan && sd_is && sd_again one && sd_scan && sd_is one; }
sd_case olderaway "the seen apps of an older version, the SD card away at the first scan: an app on it installed again later is detached"

# --- the SD card is away and comes back ---

sd_do_shown() { sd_on && sd_out && sd_page new && sd_page old && sd_in && sd_page new && sd_page old && sd_none; }
sd_case shown "an SD card goes away and comes back: apps_changed of status changes each time, no app is detached"
sd_do_shownolder() { sd_old && sd_out && sd_scan && sd_in && sd_page new && sd_page old && sd_none; }
sd_case shownolder "the seen apps of an older version, the SD card away at the first scan: apps_changed changes when it is back"
# what a power loss leaves: a lock and a part of a temporary file
sd_loss() {
    mkdir "$D/data/scan.lock" && head -c 20 "$D/data/seen.list" >"$D/data/seen.list.tmp.77" && touch -d @1000000000 "$D/data/scan.lock"
}
sd_do_shownloss() { sd_on && sd_out && sd_scan && sd_loss && sd_in && sd_page new && sd_none; }
sd_case shownloss "a power loss while the SD card is away: apps_changed changes when it is back, no app is detached"
sd_do_cardagain() { sd_on && sd_out && sd_scan && sd_in && sd_again one && sd_scan && sd_is one; }
sd_case cardagain "an app installed again in the moment its SD card is back: detached, the others on the card are not"
# the id that counts is the one of the last scan that saw the app, not the one the
# system has for it while the card is away
sd_do_againout() { sd_on && sd_again one && sd_out && sd_scan && sd_is && sd_in && sd_scan && sd_is one; }
sd_case againout "an app on an SD card installed again, the card is away at the next scan: detached when the card is back"
sd_do_awaydump() {
    PD_TEST_PM_DUMP=$1
    export PD_TEST_PM_DUMP
    sd_on && sd_out && sd_again inside && sd_scan && sd_is inside && sd_in && sd_scan && sd_is inside
}
sd_do_awayempty() { sd_do_awaydump empty; }
sd_case awayempty "an app installed again while the SD card is away and the system's dump is empty: only that app is detached"
sd_do_awaycut() { sd_do_awaydump cut; }
sd_case awaycut "an app installed again while the SD card is away and the system's dump is cut off: only that app is detached"
sd_do_dumpgone() {
    PD_TEST_PM_DUMP=empty
    export PD_TEST_PM_DUMP
    sd_on && sd_remove inside && sd_scan && sd_is || return 1
    unset PD_TEST_PM_DUMP
    sd_install inside inside && sd_scan && sd_is inside
}
sd_case dumpgone "an app removed while the system's dump is empty and installed again from a file: detached"

# --- what stays: not a new app ---

sd_do_update() {
    sd_install inside shop from com.android.vending && sd_on && sd_change shop com.android.vending inside && sd_scan &&
        sd_change shop "$SD_FILE" inside && sd_change base com.android.vending inside && sd_change one null card && sd_scan &&
        sd_change base "$SD_FILE" inside && sd_scan && sd_none && sd_notes 0
}
sd_case update "apps updated in place, by the same installer or another: not detached"
sd_do_storeagain() {
    sd_pd autoskip add com.example.store && sd_on || return 1
    sd_again base from com.android.vending && sd_again inside from com.example.store && sd_again one from com.miui.backup && sd_scan && sd_none || return 1
    for a in "base inside" "inside inside" "one card"; do sd_change "${a% *}" "$SD_FILE" "${a#* }"; done
    sd_scan && sd_none && sd_notes 0
}
sd_case storeagain "apps installed again by the Play Store, a backup app and a skipped installer, then updated from a file: not detached"
sd_do_order() {
    seen_is() { [ "$(stat -c '%i %Y' "$D/data/seen.list")" = "$id" ]; }
    PD_TEST_PM_UID=users
    export PD_TEST_PM_UID
    sd_on && sd_age && id=$(stat -c '%i %Y' "$D/data/seen.list") && sd_scan && seen_is || return 1
    PD_TEST_PM_UID=turned PD_TEST_PM_TURNED=1
    export PD_TEST_PM_TURNED
    sd_scan && seen_is && sd_change base com.android.vending inside && sd_scan && seen_is || return 1
    sd_out && sd_scan && sd_age && id=$(stat -c '%i %Y' "$D/data/seen.list") && sd_scan && seen_is && sd_none
}
sd_case order "scans with nothing new, pm says the apps and the ids of the users in another order: the seen apps are not written"
sd_do_useronly() {
    for u in users turned other "" other users; do
        PD_TEST_PM_UID=$u
        export PD_TEST_PM_UID
        [ -e "$D/data/auto-detach" ] || sd_on || return 1
        sd_scan && sd_none || return 1
    done
}
sd_case useronly "apps that get or lose a second user: not detached"
sd_do_noids() {
    PD_TEST_PM_UID=none
    export PD_TEST_PM_UID
    sd_on && sd_scan && sd_none && [ "$(cat "$D/data/seen.list")" = "com.example.base
com.example.inside
com.example.one
com.example.two" ] && sd_install inside new && sd_scan && sd_is new
}
sd_case noids "pm says no ids: the seen apps are names only, a new app is detached, the others are not"
# cut of busybox up to 1.37 ends a line with a space when its last field is missing
sd_do_oldcut() {
    mkdir "$D/oldcut" && cat >"$D/oldcut/cut" <<EOF || return 1
#!/bin/sh
case " \$* " in *" -f1,3- "*) exec sed 's/^\([^ ]*\) [^ ]*\$/\1 /;s/^\([^ ]*\) [^ ]* /\1 /' ;; esac
exec $(command -v cut) "\$@"
EOF
    chmod 755 "$D/oldcut/cut"
    [ "$(echo "a b" | "$D/oldcut/cut" -d' ' -f1,3-)$(echo "a b 1 c" | "$D/oldcut/cut" -d' ' -f1,3-)" = "a a 1 c" ] || return 1
    PATH=$D/oldcut:$PATH
    sd_do_noids
}
sd_case oldcut "the same with the cut of an older busybox"
sd_do_idslost() {
    sd_on || return 1
    PD_TEST_PM_UID=none
    export PD_TEST_PM_UID
    sd_scan && sd_none || return 1
    unset PD_TEST_PM_UID
    sd_scan && sd_scan && sd_none
}
sd_case idslost "pm says no ids at one scan and then again: no app is detached"
sd_do_oneoff() {
    sd_on && sd_pd autodetach off && sd_again inside && sd_scan && sd_pd autodetach on && sd_scan && sd_none && sd_pd autodetach off &&
        sd_again base && sd_pd autodetach on && sd_scan && sd_none
}
sd_case oneoff "apps installed again while autodetach is off, with a scan meanwhile and without: not detached after it is turned on"
sd_do_toolsquiet() {
    sd_on && sd_out && sd_scan || return 1
    for f in $SD_TOOLS; do sd_broken "$f" && sd_scan && sd_none || return 1; done
    sd_in
    for f in $SD_TOOLS; do sd_broken "$f" && sd_scan && sd_none || return 1; done
}
sd_case toolsquiet "nothing new, an SD card away and back, a command of the scan fails once: no app is detached"

# --- what stays: the file of the seen apps ---

sd_do_oldmany() {
    sd_many && sd_old && sd_scan && sd_scan && sd_none && [ "$(sd_names)" = "$(sed -n 's/^\(com\.example\.[^ ]*\) .*/\1/p' "$D/apps" | "$REAL_SORT")" ] &&
        sd_install inside new && sd_scan && sd_is new
}
sd_case oldmany "the seen apps of an older version, many apps: none is detached, a new app is"
# an older version looks for the whole line that is the name, and saves names only
sd_do_oldreads() {
    sd_on && sd_out && sd_scan || return 1
    for a in base inside one two; do grep -qxF "com.example.$a" "$D/data/seen.list" || return 1; done
    sd_in && sd_old && sd_scan && sd_none
}
sd_case oldreads "an older version finds each app among the seen apps, one on an SD card that is away too, and what it saves detaches nothing"
sd_do_emptied() { sd_on && : >"$D/data/seen.list" && sd_scan && sd_is base inside one two; }
sd_case emptied "the file of the seen apps emptied by hand: all the apps from files are new"
sd_do_deleted() { sd_on && "$REAL_RM" "$D/data/seen.list" && sd_scan && sd_none && sd_install inside new && sd_scan && sd_is new; }
sd_case deleted "the file of the seen apps deleted by hand: no app is detached, a new one later is"
sd_do_cutout() {
    sd_on && grep -v '^com\.example\.inside' "$D/data/seen.list" >"$D/list" && cat "$D/list" >"$D/data/seen.list" && sd_scan && sd_is inside
}
sd_case cutout "one app taken out of the file of the seen apps by hand: only that app is new"
sd_do_noend() { sd_on && printf %s "$(cat "$D/data/seen.list")" >"$D/list" && cat "$D/list" >"$D/data/seen.list" && sd_scan && sd_none; }
sd_case noend "the file of the seen apps without the end of its last line: no app is detached"

# --- what stays: the SD card ---

sd_do_movedin() { sd_on && sd_out && sd_scan && sd_in && sd_change one "$SD_FILE" inside && sd_scan && sd_none && sd_out && sd_scan && sd_none; }
sd_case movedin "an app moved from an SD card to the inside when the card is back: not detached"
sd_do_cardloss() {
    sd_on && cp "$D/data/seen.list" "$D/seen" && sd_out && sd_scan && sd_loss && sd_in && sd_scan && sd_none || return 1
    # the last change of the seen apps did not reach the storage
    cat "$D/seen" >"$D/data/seen.list" && sd_scan && sd_none
}
sd_case cardloss "a power loss while the SD card is away: no app is detached when it is back"
# sd_dumps <empty|cut>: the dump is like that when the card goes, while it is away
# and when it comes back
sd_dumps() {
    sd_on && sd_out || return 1
    for how in "$1" "" "$1"; do
        PD_TEST_PM_DUMP=$how
        export PD_TEST_PM_DUMP
        sd_scan || return 1
    done
    sd_in && sd_scan && sd_none || return 1
    sd_out && sd_scan && sd_in && PD_TEST_PM_DUMP= && sd_scan && sd_none
}
sd_do_dumpempty() { sd_dumps empty; }
sd_case dumpempty "the system's dump is empty while the SD card is away or comes back: no app is detached"
sd_do_dumpcut() { sd_dumps cut; }
sd_case dumpcut "the system's dump is cut off while the SD card is away or comes back: no app is detached"

while read -r p n; do
    check "$n" case_right "$p" "$SD"
done <"$SD/cases"
"$REAL_RM" -rf "$SD"
