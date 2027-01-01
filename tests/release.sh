#!/usr/bin/env bash
# Offline test of the build and release steps of .forgejo/module-ci.sh, called by
# tests/run.sh: bash tests/release.sh <repo root> <scratch dir> <stub dir>
#
# The "forge" is a local bare repo (SERVER_URL is a folder, git uses the file
# protocol only) and curl is a stub that answers the release API calls from
# files; any other URL fails. Nothing leaves the machine.
# Results: "ok <name>" / "FAIL <name>" lines in <scratch dir>/results.

ROOT=$1 W=$2 STUBS=$3
RES="$W/results"
: >"$RES"
ok() { echo "ok   $1"; echo "ok $1" >>"$RES"; }
no() { echo "FAIL $1"; echo "FAIL $1" >>"$RES"; }
check() { local n=$1; shift; if "$@"; then ok "$n"; else no "$n"; fi; }

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.com
REPOSITORY=owner/mod
TOKEN=test-token-not-a-secret

cat >"$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
# curl stub for the Forgejo release API. State in $CURL_STATE. $CURL_GIT is the real git
# (the git on PATH is the wrapper below, which logs calls of the script under test).
# It fails, repeats (--retry and its companions) and writes (-o, -w) as curl does: an answer
# written to stdout stays there when the call is repeated, a file is emptied first. Its pauses
# only move the clock of the case ($CURL_STATE/clock, milliseconds).
S=$CURL_STATE
printf '%s\n' "$*" >>"$S/argv.log"
# a child of the release step that got the token in its environment
[ -z "${RELEASE_TOKEN+x}${FORGEJO_TOKEN+x}${GITHUB_TOKEN+x}" ] || echo curl >>"$S/token-env"
[ -z "${RELEASE_SIGN_KEY+x}" ] || echo curl >>"$S/key-env"
m=GET out="" w="" url="" upload="" data="" ct=- mt=- retry=- auth=none hfile=- hmode=- fail=""
heads="" delay=0 maxtime=0 on_refused="" on_all=""
# opt <name> <value>: an option with a value
opt() {
    case "$1" in
        X | request) m=$2 ;;
        o | output) out=$2 ;;
        w | write-out) w=$2 ;;
        F | form) upload=${2#attachment=@} ;;
        connect-timeout) ct=$2 ;;
        m | max-time) mt=$2 ;;
        retry) retry=$2 ;;
        retry-delay) delay=$2 ;;
        retry-max-time) maxtime=$2 ;;
        D | dump-header) heads=$2 ;;
        url) url=$2 ;;
        H | header)
            case "$2" in
                @*)
                    hfile=${2#@}
                    hmode=$(stat -c %a "$hfile" 2>/dev/null || echo missing)
                    if [ "$(cat "$hfile" 2>/dev/null)" = "Authorization: token $CURL_SECRET" ]; then auth=file-ok; else auth=file-bad; fi ;;
                Authorization:*) auth=literal ;;
            esac ;;
        d | data | data-raw | data-binary) data=$2 ;;
    esac
}
while [ $# -gt 0 ]; do
    case "$1" in
        --request | --output | --write-out | --form | --connect-timeout | --max-time | --retry | --retry-delay | --retry-max-time | \
            --dump-header | --url | --header | --data | --data-raw | --data-binary | --speed-limit | --speed-time | --user-agent | --stderr)
            opt "${1#--}" "$2"
            shift ;;
        --fail) fail=all ;;
        --fail-with-body) fail=body ;;
        --retry-connrefused) on_refused=1 ;;
        --retry-all-errors) on_all=1 ;;
        --*) ;;
        -?*)
            letters=${1#-}
            while [ -n "$letters" ]; do
                l=${letters:0:1} letters=${letters:1}
                case "$l" in
                    f) fail=all ;;
                    [XowFmHdDAyY])
                        if [ -n "$letters" ]; then opt "$l" "$letters"; letters=""; else opt "$l" "$2"; shift; fi ;;
                esac
            done ;;
        *) url=$1 ;;
    esac
    shift
done
# one line per call: method url connect-timeout max-time retry auth header-file mode
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$m" "$url" "$ct" "$mt" "$retry" "$auth" "$hfile" "$hmode" >>"$S/calls.tsv"
api="$SERVER_URL/api/v1/repos/$REPOSITORY"
web="$SERVER_URL/$REPOSITORY"
T="$S/body.$$"
trap 'rm -f "$T"' EXIT
clock() { cat "$S/clock"; }
# the end of one try: answer <status> <body>, answer_file <file>, or broken <curl's exit status> <what it says>
answer() { code=$1; printf '%s' "$2" >"$T"; }
answer_file() { code=200; cat "$1" >"$T"; }
broken() { code=000 rc=$1 err=$2; }
no_reply() { broken 28 "Operation timed out after ${mt}000 milliseconds with 0 bytes received"; }
not_found() { answer 404 "{\"errors\": null, \"message\": \"The target couldn't be found.\", \"url\": \"$SERVER_URL/api/swagger\"}"; }
# rels list <url> | latest | tag <name>: that answer from $S/releases.json; status 1: no such
# release. What is no list is handed on as it is
rels() {
    [ -f "$S/releases.json" ] || { [ "$1" = list ] && echo "[]"; return; }
    python3 -I - "$S/releases.json" "$@" <<'PY'
import json, sys, urllib.parse
text = open(sys.argv[1]).read()
what, arg = sys.argv[2], (sys.argv[3:] or [""])[0]
try: d = json.loads(text)
except ValueError: d = None
if not isinstance(d, list):
    print(text)
    sys.exit(what != "list")
if what == "list":
    q = dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(arg).query))
    for param, key in ("draft", "draft"), ("pre-release", "prerelease"):
        if q.get(param): d = [r for r in d if bool(r.get(key)) == (q[param].lower() in ("1", "true"))]
    n, page = min(int(q.get("limit") or 30), 50), int(q.get("page") or 1)
    print(json.dumps(d[(page - 1) * n:page * n]))
    sys.exit(0)
if what == "latest": d = [r for r in d if not r.get("draft") and not r.get("prerelease")]
else: d = [r for r in d if r.get("tag_name") == arg]
if not d: sys.exit(1)
print(json.dumps(d[0]))
PY
}
# release <draft: true|false>: the release of this run as the forge answers it
release() { answer "$1" "{\"id\": 7, \"draft\": $2, \"author\": {\"login\": \"answer-of-the-forge\"}}"; }
asset() { answer "$1" "{\"id\": $2, \"browser_download_url\": \"$web/releases/download/$(cat "$S/tag")$3\", \"uuid\": \"answer-of-the-forge\"}"; }
# the forge's answer to this call
serve() {
    local r sha kf
    case "$m $url" in
        # the release list: $S/releases.json, else none; "listfail": it is refused
        "GET $api/releases?"*)
            if [ "$CURL_FAIL" = listfail ]; then answer 403 '{"message": "token does not have the required scope"}'; else answer 200 "$(rels list "$url")"; fi ;;
        "GET $api/releases/latest")
            if r=$(rels latest); then answer 200 "$r"; else not_found; fi ;;
        "GET $api/releases/tags/"*)
            if r=$(rels tag "${url##*/}"); then answer 200 "$r"; else not_found; fi ;;
        # a tag: one of the forge's repo, or the one the publish request of this run makes
        "GET $api/tags/"*)
            sha=$("$CURL_GIT" --git-dir="$SERVER_URL/$REPOSITORY.git" rev-parse -q --verify "refs/tags/${url##*/}^{commit}")
            [ -n "$sha" ] || [ ! -f "$S/published" ] || [ "${url##*/}" != "$(dirname "$(cat "$S/tag")")" ] || sha=$(cat "$S/base")
            if [ -n "$sha" ]; then answer 200 "{\"name\": \"${url##*/}\", \"commit\": {\"sha\": \"$sha\"}, \"id\": \"answer-of-the-forge\"}"; else not_found; fi ;;
        "POST $api/releases")
            printf '%s' "$data" >"$S/draft.json"
            # the signing key file must be gone before the draft
            kf=$(cut -f1 "$S/sign-keyfile" 2>/dev/null)
            [ -z "$kf" ] || [ ! -e "$kf" ] || echo "$kf" >"$S/key-at-draft"
            if [ "$CURL_FAIL" = draftlost ]; then no_reply; else release 201 true; fi ;;
        # assets by name: the zip (id 9, $S/asset.zip) and its signature (id 10, $S/asset.sig)
        "POST $api/releases/7/assets?name="*.sig) cp "$upload" "$S/asset.sig" && asset 201 10 .sig ;;
        "POST $api/releases/7/assets?name="*) cp "$upload" "$S/asset.zip" && asset 201 9 ;;
        "GET $api/releases/7/assets/9") asset 200 9 ;;
        "GET $api/releases/7/assets/10") asset 200 10 .sig ;;
        "GET $web/releases/download/"*.sig)
            # "backsig": the download back before publish is corrupt, "anonsig": the
            # anonymous one after publish
            case "$CURL_FAIL:$([ -f "$S/published" ] && echo published)" in
                backsig: | anonsig:published) answer 200 corrupt ;;
                *) answer_file "$S/asset.sig" ;;
            esac ;;
        "GET $api/releases/7")
            if [ -f "$S/published" ]; then release 200 false; else release 200 true; fi ;;
        "PATCH $api/releases/7")
            touch "$S/published"
            if [ "$CURL_FAIL" = publishlost ]; then no_reply; else release 200 false; fi ;;
        "DELETE $api/releases/7") touch "$S/deleted"; answer 204 "" ;;
        "GET $web/releases/download/"*)
            if [ "$CURL_FAIL" = back ]; then answer 200 corrupt; else answer_file "$S/asset.zip"; fi ;;
        "GET $web/raw/branch/main/"*)
            if r=$("$CURL_GIT" --git-dir="$SERVER_URL/$REPOSITORY.git" show "main:${url#"$web/raw/branch/main/"}" 2>/dev/null); then answer 200 "$r"; else not_found; fi ;;
        *) echo "curl stub: unexpected $m $url" >&2; answer 404 "Not found." ;;
    esac
}
# what this call asks for, the name used in $S/faults
public=""; [ ! -f "$S/published" ] || public=1
case "$m $url" in
    "GET $api/releases?"*) what=list ;;
    "GET $api/releases/tags/"*) what=freerelease ;;
    "GET $api/tags/"*) what=${public:+tag}; what=${what:-freetag} ;;
    "POST $api/releases") what=create ;;
    "POST $api/releases/7/assets?name="*) what=upload ;;
    "GET $api/releases/7/assets/9") what=asset ;;
    "GET $api/releases/7/assets/10") what=sigasset ;;
    "GET $web/releases/download/"*.sig) what=${public:+anonsig}; what=${what:-backsig} ;;
    "GET $web/releases/download/"*) what=${public:+anon}; what=${what:-back} ;;
    "GET $api/releases/7") what=state ;;
    "PATCH $api/releases/7") what=publish ;;
    "DELETE $api/releases/7") what=delete ;;
    "GET $web/raw/branch/main/"*) what=feed ;;
    *) what=other ;;
esac
# The faults of the case, one line each in $S/faults: <what> <kind> <amount>, the first line for
# <what> that is not used up counts. Kinds: a status (the next <amount> tries get it), cut (their
# answer ends half way), old (they get an update.json of an earlier release),
# emptylist (a client error whose text is an empty list), refused, reset and silent
# (from this try on the forge is away for everybody, <amount> seconds or "ever"; silent: its host
# is down, each try ends after the 30 s of --connect-timeout), ended (the script
# under test gets a signal, as when a job is cancelled).
away() {
    local until how
    [ -f "$S/away" ] || return 1
    read -r until how <"$S/away"
    [ "$until" = ever ] || [ "$(clock)" -lt "$until" ] || return 1
    if [ "$how" = reset ]; then broken 56 "Recv failure: Connection reset by peer"
    elif [ "$how" = silent ]; then sleep 30; broken 28 "Connection timed out after 30000 milliseconds"
    else broken 7 "Failed to connect to ${SERVER_URL##*/} port 443 after 0 ms: Could not connect to server"; fi
}
one_try() {
    local f_what f_kind f_n n=0 kind=""
    code=000 rc=0 err=""
    away && return
    while read -r f_what f_kind f_n; do
        n=$((n + 1))
        if [ "$f_what" = "$what" ] && [ "$f_n" != 0 ]; then kind=$f_kind; break; fi
    done <"$S/faults"
    case "$kind" in
        "") serve; return ;;
        ended)
            # the release step gets a signal while it waits for this answer
            sed -i "${n}d" "$S/faults"
            kill -TERM "$(cat "$S/pid")" && : >"$S/signalled"
            serve
            return ;;
        refused | reset | silent)
            sed -i "${n}d" "$S/faults"
            [ "$f_n" = ever ] || f_n=$(($(clock) + f_n * 1000))
            echo "$f_n $kind" >"$S/away"
            away
            return ;;
    esac
    sed -i "${n}s/.*/$f_what $kind $((f_n - 1))/" "$S/faults"
    case "$kind" in
        cut)
            serve
            n=$(($(wc -c <"$T") / 2))
            "$CURL_HEAD" -c "$n" "$T" >"$T.half"; mv "$T.half" "$T"
            rc=18 err="end of response with $n bytes missing" ;;
        old) answer 200 '{"version": "v0.9", "versionCode": 1, "zipUrl": "https://example.invalid/old.zip", "changelog": ""}' ;;
        emptylist) answer 403 '[]' ;;
        500) answer 500 "{\"message\": \"database is locked\", \"url\": \"$SERVER_URL/api/swagger\"}" ;;
        5*) answer "$kind" $'<html>\r\n<head><title>'"$kind"$'</title></head>\r\n<body>\r\n</body>\r\n</html>\r\n' ;;
        *) answer "$kind" "{\"message\": \"status $kind\", \"url\": \"$SERVER_URL/api/swagger\"}" ;;
    esac
}
left=${retry/-/0} start=$(clock) pause=0
while :; do
    one_try
    written=""
    if [ "$code" != 000 ]; then
        [ -z "$heads" ] || printf 'HTTP/1.1 %s\r\n\r\n' "$code" >"$heads"
        if [ "$rc" = 0 ] && [ "$code" -ge 400 ] && [ -n "$fail" ]; then rc=22 err="The requested URL returned error: $code"; fi
        if [ "$rc" != 22 ] || [ "$fail" = body ]; then
            written=1
            if [ -n "$out" ]; then cat "$T" >"$out"; else cat "$T"; fi
        fi
    fi
    # one line per try: method url what clock status curl's-exit-status
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$m" "$url" "$what" "$(clock)" "$code" "$rc" >>"$S/tries.tsv"
    [ "$rc" = 0 ] || echo "curl: ($rc) $err" >&2
    again=""
    case "$rc:$code" in
        28:* | 0:408 | 0:429 | 0:50[0234] | 22:408 | 22:429 | 22:50[0234]) again=1 ;;
        7:*) again=$on_refused ;;
    esac
    [ "$rc" = 0 ] || [ -z "$on_all" ] || again=1
    [ -n "$again" ] && [ "$left" -gt 0 ] || break
    [ "$maxtime" = 0 ] || [ $(($(clock) - start)) -lt "$(awk -v s="$maxtime" 'BEGIN { printf "%d", s * 1000 }')" ] || break
    left=$((left - 1))
    if [ "$delay" != 0 ]; then sleep "$delay"
    else
        pause=$((pause ? pause * 2 : 1))
        [ "$pause" -le 600 ] || pause=600
        sleep "$pause"
    fi
    [ -z "$written" ] || [ -z "$out" ] || : >"$out"
done
if [ -n "$w" ]; then
    w=${w//'%{http_code}'/$code} w=${w//'%{response_code}'/$code} w=${w//'%{exitcode}'/$rc} w=${w//'%{errormsg}'/$err}
    printf '%b' "$w"
fi
exit "$rc"
EOF
chmod 755 "$STUBS/curl"

# The clock of a case ($CURL_STATE/clock, milliseconds): sleep moves it and does not wait, date +%s
# reads it. $CLOCK_ENV is read by the bash of the release step before the script: SECONDS and
# EPOCHSECONDS follow the clock too
REAL_SLEEP=$(command -v sleep) REAL_DATE=$(command -v date)
CLOCK="$W/clock"
CLOCK_ENV="$W/clock.env"
mkdir -p "$CLOCK"
cat >"$CLOCK/sleep" <<'EOF'
#!/usr/bin/env bash
ms=$(printf '%s\n' "$@" | awk '{ u = 1; if ($0 ~ /m$/) u = 60; if ($0 ~ /h$/) u = 3600; t += $0 * u } END { printf "%d", t * 1000 }')
echo $(($(cat "$CURL_STATE/clock") + ms)) >"$CURL_STATE/clock"
EOF
cat >"$CLOCK/date" <<EOF
#!/usr/bin/env bash
[ "\$*" = +%s ] || exec "$REAL_DATE" "\$@"
echo \$((\$("$REAL_DATE" +%s) + \$(cat "\$CURL_STATE/clock") / 1000))
EOF
chmod 755 "$CLOCK/sleep" "$CLOCK/date"
cat >"$CLOCK_ENV" <<'EOF'
case "$0" in */module-ci.sh) ;; *) return 0 ;; esac
echo "$$" >"$CURL_STATE/pid"
unset EPOCHSECONDS
EPOCHSECONDS=$(date +%s) clock_seen=0
clock_follow() {
    local now
    now=$(($(cat "$CURL_STATE/clock") / 1000))
    SECONDS=$((SECONDS + now - clock_seen)) EPOCHSECONDS=$((EPOCHSECONDS + now - clock_seen)) clock_seen=$now
}
sleep() { local r=0; command sleep "$@" || r=$?; clock_follow; return "$r"; }
curl() { local r=0; command curl "$@" || r=$?; clock_follow; return "$r"; }
EOF

# head stub: with PD_TEST_SLOW_HEAD set, "head -c N file" writes the file a line at a
# time with a pause, as a head that writes in several pieces can; a reader that has
# quit by then ends it (SIGPIPE, or status 141 when SIGPIPE is ignored). Else the real head.
REAL_HEAD=$(command -v head)
cat >"$STUBS/head" <<EOF
#!/usr/bin/env bash
if [ -n "\${PD_TEST_SLOW_HEAD:-}" ] && [ "\$1" = -c ]; then
    while IFS= read -r line; do printf '%s\\n' "\$line" || exit 141; "$REAL_SLEEP" 0.3; done <"\$3"
    exit 0
fi
exec "$REAL_HEAD" "\$@"
EOF
chmod 755 "$STUBS/head"

# git wrapper: records argv and whether the token came in through
# GIT_CONFIG_* (never through argv), then runs the real git
# (without CURL_STATE: in the build step of a test this git is the wrapper of the
# suite around it, which would count and plan each fetch a second time)
REAL_GIT=$(command -v git)
cat >"$STUBS/git" <<EOF
#!/usr/bin/env bash
if [ -n "\${CURL_STATE:-}" ]; then
    printf '%s\\n' "\$*" >>"\$CURL_STATE/git-argv.log"
    [ -z "\${RELEASE_TOKEN+x}\${FORGEJO_TOKEN+x}\${GITHUB_TOKEN+x}" ] || echo git >>"\$CURL_STATE/token-env"
    [ -z "\${RELEASE_SIGN_KEY+x}" ] || echo git >>"\$CURL_STATE/key-env"
    envauth=no
    for ((i = 0; i < \${GIT_CONFIG_COUNT:-0}; i++)); do
        k=GIT_CONFIG_KEY_\$i v=GIT_CONFIG_VALUE_\$i
        [ "\${!k}" = http.extraHeader ] && [ "\${!v}" = "Authorization: token \$CURL_SECRET" ] && envauth=yes
    done
    printf '%s\\t%s\\t%s\\n' "\${1:-}" "\$envauth" "\${GIT_HTTP_LOW_SPEED_LIMIT:--}/\${GIT_HTTP_LOW_SPEED_TIME:--}" >>"\$CURL_STATE/git-env.tsv"
    # the git command: the first word that is no option
    op="" skip=""
    for a in "\$@"; do
        [ -z "\$skip" ] || { skip=""; continue; }
        case "\$a" in -C | -c) skip=1 ;; -*) ;; *) op=\$a; break ;; esac
    done
    # push-lost: the first push lands on the forge but reports a failure (its reply was lost)
    if [ "\$op" = push ] && [ -e "\$CURL_STATE/push-lost" ]; then
        rm -f "\$CURL_STATE/push-lost"
        env -u CURL_STATE "$REAL_GIT" "\$@"
        exit 1
    fi
    # push-refused: every push is refused and nothing lands
    [ "\$op" != push ] || [ ! -e "\$CURL_STATE/push-refused" ] || exit 1
    # plan-fetch, plan-push: a letter for each fetch or push, in turn. x: no connection to the
    # forge, r: the forge refuses the push, l: the push lands and its reply is lost, else it works
    case "\$op" in fetch | push)
        plan=\$(cat "\$CURL_STATE/plan-\$op")
        printf '%s' "\${plan:1}" >"\$CURL_STATE/plan-\$op"
        # one line per fetch or push: command clock letter
        printf '%s\\t%s\\t%s\\n' "\$op" "\$(cat "\$CURL_STATE/clock")" "\${plan:0:1}" >>"\$CURL_STATE/git-net.tsv"
        case "\${plan:0:1}" in
            x)
                # the real git with a forge that is not there leaves the clone as a failed fetch does
                env -u CURL_STATE "$REAL_GIT" -c "url.\$CURL_STATE/gone/.insteadOf=\$SERVER_URL/" "\$@" 2>/dev/null
                echo "fatal: unable to access '\$SERVER_URL/\$REPOSITORY.git/': Failed to connect to \${SERVER_URL##*/} port 443 after 0 ms: Could not connect to server" >&2
                exit 128 ;;
            r)
                printf ' ! [remote rejected] HEAD -> main (pre-receive hook declined)\\nerror: failed to push some refs to %s\\n' "'\$SERVER_URL/\$REPOSITORY.git'" >&2
                exit 1 ;;
            l)
                env -u CURL_STATE "$REAL_GIT" "\$@"
                echo "fatal: the remote end hung up unexpectedly" >&2
                exit 128 ;;
        esac ;;
    esac
fi
exec env -u CURL_STATE "$REAL_GIT" "\$@"
EOF
chmod 755 "$STUBS/git"

# release_case <name> <built version> [side|back|backsig|anonsig|publishlost|draftlost|listfail]: a forge repo
# with a fork-owned module.prop (SYNC_ROOT_PROP), a built zip with that version (versionCode 5,
# offset 0), one release run. With "side" the dispatched commit is on a branch other than
# main; with "back" the asset downloaded back is corrupt (fails after the draft), with "backsig"
# its signature, with "anonsig" the signature downloaded without a login (after the publish);
# with "publishlost" or "draftlost" the publish or draft request gets no reply; with
# "listfail" the release list cannot be read. SEED_FEED: an update.json committed on main
# after the dispatched commit; RELEASES: the forge's release list (JSON). HISTORY: a function that
# makes earlier commits, releases and tags on the forge and sets BASE, the dispatched commit.
# FAULTS: "<what>:<kind>:<amount> ..." for the curl stub; FETCHES, PUSHES: a letter for each fetch and
# push for the git wrapper; CONF_MORE: more text for module-ci.conf.
release_case() {
    local built=$2 d="$W/$1"
    rm -rf "$d"
    mkdir -p "$d/forge/owner" "$d/seed/.forgejo" "$d/state" "$d/run" "$d/tmp" "$d/src/.ci-out"
    git init -q --bare -b main "$d/forge/$REPOSITORY.git"
    printf 'id=mod\nname=Mod\nversion=v1.0\nversionCode=5\nupdateJson=https://example.invalid/update.json\n' >"$d/seed/module.prop"
    printf 'ZIP_PREFIX=mod\nVERSION_CODE_FLOOR=1\nSYNC_ROOT_PROP=module.prop\n' >"$d/seed/.forgejo/module-ci.conf"
    # RACE: release_files (run between the fetch of main and the push of the update.json commit)
    # pushes one foreign commit to main, once: main moved while the release ran
    [ -z "${RACE:-}" ] || cat >>"$d/seed/.forgejo/module-ci.conf" <<'EOF2'
release_files() {
    [ ! -e "$CURL_STATE/race-done" ] || return 0
    : >"$CURL_STATE/race-done"
    git clone -q --branch main "$SERVER_URL/$REPOSITORY.git" "$CURL_STATE/race" && echo foreign >"$CURL_STATE/race/foreign.txt" &&
        git -C "$CURL_STATE/race" add foreign.txt && git -C "$CURL_STATE/race" commit -qm foreign &&
        git -C "$CURL_STATE/race" push -q origin HEAD:refs/heads/main
}
EOF2
    [ -z "${CONF_MORE:-}" ] || printf '%s\n' "$CONF_MORE" >>"$d/seed/.forgejo/module-ci.conf"
    [ -z "${SIGN_PUB:-}" ] || cp "$SIGN_PUB" "$d/seed/.forgejo/release-signing.pub"
    git -C "$d/seed" init -q -b main
    git -C "$d/seed" add -A
    git -C "$d/seed" commit -qm seed
    git -C "$d/seed" push -q "$d/forge/$REPOSITORY.git" main
    if [ "$3" = side ]; then
        git -C "$d/seed" checkout -q -b side
        echo side >"$d/seed/side.txt"
        git -C "$d/seed" add side.txt
        git -C "$d/seed" commit -qm side
        git -C "$d/seed" push -q "$d/forge/$REPOSITORY.git" side
    fi
    BASE=$(git -C "$d/seed" rev-parse HEAD)
    echo "$BASE" >"$d/state/base"
    if [ -n "${LATER_PUB:-}" ]; then
        cp "$LATER_PUB" "$d/seed/.forgejo/release-signing.pub"
        git -C "$d/seed" add .forgejo/release-signing.pub
        git -C "$d/seed" commit -qm "later key"
        git -C "$d/seed" push -q "$d/forge/$REPOSITORY.git" main
    fi
    if [ -n "${SEED_FEED:-}" ]; then
        printf '%s\n' "$SEED_FEED" >"$d/seed/.forgejo/update.json"
        git -C "$d/seed" add .forgejo/update.json
        git -C "$d/seed" commit -qm feed
        git -C "$d/seed" push -q "$d/forge/$REPOSITORY.git" main
    fi
    [ -z "${RELEASES:-}" ] || printf '%s' "$RELEASES" >"$d/state/releases.json"
    if [ -n "${HISTORY:-}" ]; then
        H=$d
        "$HISTORY"
        echo "$BASE" >"$d/state/base"
        git --git-dir="$d/forge/$REPOSITORY.git" for-each-ref >"$d/state/refs-before"
    fi
    [ -z "${PUSH_LOST:-}" ] || : >"$d/state/push-lost"
    [ -z "${PUSH_REFUSED:-}" ] || : >"$d/state/push-refused"
    echo 0 >"$d/state/clock"
    printf '%s\n' ${FAULTS:-} | tr : ' ' >"$d/state/faults"
    printf '%s' "${FETCHES:-}" >"$d/state/plan-fetch"
    printf '%s' "${PUSHES:-}" >"$d/state/plan-push"
    # PLANT_SRC: the build leaves a source-sha file naming another commit (the build merges
    # nothing and the release reads no sha from it)
    [ -z "${PLANT_SRC:-}" ] || printf '%s\n%s\n' "$PLANT_SRC" "$PLANT_SRC" >"$d/src/.ci-out/src"
    if [ -n "${SLOW_HEAD:-}" ]; then printf 'test build\nsecond line\n'; else echo "test build"; fi >"$d/src/.ci-out/desc"
    python3 -I - "$d/src/.ci-out/module.zip" "$built" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("module.prop", f"id=mod\nname=Mod\nversion={sys.argv[2]}\nversionCode=5\nupdateJson=https://example.invalid/update.json\n")
    z.writestr("service.sh", "#!/system/bin/sh\n")
PY
    VERSION=$(printf '%s' "$built" | sed -E 's/-(fork|ci)[0-9]+$//')-ci3
    TAG=$(printf '%s' "$VERSION" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')
    case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
    echo "$TAG/mod-$TAG.zip" >"$d/state/tag"
    (
        # SIGN_KEY set (also empty): the release step gets it as RELEASE_SIGN_KEY
        unset RELEASE_SIGN_KEY
        [ -z "${SIGN_KEY+x}" ] || export RELEASE_SIGN_KEY="$SIGN_KEY"
        cd "$d/run" &&
            PATH="$CLOCK:$STUBS:$PATH" BASH_ENV="$CLOCK_ENV" TMPDIR="$d/tmp" CURL_STATE="$d/state" CURL_GIT=$REAL_GIT CURL_HEAD=$REAL_HEAD CURL_SECRET=$TOKEN CURL_FAIL=${3:-} PD_TEST_SLOW_HEAD=${SLOW_HEAD:-} \
                SERVER_URL="$d/forge" REPOSITORY=$REPOSITORY \
                BASE_SHA=$BASE FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN=$TOKEN RUN_NUMBER=3 \
                timeout 120 bash "$ROOT/.forgejo/module-ci.sh" release "$d/src"
    ) >"$d/log" 2>&1
    RC=$?
    UPDATE_URL="$d/forge/$REPOSITORY/raw/branch/main/.forgejo/update.json"
    MAIN_PROP=$(git --git-dir="$d/forge/$REPOSITORY.git" show main:module.prop 2>/dev/null)
    D=$d
}

release_case plain v1.0
check "release: exit 0" [ "$RC" = 0 ]
[ "$RC" = 0 ] || sed 's/^/    /' "$D/log"
check "release: published" [ -f "$D/state/published" ]
check "release: zip updateJson points at the forge" \
    [ "$(unzip -p "$D/state/asset.zip" module.prop | sed -n 's/^updateJson=//p')" = "$UPDATE_URL" ]
check "release: zip version" [ "$(unzip -p "$D/state/asset.zip" module.prop | sed -n 's/^version=//p')" = v1.0-ci3 ]
check "release: update.json in main" \
    [ "$(git --git-dir="$D/forge/$REPOSITORY.git" show main:.forgejo/update.json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["versionCode"])')" = 5 ]
check "release: fork module.prop synced" [ "$MAIN_PROP" = "id=mod
name=Mod
version=v1.0-ci3
versionCode=5
updateJson=$UPDATE_URL" ]

# The built version comes from the build output: it must reach the fork's
# module.prop as text, never as part of the sed program
synced() {
    [ "$MAIN_PROP" = "id=mod
name=Mod
version=$1
versionCode=5
updateJson=$UPDATE_URL" ]
}
release_case inject "\$(touch $W/pwned)|e;#"
check "release, version with a sed command: exit 0" [ "$RC" = 0 ]
check "release, version with a sed command: nothing run" [ ! -e "$W/pwned" ]
check "release, version with a sed command: module.prop synced as text" synced "\$(touch $W/pwned)|e;#-ci3"
release_case special 'v1.0&b\\c|d'
check "release, version with & \\ |: exit 0" [ "$RC" = 0 ]
check "release, version with & \\ |: module.prop synced as text" synced 'v1.0&b\\c|d-ci3'

# main moves between the fetch of main and the push of the update.json commit (a push while the
# release ran): the commit is redone on the new tip, which keeps the commit that landed in between
main_feed_vc() {
    git --git-dir="$D/forge/$REPOSITORY.git" show main:.forgejo/update.json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["versionCode"])'
}
RACE=1 release_case race v1.0
check "release, main moved before the update.json push: exit 0, update.json in main, the commit in between kept" \
    sh -c '[ "$1" = 0 ] && [ "$(git --git-dir="$2" rev-list --count main)" = 3 ] && git --git-dir="$2" cat-file -e main:foreign.txt && grep -q "push of update.json refused (attempt 1 of 5)" "$3"' \
    sh "$RC" "$D/forge/$REPOSITORY.git" "$D/log"
check "release, main moved before the update.json push: update.json names the release" [ "$(main_feed_vc)" = 5 ]
[ "$RC" = 0 ] || sed 's/^/    /' "$D/log"
# the push landed but its reply was lost: the retry finds the files on main and stops, no second commit
PUSH_LOST=1 release_case pushlost v1.0
check "release, update.json push landed with its reply lost: exit 0, one update.json commit" \
    sh -c '[ "$1" = 0 ] && [ "$(git --git-dir="$2" rev-list --count main)" = 2 ] && grep -q "push of update.json refused (attempt 1 of 5)" "$3"' \
    sh "$RC" "$D/forge/$REPOSITORY.git" "$D/log"
check "release, update.json push landed with its reply lost: update.json names the release" [ "$(main_feed_vc)" = 5 ]
# every push of the update.json commit is refused: five attempts, then the release fails on that
PUSH_REFUSED=1 release_case pushrefused v1.0
check "release, every update.json push refused: exit 1 after five attempts, main unchanged" \
    sh -c '[ "$1" = 1 ] && grep -q "push of update.json failed" "$3" && [ "$(grep -c "push of update.json refused (attempt [1-5] of 5)" "$3")" = 5 ] &&
        [ "$(grep -c "push of update.json refused" "$3")" = 5 ] && [ "$(git --git-dir="$2" rev-list --count main)" = 1 ]' \
    sh "$RC" "$D/forge/$REPOSITORY.git" "$D/log"

# The release is of the dispatched commit: a source sha the build leaves is not read
PLANT_SRC=0123456789abcdef0123456789abcdef01234567 release_case plantsrc v1.0
check "release, the build names another source commit: the dispatched commit is released" \
    sh -c '[ "$1" = 0 ] && [ -f "$2/state/published" ] && grep -q "from $(cut -c1-12 "$2/state/base") " "$2/state/draft.json"' sh "$RC" "$D"

# The release must be built from a commit on main
release_case side v1.0 side
check "release from a commit not on main: refused" [ "$RC" != 0 ]
check "release from a commit not on main: nothing published" [ ! -f "$D/state/published" ]
check "release from a commit not on main: no draft left" sh -c '[ ! -f "$1/state/asset.zip" ] || [ -f "$1/state/deleted" ]' sh "$D"

# The release token never appears in argv: curl gets it from a 0600 header
# file (-H @file) that is removed on exit, git through GIT_CONFIG_* variables
no_token_in_argv() {
    [ -s "$1/state/argv.log" ] && [ -s "$1/state/git-argv.log" ] &&
        ! grep -qF "$TOKEN" "$1/state/argv.log" "$1/state/git-argv.log"
}
api_auth_from_file() {
    awk -F'\t' -v api="$1/forge/api/v1/repos/$REPOSITORY" -v m="${2:-}" '
        index($2, api) == 1 && (m == "" || $1 == m) { n++; if ($6 != "file-ok") bad++ }
        END { exit !(n > 0 && bad == 0) }' "$1/state/calls.tsv"
}
header_file_0600_and_gone() {
    local files f
    files=$(awk -F'\t' '$7 != "-" { print $7 }' "$1/state/calls.tsv" | sort -u)
    [ -n "$files" ] || return 1
    awk -F'\t' '$7 != "-" && $8 != "600" { bad = 1 } END { exit bad }' "$1/state/calls.tsv" || return 1
    for f in $files; do [ ! -e "$f" ] || return 1; done
}
git_auth_from_env() {
    awk -F'\t' '$1 == "clone" && $2 == "yes" { c = 1 } $1 == "push" && $2 == "yes" { p = 1 }
        END { exit !(c && p) }' "$1/state/git-env.tsv"
}
release_case token v1.0
check "release: exit 0 (token case)" [ "$RC" = 0 ]
check "release: token in no curl or git argv" no_token_in_argv "$D"
check "release: every API call sends the header from a file" api_auth_from_file "$D"
check "release: git gets the token through GIT_CONFIG_*" git_auth_from_env "$D"
check "release: header file 0600 and removed" header_file_0600_and_gone "$D"
check "release: no curl or git started by the release gets the token in its environment" [ ! -e "$D/state/token-env" ]
release_case tokenfail v1.0 back
check "failed release: exit 1" [ "$RC" != 0 ]
check "failed release: draft deleted" [ -f "$D/state/deleted" ]
check "failed release: token in no curl or git argv" no_token_in_argv "$D"
check "failed release: draft DELETE sends the header from a file" api_auth_from_file "$D" DELETE
check "failed release: header file 0600 and removed" header_file_0600_and_gone "$D"
check "failed release: no curl or git gets the token in its environment" [ ! -e "$D/state/token-env" ]
# the forge applied the publish PATCH but its reply was lost: the release stays
release_case lost v1.0 publishlost
check "publish reply lost: exit 1" [ "$RC" != 0 ]
check "publish reply lost: published release not deleted" [ ! -f "$D/state/deleted" ]
# the draft request failed or the forge made the draft and the reply was lost: no id to delete by
release_case draftlost v1.0 draftlost
check "draft reply lost: exit 1" [ "$RC" != 0 ]
check "draft reply lost: one draft request, nothing deleted or published" \
    sh -c '[ "$(awk -F"\t" -v u="$2" "\$1 == \"POST\" && \$2 == u" "$1/state/calls.tsv" | wc -l)" = 1 ] && [ ! -f "$1/state/deleted" ] && [ ! -f "$1/state/published" ]' \
    sh "$D" "$D/forge/api/v1/repos/$REPOSITORY/releases"
check "draft reply lost: tag logged for a check by hand" grep -qF "the draft request for $TAG failed or its reply was lost" "$D/log"

# The build description is read up to its first line: a head that writes it in
# pieces must not end the release (pipefail and SIGPIPE ended it with no message)
SLOW_HEAD=1 release_case slowdesc v1.0
check "release, description written in pieces: exit 0" [ "$RC" = 0 ]
check "release, description written in pieces: published" [ -f "$D/state/published" ]
check "release, description written in pieces: first line only in the release" \
    python3 -I -c 'import json,sys;b=json.load(open(sys.argv[1]))["body"];sys.exit(0 if "(test build)" in b and "second line" not in b else 1)' "$D/state/draft.json"

# The released versionCode is above what is already offered: the update.json at
# main's tip (committed here after the dispatched commit, so a read of that commit
# finds none) and every published release; one that cannot be read stops the
# release before the draft request
main_vc() {
    git --git-dir="$D/forge/$REPOSITORY.git" show main:.forgejo/update.json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["versionCode"])'
}
released_vc() {
    [ "$(main_vc)" = "$1" ] &&
        [ "$(unzip -p "$D/state/asset.zip" module.prop | sed -n 's/^versionCode=//p')" = "$1" ] &&
        python3 -I -c 'import json,sys;sys.exit(0 if "\nversionCode %s\n" % sys.argv[2] in json.load(open(sys.argv[1]))["body"] else 1)' "$D/state/draft.json" "$1"
}
# refused with the error $1, no draft requested, nothing published
no_draft_request() {
    [ "$RC" != 0 ] && grep -qF "ERROR: $1" "$D/log" && ! grep -qs '^POST' "$D/state/calls.tsv" && [ ! -f "$D/state/published" ]
}
FEED5='{"version": "v1.0-ci2", "versionCode": 5, "zipUrl": "https://example.invalid/a.zip", "changelog": ""}'
SEED_FEED=$FEED5 release_case vcfeed v1.0
check "release, update.json on main at the built versionCode: exit 0" [ "$RC" = 0 ]
check "release, update.json on main at the built versionCode: released one above it" released_vc 6
# the list: a release body as this script posts it (from the case above) with
# versionCode 9, a newer one without a versionCode line, a draft with a higher one
LIST=$(python3 -I -c '
import json,sys
body = json.load(open(sys.argv[1]))["body"].replace("\nversionCode 6\n", "\nversionCode 9\n")
assert "\nversionCode 9\n" in body
print(json.dumps([{"id": 3, "draft": False, "body": body},
                  {"id": 8, "draft": False, "body": "hand-made release"},
                  {"id": 9, "draft": True, "body": "versionCode 50"}]))' "$W/vcfeed/state/draft.json")
SEED_FEED=$FEED5 RELEASES=$LIST release_case vclist v1.0
check "release, newest published release above update.json: exit 0" [ "$RC" = 0 ]
check "release, newest published release above update.json: released one above it (drafts not counted)" released_vc 10
# the highest versionCode counts, not the newest release: id 5 has 7, id 3 has 9
LIST=$(python3 -I -c '
import json,sys
body = json.load(open(sys.argv[1]))["body"]
print(json.dumps([{"id": 3, "draft": False, "body": body.replace("\nversionCode 6\n", "\nversionCode 9\n")},
                  {"id": 5, "draft": False, "body": body.replace("\nversionCode 6\n", "\nversionCode 7\n")}]))' "$W/vcfeed/state/draft.json")
SEED_FEED=$FEED5 RELEASES=$LIST release_case vcmax v1.0
check "release, an older release with a higher versionCode: exit 0" [ "$RC" = 0 ]
check "release, an older release with a higher versionCode: released one above the highest" released_vc 10
# the body's lines this script writes are above its first empty line: a versionCode line in the
# changelog text below it (LF or CRLF, also after a line of only blanks), or in a hand-made
# release's text, is not a release's
LIST=$(python3 -I -c '
import json,sys
body = json.load(open(sys.argv[1]))["body"]
print(json.dumps([{"id": 3, "draft": False, "body": body + "\n\n### Fork fixes after v1.0-ci2\nversionCode 50"},
                  {"id": 8, "draft": False, "body": "hand-made release\r\n\r\nversionCode 60"},
                  {"id": 9, "draft": False, "body": "hand-made release\r\n \t\r\nversionCode 70"}]))' "$W/vcfeed/state/draft.json")
SEED_FEED=$FEED5 RELEASES=$LIST release_case vcnotes v1.0
check "release, a versionCode line in a body's changelog text (after its first blank line): exit 0" [ "$RC" = 0 ]
check "release, a versionCode line in a body's changelog text (after its first blank line): not counted" released_vc 7
SEED_FEED='not json' release_case vcbadfeed v1.0
check "release, update.json on main not JSON: refused before the draft" no_draft_request ".forgejo/update.json on main has no integer versionCode"
SEED_FEED='{"versionCode": "7"}' release_case vcstrfeed v1.0
check "release, update.json versionCode not an integer: refused before the draft" no_draft_request ".forgejo/update.json on main has no integer versionCode"
release_case vclistfail v1.0 listfail
check "release, release list unreadable: refused before the draft" no_draft_request "cannot read the release list"
RELEASES='{"message": "not found"}' release_case vclistobj v1.0
check "release, release list not a list: refused before the draft" no_draft_request "cannot read the release list"

# Release signing (RELEASE_SIGN_KEY: base64 of an Ed25519 private key PEM). Keys are made
# here for the test, never committed. openssl on PATH is a wrapper that records whether
# it got the key in its environment and, when it signs, the key file it reads.
if REAL_OPENSSL=$(command -v openssl) && "$REAL_OPENSSL" genpkey -algorithm ed25519 -out "$W/sign-key.pem" 2>/dev/null; then
    cat >"$STUBS/openssl" <<EOF
#!/usr/bin/env bash
if [ -n "\${CURL_STATE:-}" ]; then
    [ -z "\${RELEASE_SIGN_KEY+x}" ] || echo openssl >>"\$CURL_STATE/key-env"
    printf '%s\\n' "\$*" >>"\$CURL_STATE/openssl-argv.log"
    if [ "\$2" = -sign ]; then
        prev=""
        for a in "\$@"; do [ "\$prev" = -inkey ] && printf '%s\\t%s\\n' "\$a" "\$(stat -c %a "\$a")" >>"\$CURL_STATE/sign-keyfile"; prev=\$a; done
    fi
fi
exec "$REAL_OPENSSL" "\$@"
EOF
    chmod 755 "$STUBS/openssl"
    "$REAL_OPENSSL" pkey -in "$W/sign-key.pem" -pubout -out "$W/sign.pub"
    "$REAL_OPENSSL" genpkey -algorithm ed25519 -out "$W/sign-other.pem"
    KEY_B64=$(base64 -w0 "$W/sign-key.pem")
    unsigned() {
        [ "$RC" = 0 ] && [ -f "$D/state/published" ] && [ ! -e "$D/state/asset.sig" ] &&
            ! grep -qs -e -sign "$D/state/openssl-argv.log" &&
            python3 -I -c 'import json,sys;sys.exit("\nsignature " in json.load(open(sys.argv[1]))["body"])' "$D/state/draft.json"
    }
    release_case nosign v1.0
    check "release without RELEASE_SIGN_KEY: published, nothing signed or uploaded besides the zip" unsigned
    SIGN_KEY="" release_case emptysign v1.0
    check "release with an empty RELEASE_SIGN_KEY: published, nothing signed or uploaded besides the zip" unsigned
    SIGN_KEY=$KEY_B64 SIGN_PUB="$W/sign.pub" release_case signed v1.0
    check "signed release: exit 0, published" sh -c '[ "$1" = 0 ] && [ -f "$2/state/published" ]' sh "$RC" "$D"
    [ "$RC" = 0 ] || sed 's/^/    /' "$D/log"
    check "signed release: the uploaded <zip>.sig verifies against the committed public key" \
        "$REAL_OPENSSL" pkeyutl -verify -pubin -inkey "$W/sign.pub" -rawin -in "$D/state/asset.zip" -sigfile "$D/state/asset.sig"
    check "signed release: the body names the signature" \
        python3 -I -c 'import json,sys;sys.exit("\nsignature mod-%s.zip.sig  ed25519" % sys.argv[2] not in json.load(open(sys.argv[1]))["body"])' "$D/state/draft.json" "$TAG"
    check "signed release: no curl, git or openssl started by the release gets RELEASE_SIGN_KEY in its environment" \
        sh -c '[ -s "$1/state/openssl-argv.log" ] && [ ! -e "$1/state/key-env" ]' sh "$D"
    check "signed release: the key is in no curl, git or openssl argv" \
        sh -c '! grep -qF "$2" "$1/state/argv.log" "$1/state/git-argv.log" "$1/state/openssl-argv.log"' sh "$D" "$KEY_B64"
    check "signed release: openssl reads the key from a 0600 file that is removed" \
        sh -c 'f=$(cut -f1 "$1/state/sign-keyfile"); [ "$(cut -f2 "$1/state/sign-keyfile")" = 600 ] && [ -n "$f" ] && [ ! -e "$f" ]' sh "$D"
    check "signed release: the key file is removed before the draft" \
        sh -c '[ -s "$1/state/sign-keyfile" ] && [ -f "$1/state/draft.json" ] && [ ! -e "$1/state/key-at-draft" ]' sh "$D"
    SIGN_KEY=$KEY_B64 SIGN_PUB="$W/sign.pub" release_case backsig v1.0 backsig
    check "signed release, the signature downloaded back differs: refused, nothing published, draft deleted" \
        sh -c '[ "$1" != 0 ] && grep -qF "ERROR: downloaded signature differs" "$2/log" && [ ! -f "$2/state/published" ] && [ -f "$2/state/deleted" ]' sh "$RC" "$D"
    SIGN_KEY=$KEY_B64 SIGN_PUB="$W/sign.pub" release_case anonsig v1.0 anonsig
    check "signed release, the anonymous signature download differs: exit 1, update.json not committed" \
        sh -c '[ "$1" != 0 ] && grep -qF "ERROR: anonymous download of " "$2/log" && grep -qF ".sig differs" "$2/log" &&
            ! git --git-dir="$2/forge/$3.git" cat-file -e main:.forgejo/update.json 2>/dev/null' sh "$RC" "$D" "$REPOSITORY"
    "$REAL_OPENSSL" pkey -in "$W/sign-other.pem" -pubout -out "$W/sign-other.pub"
    SIGN_KEY=$KEY_B64 SIGN_PUB="$W/sign.pub" LATER_PUB="$W/sign-other.pub" release_case laterpub v1.0
    check "signed release, main has a later commit with another public key: checked against the dispatched commit's key, published" \
        sh -c '[ "$1" = 0 ] && [ -f "$2/state/published" ]' sh "$RC" "$D"
    SIGN_KEY=$(base64 -w0 "$W/sign-other.pem") SIGN_PUB="$W/sign.pub" release_case signother v1.0
    check "release signed with a key other than the committed public key: refused before the draft" \
        no_draft_request "the signature does not verify against .forgejo/release-signing.pub"
    rm -f "$STUBS/openssl"
else
    echo "skip release signing (no openssl with Ed25519)"
fi
# A committed public key without the signing secret (unset or empty) stops
# the release: it is never published unsigned
printf 'not a key\n' >"$W/pub-only"
SIGN_PUB="$W/pub-only" release_case pubnokey v1.0
check "release-signing.pub committed, RELEASE_SIGN_KEY unset: refused before the draft" \
    no_draft_request "release-signing.pub is committed but RELEASE_SIGN_KEY is empty: set the MODULE_SIGNING_KEY secret"
SIGN_KEY="" SIGN_PUB="$W/pub-only" release_case pubemptykey v1.0
check "release-signing.pub committed, RELEASE_SIGN_KEY empty: refused before the draft" \
    no_draft_request "release-signing.pub is committed but RELEASE_SIGN_KEY is empty: set the MODULE_SIGNING_KEY secret"

# Every curl call is time-limited, and only reads are retried (a retried
# POST/PATCH/DELETE can repeat a change the forge already made)
all_calls_time_limited() {
    awk -F'\t' '{ n++; if ($3 == "-" || $4 == "-") bad++ } END { exit !(n > 0 && bad == 0) }' "$1/state/calls.tsv"
}
no_retry_on_changes() {
    awk -F'\t' '$1 ~ /^(POST|PATCH|DELETE)$/ { n++; if ($5 != "-") bad++ } END { exit !(n > 0 && bad == 0) }' "$1/state/calls.tsv"
}
# the forge is asked again after a server error, whoever repeats it: curl or the script
reads_retried() { [ "$(awk -F'\t' '$3 == "asset" { n++ } END { print n + 0 }' "$1/state/tries.tsv")" -gt 1 ]; }
FAULTS="asset:500:1" release_case rereads v1.0
check "release: every curl call has connect and total time limits" all_calls_time_limited "$W/token"
check "release: no retry on POST, PATCH or DELETE" no_retry_on_changes "$W/token"
check "failed release: no retry on the draft DELETE" no_retry_on_changes "$W/tokenfail"
check "failed release: every curl call has time limits" all_calls_time_limited "$W/tokenfail"
check "release: API reads are still retried" reads_retried "$W/rereads"
# git has no time limit of its own: every git call gets a stall limit
# (GIT_HTTP_LOW_SPEED_*) from the environment
git_stall_limited() {
    awk -F'\t' '{ n++; if ($3 !~ /^[0-9]+\/[0-9]+$/) bad++ } END { exit !(n > 0 && bad == 0) }' "$1/state/git-env.tsv"
}
check "release: every git call has a stall limit" git_stall_limited "$W/token"
check "failed release: every git call has a stall limit" git_stall_limited "$W/tokenfail"

# Build step, offline. setpriv and chown are stubs: the build runs as the
# tester (no uid change), and the stub records a kill, answers it and never runs it. build() in
# module-ci.conf plays the untrusted build: it leaves files in $OUT the way
# build code could. After the build root must follow no link in $OUT.
# Build mode runs only inside a container and only when asked for
# (PD_TEST_BUILD_MODE=1): with the real setpriv on PATH it would kill every
# process of the build uid, which on a workstation is the tester.
cat >"$STUBS/setpriv" <<'EOF2'
#!/bin/sh
# setpriv stub: drops the options and runs the command as is, except kill. That one is answered as
# the kill of procps-ng 4.0.4 in the job's image does, and no signal is sent: "-9 -- -1" works,
# "-9 -1" is an error. KILL_FAILS=1: the form that works fails too.
case " $* " in
    *" kill "*)
        echo "kill-requested $*" >>"$SETPRIV_LOG"
        case "$*" in
            *" kill -9 -- -1")
                [ "${KILL_FAILS:-}" = 1 ] || exit 0
                echo "kill: (-1): Operation not permitted" >&2 ;;
            *" kill -9 -1") echo "kill: failed to parse argument: '(null)'" >&2 ;;
            *) echo "setpriv stub: no answer known for: $*" >&2 ;;
        esac
        exit 1 ;;
esac
while [ $# -gt 0 ]; do case "$1" in --*) shift ;; *) break ;; esac; done
exec "$@"
EOF2
printf '#!/bin/sh\nexit 0\n' >"$STUBS/chown"
chmod 755 "$STUBS/setpriv" "$STUBS/chown"

# fc_setup <dir>: stand-ins for the runner's file-command files of a step (created 0666, as
# forgejo-runner does; what they hold afterwards is applied to the next steps) in <dir>/act, and in
# FC_ENV the FORGEJO_* and GITHUB_* names that point at them. NO_FC=1: no names (not a runner step).
fc_setup() {
    local f
    FC_ENV=()
    mkdir -p "$1/act"
    for f in envs.txt pathcmd.txt outputcmd.txt statecmd.txt SUMMARY.md; do : >"$1/act/$f"; chmod 666 "$1/act/$f"; done
    [ "${NO_FC:-}" = 1 ] && return 0
    for p in FORGEJO GITHUB; do
        FC_ENV+=("${p}_ENV=$1/act/envs.txt" "${p}_PATH=$1/act/pathcmd.txt" "${p}_OUTPUT=$1/act/outputcmd.txt" \
            "${p}_STATE=$1/act/statecmd.txt" "${p}_STEP_SUMMARY=$1/act/SUMMARY.md")
    done
}

# build_case <name> <body of build()> [NAME=value...]: V in the body is a
# folder outside the build with a file "file" (content: precious) and a file
# "secret"; NAME=value are extra variables in the environment of the build step.
# OLD_KILL=1: the script asks for the kill without the "--"
build_case() {
    local d="$W/b-$1" body=$2
    shift 2
    rm -rf "$d"
    mkdir -p "$d/work/.forgejo" "$d/v"
    cp "$ROOT/.forgejo/module-ci.sh" "$d/work/.forgejo/module-ci.sh"
    [ "${OLD_KILL:-}" != 1 ] || sed -i 's/ kill -9 -- -1/ kill -9 -1/' "$d/work/.forgejo/module-ci.sh"
    printf 'V=%s\nACT=%s\nbuild() { %s; }\n' "$d/v" "$d/act" "$body" >"$d/work/.forgejo/module-ci.conf"
    echo precious >"$d/v/file"
    echo "secret line" >"$d/v/secret"
    git -C "$d/work" init -q -b main
    git -C "$d/work" add -A
    # UP_CASE: an upstream repo ($d/up, branch main) that is already in main ("merged") or
    # has a commit main does not have ("new")
    [ -z "${UP_CASE:-}" ] || printf 'UPSTREAM_URL=%s\nUPSTREAM_BRANCH=main\n' "$d/up" >>"$d/work/.forgejo/module-ci.conf"
    git -C "$d/work" commit -qm seed
    if [ -n "${UP_CASE:-}" ]; then
        git clone -q "$d/work" "$d/up"
        if [ "$UP_CASE" = new ]; then
            echo new >"$d/up/new.txt"
            git -C "$d/up" add new.txt
            git -C "$d/up" commit -qm "upstream change"
        fi
    fi
    : >"$d/setpriv.log"
    fc_setup "$d"
    (
        cd "$d" &&
            PATH="$STUBS:$PATH" SETPRIV_LOG="$d/setpriv.log" SERVER_URL=https://forge.example.invalid REPOSITORY=$REPOSITORY \
                BASE_SHA="$(git -C "$d/work" rev-parse HEAD)" \
                env ${FC_ENV[@]+"${FC_ENV[@]}"} "$@" timeout 120 bash "$d/work/.forgejo/module-ci.sh" build "$d/work"
    ) >"$d/log" 2>&1
    RC=$?
    D=$d
}
not_in_env() {
    [ -s "$1/work/.ci-out/env" ] && ! grep -q "^$2" "$1/work/.ci-out/env"
}
not_in_desc() {
    ! grep -qs "secret line" "$1/work/.ci-out/desc" "$1/work/.ci-out.old/desc"
}
if [ "${PD_TEST_BUILD_MODE:-}" != 1 ] || [ ! -f /.dockerenv ]; then
    echo "skip build step (only in a container with PD_TEST_BUILD_MODE=1)"
elif [ "$(PATH="$STUBS:$PATH" command -v setpriv)" = "$STUBS/setpriv" ]; then
    build_case plain 'printf x >"$OUT/module.zip"; echo "upstream 1.0" >"$OUT/upstream-desc"; tr "\\0" "\\n" </proc/$$/environ >"$OUT/env"; env >"$OUT/env.build"'
    check "build: exit 0" [ "$RC" = 0 ]
    [ "$RC" = 0 ] || sed 's/^/    /' "$D/log"
    check "build: the build user gets no git stall limit" not_in_env "$D" GIT_HTTP_LOW_SPEED_
    check "build: build() gets no git stall limit" sh -c '[ -s "$1" ] && ! grep -q "^GIT_HTTP_LOW_SPEED_" "$1"' sh "$D/work/.ci-out/env.build"
    check "build: desc from upstream-desc" [ "$(cat "$D/work/.ci-out/desc")" = "upstream 1.0" ]
    check "build: the build user's processes are killed after the build" grep -q -e '^kill-requested .*--reuid=1000 .* kill -9 -- -1$' "$D/setpriv.log"
    # a failed build: whatever the build user started is killed before the script stops
    build_case failed 'echo "example build failure" >&2; return 1'
    check "build failed: exit non-zero with the build's error" \
        sh -c '[ "$1" != 0 ] && grep -q "example build failure" "$2" && ! grep -q "unbound variable" "$2"' sh "$RC" "$D/log"
    check "build failed: the last line says so" [ "$(tail -n 1 "$D/log")" = "ERROR: build failed" ]
    check "build failed: the build user's processes are killed too" grep -q -e '^kill-requested .*--reuid=1000 .* kill -9 -- -1$' "$D/setpriv.log"
    # a kill that fails stops the step: the next one holds the token and the signing key
    OLD_KILL=1 build_case killform 'printf x >"$OUT/module.zip"'
    check "build, the kill in the form that procps-ng 4.0.4 refuses: the step fails and shows the error" \
        sh -c '[ "$1" != 0 ] && grep -q "^kill: failed to parse argument" "$2" && grep -q "^ERROR: .*processes" "$2"' sh "$RC" "$D/log"
    build_case killfails 'printf x >"$OUT/module.zip"' KILL_FAILS=1
    check "build, the kill fails: the step fails and shows the error" \
        sh -c '[ "$1" != 0 ] && grep -q "^kill: (-1): " "$2" && grep -q "^ERROR: .*processes" "$2"' sh "$RC" "$D/log"
    build_case killfailsfc 'printf x >"$OUT/module.zip"; echo BASH_ENV=/planted >>"$ACT/envs.txt"' KILL_FAILS=1
    check "build, the kill fails and the build wrote a file-command file: the step fails, the file emptied" \
        sh -c '[ "$1" != 0 ] && grep -q "^kill: (-1): " "$2/log" && [ ! -s "$2/act/envs.txt" ]' sh "$RC" "$D"
    # The build step's own helper names must not let an exported variable
    # of the same name (or readonly SHELLOPTS) through to the build user
    build_case names 'printf x >"$OUT/module.zip"; tr "\\0" "\\n" </proc/$$/environ >"$OUT/env"' \
        keep=x drop=x v=x e=x SHELLOPTS=braceexpand:hashall:interactive-comments
    check "build with exported keep/drop/v/e: exit 0" [ "$RC" = 0 ]
    check "build with exported keep/drop/v/e: SHELLOPTS not passed" not_in_env "$D" SHELLOPTS=
    check "build with exported keep/drop/v/e: none of them passed" sh -c '! grep -qE "^(keep|drop|v|e)=" "$1"' sh "$D/work/.ci-out/env"
    # the release signing key is no variable of the build: an exported one does not reach build()
    build_case signkey 'printf x >"$OUT/module.zip"; tr "\\0" "\\n" </proc/$$/environ >"$OUT/env"' RELEASE_SIGN_KEY=fixture-sign-key
    check "build with an exported RELEASE_SIGN_KEY: build() does not get it" not_in_env "$D" RELEASE_SIGN_KEY=
    # the build step's result variable must not come from the environment
    build_case rcenv 'printf x >"$OUT/module.zip"' build_rc=1
    check "build with an exported build_rc: a good build passes" [ "$RC" = 0 ]
    build_case desclink 'printf x >"$OUT/module.zip"; echo planted >"$OUT/upstream-desc"; ln -s "$V/file" "$OUT/desc"'
    check "build, desc planted as a link: file behind it untouched" [ "$(cat "$D/v/file")" = precious ]
    check "build, desc planted as a link: desc written as a file" \
        sh -c '[ -f "$1" ] && [ ! -L "$1" ] && [ "$(cat "$1")" = planted ]' sh "$D/work/.ci-out/desc"
    build_case uplink 'printf x >"$OUT/module.zip"; ln -s "$V/secret" "$OUT/upstream-desc"'
    check "build, upstream-desc planted as a link: refused" [ "$RC" != 0 ]
    check "build, upstream-desc planted as a link: file behind it not copied" not_in_desc "$D"
    build_case uphard 'printf x >"$OUT/module.zip"; ln "$V/secret" "$OUT/upstream-desc"'
    check "build, upstream-desc planted as a hard link: refused" [ "$RC" != 0 ]
    check "build, upstream-desc planted as a hard link: file not copied" not_in_desc "$D"
    # upstream commits are released only after they were merged (and reviewed) in main: the
    # build merges nothing and stops when upstream main is not in the dispatched commit
    UP_CASE=new build_case upnew 'printf x >"$OUT/module.zip"'
    check "build, upstream has commits not in main: refused, build() not run" \
        sh -c '[ "$1" != 0 ] && grep -q "has new commits: merge and review them in main first" "$2" && [ ! -e "$3" ]' sh "$RC" "$D/log" "$D/work/.ci-out/module.zip"
    check "build, upstream has commits not in main: nothing merged" \
        sh -c '[ ! -e "$1/work/new.txt" ] && [ "$(git -C "$1/work" rev-list --count HEAD)" = 1 ]' sh "$D"
    UP_CASE=merged build_case upmerged 'printf x >"$OUT/module.zip"'
    check "build, upstream already in main: built, desc names the upstream commit" \
        sh -c '[ "$1" = 0 ] && [ -f "$2/work/.ci-out/module.zip" ] && grep -q "@main $(git -C "$2/up" rev-parse --short=12 HEAD)" "$2/work/.ci-out/desc"' sh "$RC" "$D"
    build_case outlink 'printf x >"$V/module.zip"; mv "$OUT" "$OUT.old"; ln -s "$V" "$OUT"'
    check "build, output folder replaced by a link: refused" [ "$RC" != 0 ]
    check "build, output folder replaced by a link: nothing written behind it" [ ! -e "$D/v/desc" ]
    # the runner's file-command files of the Build step: what the build writes there would become
    # environment and PATH of the Release step (it holds the token and the signing key)
    build_case fctamper 'printf x >"$OUT/module.zip"; echo BASH_ENV=/planted >>"$ACT/envs.txt"; echo /planted >>"$ACT/pathcmd.txt"'
    check "build, the build wrote the step's file-command files: refused, the files emptied" \
        sh -c '[ "$1" != 0 ] && grep -q "the build changed the runner file(s) .*envs.txt .*pathcmd.txt" "$2/log" && [ ! -s "$2/act/envs.txt" ] && [ ! -s "$2/act/pathcmd.txt" ]' sh "$RC" "$D"
    build_case fcclean 'printf x >"$OUT/module.zip"'
    check "build, file-command files untouched: built, the files locked for group and other" \
        sh -c '[ "$1" = 0 ] && [ "$(stat -c %a "$2/act/envs.txt")" = 644 ] && [ "$(stat -c %a "$2/act/pathcmd.txt")" = 644 ]' sh "$RC" "$D"
    NO_FC=1 build_case fcnone 'printf x >"$OUT/module.zip"'
    check "build, no ENV or PATH file-command file named: refused, build() not run" \
        sh -c '[ "$1" != 0 ] && grep -q "is not set: not a runner step" "$2/log" && [ ! -e "$2/work/.ci-out/module.zip" ]' sh "$RC" "$D"
    # The same with the real uid drop (real setpriv and chown; the tester is root in this container):
    # the build user cannot write the 0666 stand-ins at all. A folder under /tmp, which every uid
    # can pass through.
    if [ "$(id -u)" = 0 ]; then
        d=$(mktemp -d /tmp/pd-realuid.XXXXXX) && chmod 755 "$d"
        mkdir -p "$d/work/.forgejo"
        cp "$ROOT/.forgejo/module-ci.sh" "$d/work/.forgejo/module-ci.sh"
        printf 'ACT=%s\nbuild() { %s; }\n' "$d/act" \
            'id -u >"$OUT/uid"; env >"$OUT/env.build"; (echo BASH_ENV=/planted >>"$ACT/envs.txt") 2>/dev/null && echo yes >"$OUT/wrote-env"; printf x >"$OUT/module.zip"' \
            >"$d/work/.forgejo/module-ci.conf"
        git -C "$d/work" init -q -b main && git -C "$d/work" add -A && git -C "$d/work" commit -qm seed
        fc_setup "$d"
        (cd "$d" && SERVER_URL=https://forge.example.invalid REPOSITORY=$REPOSITORY BASE_SHA="$(git -C "$d/work" rev-parse HEAD)" \
            env ${FC_ENV[@]+"${FC_ENV[@]}"} timeout 120 bash "$d/work/.forgejo/module-ci.sh" build "$d/work") >"$d/log" 2>&1
        RC=$?
        check "build, real uid drop: the build user cannot write the step's file-command files, they stay empty, built" \
            sh -c '[ "$1" = 0 ] && [ -f "$2/work/.ci-out/uid" ] && [ ! -e "$2/work/.ci-out/wrote-env" ] && [ ! -s "$2/act/envs.txt" ]' sh "$RC" "$d"
        check "build, real uid drop: no GRADLE_USER_HOME is handed to the build user" \
            sh -c '[ -s "$1/work/.ci-out/env.build" ] && ! grep -q "^GRADLE_USER_HOME=" "$1/work/.ci-out/env.build"' sh "$d"
        [ "$RC" = 0 ] || sed 's/^/    /' "$d/log"
        rm -rf "$d"
    else
        echo "skip build, real uid drop (needs root in the container)"
    fi

    # This repo's own build() (module-ci.conf) runs tests/run.sh before it
    # builds: a failing test fails the build. The upstream check is turned off
    # (no network here) and build.sh is a stub that leaves a zip; tests/run.sh
    # is a stub (exit $2) that saves its environment, or the real suite ("real").
    conf_case() {
        local d="$W/c-$1"
        rm -rf "$d"
        mkdir -p "$d/work/.forgejo" "$d/work/tests"
        if [ "$2" = real ]; then
            cp -R "$ROOT/." "$d/work/"
            rm -rf "$d/work/.git"
        else
            printf '#!/bin/sh\nenv >"$OUT/tests.env"\nexit %s\n' "$2" >"$d/work/tests/run.sh"
        fi
        cp "$ROOT/.forgejo/module-ci.sh" "$d/work/.forgejo/module-ci.sh"
        { cat "$ROOT/.forgejo/module-ci.conf"; echo 'UPSTREAM_URL=""'; } >"$d/work/.forgejo/module-ci.conf"
        printf '#!/bin/sh\nmkdir -p "$OUT_DIR" && printf x >"$OUT_DIR/play-detach-test.zip"\n' >"$d/work/build.sh"
        git -C "$d/work" init -q -b main
        git -C "$d/work" add -A
        git -C "$d/work" commit -qm seed
        : >"$d/setpriv.log"
        fc_setup "$d"
        (
            cd "$d" &&
                PATH="$STUBS:$PATH" SETPRIV_LOG="$d/setpriv.log" SERVER_URL=https://forge.example.invalid REPOSITORY=$REPOSITORY \
                    BASE_SHA="$(git -C "$d/work" rev-parse HEAD)" RELEASE_TOKEN=not-for-the-build RELEASE_SIGN_KEY=not-for-the-build \
                    env ${FC_ENV[@]+"${FC_ENV[@]}"} timeout 900 bash "$d/work/.forgejo/module-ci.sh" build "$d/work"
        ) >"$d/log" 2>&1
        RC=$?
        D=$d
    }
    conf_case tfail 1
    check "build, a test fails: the build fails" sh -c '[ "$1" != 0 ] && grep -q "build failed" "$2" && [ ! -e "$3" ]' sh "$RC" "$D/log" "$D/work/.ci-out/module.zip"
    conf_case tpass 0
    check "build, tests pass: the build passes" sh -c '[ "$1" = 0 ] && [ -f "$2" ]' sh "$RC" "$D/work/.ci-out/module.zip"
    check "build, tests ran with scratch in the build area, under bash, without the token or the signing key" \
        sh -c 'grep -qx "TMPDIR=$2/.ci-home/tmp" "$1" && grep -qx "SH=bash" "$1" && ! grep -q -e "^RELEASE_TOKEN=" -e "^RELEASE_SIGN_KEY=" "$1"' sh "$D/work/.ci-out/tests.env" "$D/work"
    conf_case treal real
    check "build, the real tests/run.sh passes in the build step" [ "$RC" = 0 ]
    [ "$RC" = 0 ] || grep -E '^FAIL|^passed' "$D/log" | sed 's/^/    /'
else
    no "build: setpriv stub not first on PATH"
fi

# release env: an environment entry whose name is no shell identifier stays exported in bash and
# reaches every child; release mode must drop it. Real: the start block cut from module-ci.sh, then a
# child (env) that records its environment.
XW="$W/release-xenv"; rm -rf "$XW"; mkdir -p "$XW"
{ echo 'set -euo pipefail'; sed -n '/^# bash hands environment entries whose names are no shell identifier/,/^fi$/p' "$ROOT/.forgejo/module-ci.sh"; echo 'env > "$XENV_OUT"'; } > "$XW/x.sh"
if (cd "$XW" && env 'X-TOKEN=fixture' 'A.B-TOKEN=fixture' XENV_OUT="$XW/env" bash "$XW/x.sh" release) > "$XW/err" 2>&1 && grep -q '^XENV_OUT=' "$XW/env" && ! grep -q -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env"; then
    ok "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do"
else
    no "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do: $(grep -c -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env" 2>/dev/null) in the child, $(tail -n 1 "$XW/err")"
fi

# release step: the Release step's own curl of module-ci.sh runs without any secret of the step in
# its environment; module-ci.sh (bash) still gets them. Real: the step's run block, cut from the
# workflow; stubbed: curl and bash, which record the secret names in their environment.
SW="$W/release-step"; rm -rf "$SW"; mkdir -p "$SW/bin"
awk '/- name: Release/ { r = 1; next }
     r && !on && /^ *run: \|/ { match($0, /^ */); ind = RLENGTH + 2; on = 1; next }
     on && /^ *$/ { print ""; next }
     on { if (match($0, /^ */) && RLENGTH >= ind) { print substr($0, ind + 1); next } exit }' "$ROOT/.forgejo/workflows/module-release.yml" > "$SW/step.sh"
for t in curl bash; do
    printf '#!/bin/sh\necho "%s=$(env | grep -oE "^(RELEASE_TOKEN|RELEASE_SIGN_KEY|FORGEJO_TOKEN|GITHUB_TOKEN)=" | tr -d = | sort | tr "\\n" ,)" >> "%s"\n' "$t" "$SW/calls" > "$SW/bin/$t"
    chmod 755 "$SW/bin/$t"
done
: > "$SW/calls"
(cd "$SW" && env PATH="$SW/bin:$PATH" RELEASE_TOKEN="$(printf 'fixture-%s' release_token)" RELEASE_SIGN_KEY="$(printf 'fixture-%s' sign_key)" FORGEJO_TOKEN="$(printf 'fixture-%s' forgejo_token)" GITHUB_TOKEN="$(printf 'fixture-%s' github_token)" SERVER_URL=https://forge.invalid REPOSITORY=example/mod BASE_SHA=0 RUN_NUMBER=7 sh step.sh) > "$SW/err" 2>&1
SW_GOT="$(tr '\n' ' ' < "$SW/calls")"
check "release step: its curl of module-ci.sh runs without RELEASE_TOKEN, RELEASE_SIGN_KEY, FORGEJO_TOKEN, GITHUB_TOKEN in its environment, module-ci.sh gets them" [ "$SW_GOT" = "curl= bash=FORGEJO_TOKEN,GITHUB_TOKEN,RELEASE_SIGN_KEY,RELEASE_TOKEN, " ]
[ "$SW_GOT" = "curl= bash=FORGEJO_TOKEN,GITHUB_TOKEN,RELEASE_SIGN_KEY,RELEASE_TOKEN, " ] || echo "     got: $SW_GOT $(tail -n 1 "$SW/err")"

# module-ci.sh prop_get under pipefail, cut from the script and run as it runs it: the first value of
# a key with many lines (module.prop in the zip is build-user data), not a SIGPIPE exit (status 141,
# no error line) from a reader that quits after line 1
PGD="$W/pipefail"; mkdir -p "$PGD"
{ printf 'id=x\nversion=v1-first\n'; awk 'BEGIN { for (i = 0; i < 40000; i++) print "version=v0-dup" }'; } > "$PGD/module.prop"
pg_out=$(bash -c 'set -euo pipefail; eval "$(sed -n "/^prop_get() /p" "$1")"; v="$(prop_get version "$2")"; echo "v=$v"' _ "$ROOT/.forgejo/module-ci.sh" "$PGD/module.prop" 2>&1); pg_rc=$?
check "release: prop_get of a key on 40000 lines under pipefail: the first value, no SIGPIPE exit" [ "$pg_rc:$pg_out" = "0:v=v1-first" ]

# module-ci.sh notes() and the body lines after it, cut from the script and run in a release clone
# whose update.json names the last release 1.0-ci4: the changelog section headed "... after 1.0-ci4"
# as written (backticks, $, quotes, a versionCode line) after a blank line, not the older section,
# not one after a longer version (1.0-ci40) or one where the dot is another character (1x0-ci4), not
# what follows "---"; with no such section the body stays as it was
NTD="$W/notes"
rm -rf "$NTD"; mkdir -p "$NTD"; git init -q "$NTD"
printf '%s\n' '{"version": "1.0-ci4", "versionCode": 5}' > "$NTD/u.json"
printf '%s\n' '# Changelog' '' '### Fork fixes after 1.0-ci3' '' '* an older fix' '' '### Fork fixes after 1.0-ci40' '' '* a later release' '' \
    '### Fork fixes after 1x0-ci4' '' '* another version' '' '### Fork fixes after 1.0-ci4' '' \
    '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999' '' '---' '' '## 0.9' '' '* upstream text' > "$NTD/CL.md"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_prog='/^notes() {/,/^\[ -z "$NOTES" \] || BODY=/p'
nt_run() { (cd "${NT_DIR:-$NTD}" && CHANGELOG_PATH=CL.md UPDATE_JSON_PATH=u.json SRC_SHA="$(git rev-parse "${NT_SRC:-HEAD}")" BODY="$(printf 'Built by module-release #1.\nversionCode 6')" \
    bash -c 'set -euo pipefail; eval "$(sed -n "$2" "$1")"; printf "%s" "$BODY"' _ "$ROOT/.forgejo/module-ci.sh" "$nt_prog" 2>&1); }
nt_got=$(nt_run)
nt_got_rc=$?
nt_want=$(printf '%s\n' 'Built by module-release #1.' 'versionCode 6' '' '### Fork fixes after 1.0-ci4' '' '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999')
printf '%s\n' '{"version": "1.0-ci5", "versionCode": 6}' > "$NTD/u.json"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_none_all=$(nt_run)
nt_none_rc=$?
nt_none_want=$(printf 'Built by module-release #1.\nversionCode 6')
# the warning the release log gets when no section is found (stderr, never in the body)
nt_warn='WARNING: CL.md has no section headed "... after 1.0-ci5": the release text has no list of changes'
nt_none=$(printf '%s\n' "$nt_none_all" | grep -vxF "$nt_warn")
# the same with stdout and stderr apart: the warning goes to stderr only, the body on stdout is the plain one
nt_sep_out=$(cd "$NTD" && CHANGELOG_PATH=CL.md UPDATE_JSON_PATH=u.json SRC_SHA="$(git rev-parse HEAD)" BODY="$(printf 'Built by module-release #1.\nversionCode 6')" \
    bash -c 'set -euo pipefail; eval "$(sed -n "$2" "$1")"; printf "%s" "$BODY"' _ "$ROOT/.forgejo/module-ci.sh" "$nt_prog" 2>"$W/notes-stderr")
nt_sep_rc=$?
# the last release is the one main's tip names (1.0-ci5 now), not the dispatched commit's update.json
# (the first commit, 1.0-ci4): no section, although the dispatched commit's changelog has one after 1.0-ci4
nt_old=$(NT_SRC=HEAD~1 nt_run | grep -vxF "$nt_warn")
# a section longer than the cap: cut to at most 60000 characters (JSON-escaped), from its start
NTB="$W/notes-big"
rm -rf "$NTB"; mkdir -p "$NTB"; git init -q "$NTB"
printf '%s\n' '{"version": "2.0-ci1", "versionCode": 7}' > "$NTB/u.json"
{ printf '%s\n' '### Fork fixes after 2.0-ci1' ''; head -c 70000 /dev/zero | tr '\0' a; echo; } > "$NTB/CL.md"
(cd "$NTB" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_big=$(NT_DIR=$NTB nt_run)
check "release body: the changelog section after the last release, as written, after a blank line; not the older one or what follows ---" [ "$nt_got" = "$nt_want" ]
check "release body: no changelog section after the last release: the body as it was" [ "$nt_none" = "$nt_none_want" ]
check "release body: no changelog section after the last release: exit 0, one warning naming the version, not in the body" \
    sh -c '[ "$1" = 0 ] && [ "$(printf "%s\n" "$2" | grep -cxF "$3")" = 1 ] && [ "$(printf "%s\n" "$2" | grep -c "^WARNING")" = 1 ]' \
    sh "$nt_none_rc" "$nt_none_all" "$nt_warn"
check "release body: no changelog section after the last release: the warning on stderr only, the body on stdout as it was" \
    sh -c '[ "$1" = 0 ] && [ "$2" = "$3" ] && [ "$(cat "$4")" = "$5" ]' sh "$nt_sep_rc" "$nt_sep_out" "$nt_none_want" "$W/notes-stderr" "$nt_warn"
check "release body: a changelog section after the last release: exit 0, no warning" \
    sh -c '[ "$1" = 0 ] && ! printf "%s\n" "$2" | grep -q "^WARNING"' sh "$nt_got_rc" "$nt_got"
check "release body: the last release is read from main's tip, not from the dispatched commit" [ "$nt_old" = "$nt_none_want" ]
check "release body: a section over the cap is cut to at most 60000 characters from its start" \
    python3 -I -c 'import sys
b = sys.argv[1]; head, sep, notes = b.partition("\n\n")
want = "### Fork fixes after 2.0-ci1\n\n" + "a" * 70000
sys.exit(0 if sep and 59000 < len(notes) <= 60000 and want.startswith(notes) else 1)' "$nt_big"

# ---------------------------------------------------------------------------
# A run started again after a newer release: a run whose commit does not contain the newest
# published release would offer older code as an update, so it stops before anything is made or
# published. Every other run goes on as before. The run here is number 3; the releases before it are
# number 2 (an earlier one) and number 4 (one that came out after run 3 was dispatched and failed).
# ---------------------------------------------------------------------------

# in a HISTORY function ($H: the folder of the case):
# past_commit <text>: a commit on main, its id in C
past_commit() {
    echo "$1" >"$H/seed/code.txt"
    git -C "$H/seed" add -A
    git -C "$H/seed" commit -qm "$1"
    git -C "$H/seed" push -q "$H/forge/$REPOSITORY.git" main
    C=$(git -C "$H/seed" rev-parse HEAD)
}
# past_stray: a commit on top of C that is on no branch, its id in STRAY
past_stray() { STRAY=$(git -C "$H/seed" commit-tree "$C^{tree}" -p "$C" -m stray); }
# past_release <tag> <versionCode> <commit> [draft|pre|hand|notag]: a release at the top of the
# forge's list, with the text and the tag the release step gives it. draft: no tag yet; pre: a
# pre-release; hand: made by hand, no versionCode in its text; notag: its tag is gone
past_release() {
    case "${4:-}" in draft | notag) ;; *) git -C "$H/seed" push -q "$H/forge/$REPOSITORY.git" "$3:refs/tags/$1" ;; esac
    python3 -I - "$H/state/releases.json" "$H/forge/$REPOSITORY" "$@" <<'PY'
import json, os, sys
path, web, tag, vc, sha = sys.argv[1:6]
kind = (sys.argv[6:] or [""])[0]
rels = json.load(open(path)) if os.path.exists(path) else []
body = (f"Built by module-release #{tag.rsplit('-', 1)[-1].lstrip('cifork')} from {sha[:12]} (test build).\nversionCode {vc}\n"
        f"sha256 {'0' * 64}  mod-{tag}.zip\nupdateJson {web}/raw/branch/main/.forgejo/update.json")
if kind == "hand": body = "A release made by hand."
rels.insert(0, {"id": 20 + len(rels), "tag_name": tag, "target_commitish": "main" if kind in ("draft", "hand") else sha,
                "name": "mod " + tag, "body": body, "draft": kind == "draft", "prerelease": kind == "pre"})
json.dump(rels, open(path, "w"))
PY
}
# past_feed <tag> <versionCode>: the commit of update.json and module.prop that ends a release
past_feed() {
    printf '{\n  "version": "%s",\n  "versionCode": %s,\n  "zipUrl": "%s",\n  "changelog": ""\n}\n' \
        "$1" "$2" "$H/forge/$REPOSITORY/releases/download/$1/mod-$1.zip" >"$H/seed/.forgejo/update.json"
    printf 'id=mod\nname=Mod\nversion=%s\nversionCode=%s\nupdateJson=%s\n' \
        "$1" "$2" "$H/forge/$REPOSITORY/raw/branch/main/.forgejo/update.json" >"$H/seed/module.prop"
    past_commit "update.json: $1 (versionCode $2)"
}

# nothing made or published: no request that changes the forge, no push, every branch and tag as it
# was, no zip of the release
nothing_released() {
    [ "$RC" != 0 ] && [ ! -f "$D/state/published" ] && ! grep -qsE '^(POST|PATCH|PUT|DELETE)' "$D/state/calls.tsv" &&
        ! awk -F'\t' '$1 == "push" { p = 1 } END { exit !p }' "$D/state/git-env.tsv" &&
        [ "$(git --git-dir="$D/forge/$REPOSITORY.git" for-each-ref)" = "$(cat "$D/state/refs-before")" ] &&
        [ -z "$(find "$D/run" -name 'mod-*.zip*')" ]
}
# the run failed and its output has a line about the newer release (by its tag, its commit or in words); the line about
# the raised versionCode, which every run may print, is none. $1: that tag, else v1.0-ci4
says_newer_release() {
    [ "$RC" != 0 ] && grep -v ' is not above ' "$D/log" |
        grep -qiE -e "${1:-v1.0-ci4}|$(printf %.7s "$NEWER")|newer|newest|latest|last release|published|contain|ancestor|older"
}
refused_for_newer() { nothing_released && says_newer_release "$@"; }
# released from the dispatched commit with versionCode $1
released_from_base() {
    [ "$RC" = 0 ] && [ -f "$D/state/published" ] && released_vc "$1" && grep -q "from $(cut -c1-12 "$D/state/base") " "$D/state/draft.json"
}
show_log() { sed 's/^/    /' "$D/log"; }

# the newer release is of the commit right after the dispatched one
past_newer() {
    past_commit one; BASE=$C
    past_commit two; NEWER=$C
    past_release v1.0-ci4 6 "$NEWER"; past_feed v1.0-ci4 6
}
# (the name of the case is in every path of its log: no word that says_newer_release looks for)
HISTORY=past_newer release_case again v1.0
check "run started again after a newer release: refused, nothing made or published" nothing_released
check "run started again after a newer release: update.json still offers the newer release" [ "$(main_vc)" = 6 ]
check "run started again after a newer release: the output says why" says_newer_release
check "run started again after a newer release: token in no argv and no output, header file removed" \
    sh -c '! grep -rqsF "$2" "$1/log" "$1/state" && for f in $(cut -f7 "$1/state/calls.tsv" 2>/dev/null | sort -u); do [ "$f" = - ] || [ ! -e "$f" ] || exit 1; done' sh "$D" "$TOKEN"

past_between() {
    past_commit one; past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
    past_commit three; NEWER=$C
    past_release v1.0-ci4 7 "$NEWER"; past_feed v1.0-ci4 7
    past_commit four; past_commit five
}
HISTORY=past_between release_case between v1.0
check "run started again, its commit contains the last release but one, not the newest, and main moved on: refused with the reason" refused_for_newer

# the newer release came out, but its run ended before the commit of update.json
past_nofeed() {
    past_commit one; past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
    past_commit three; NEWER=$C
    past_release v1.0-ci4 7 "$NEWER"
}
HISTORY=past_nofeed release_case nofeed v1.0
check "run started again after a newer release that update.json does not name yet: refused with the reason" refused_for_newer

# the forge sorts its list by date, not by versionCode
past_order() {
    past_commit one; BASE=$C
    past_commit two; NEWER=$C
    past_release v1.0-ci4 7 "$NEWER"
    past_release v1.0-ci2 6 "$BASE"
    past_release by-hand 0 "$BASE" hand
    past_feed v1.0-ci4 7
}
HISTORY=past_order release_case order v1.0
check "run started again, the newest release is not at the top of the forge's list: refused with the reason" refused_for_newer

past_covered() {
    past_commit one; BASE=$C
    past_commit two; NEWER=$C
    past_release v1.0-ci4 6 "$NEWER"; past_feed v1.0-ci4 6
    past_release v1.0-ci5 40 "$BASE" pre
    past_release v1.0-ci6 50 "$BASE" draft
}
HISTORY=past_covered release_case covered v1.0
check "run started again after a newer release, a pre-release and a draft have a higher versionCode: refused with the reason" refused_for_newer

# the commit counts, not the versionCode: the dispatched commit builds 5, the newer release has 4
# (its commit took back a raised versionCode)
past_lower() {
    past_commit one; BASE=$C
    past_commit two; NEWER=$C
    past_release v1.0-ci4 4 "$NEWER"; past_feed v1.0-ci4 4
}
HISTORY=past_lower release_case lower v1.0
check "run started again after a newer release with a lower versionCode than this run builds: refused with the reason" refused_for_newer

# neither commit contains the other: the dispatched one came to main with a merge after the release
past_side() {
    past_commit one
    git -C "$H/seed" checkout -q -b topic
    echo topic >"$H/seed/topic.txt"
    git -C "$H/seed" add topic.txt
    git -C "$H/seed" commit -qm topic
    BASE=$(git -C "$H/seed" rev-parse HEAD)
    git -C "$H/seed" checkout -q main
    past_commit two; NEWER=$C
    past_release v1.0-ci4 6 "$NEWER"; past_feed v1.0-ci4 6
    git -C "$H/seed" merge -q -m merge topic
    git -C "$H/seed" push -q "$H/forge/$REPOSITORY.git" main
}
HISTORY=past_side release_case merged v1.0
check "run of a commit from a branch merged after the newest release: refused with the reason" refused_for_newer

# nor does the run number count: a new run dispatched on an old commit
past_late() {
    past_commit one; BASE=$C
    past_commit two; NEWER=$C
    past_release v1.0-ci2 6 "$NEWER"; past_feed v1.0-ci2 6
}
HISTORY=past_late release_case late v1.0
check "new run of a commit before the newest release: refused with the reason" refused_for_newer v1.0-ci2

# What goes on as before.
past_tip() {
    past_commit one; past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
}
HISTORY=past_tip release_case tip v1.0
check "run on the tip of main after a release: released one above it" released_from_base 7
[ "$RC" = 0 ] || show_log
check "run on the tip of main after a release: the version, the zip, the publish and update.json in the output, no error" \
    sh -c 'grep -qx "==> version v1.0-ci3 versionCode 7 tag v1.0-ci3" "$1" && grep -q "^==> zip mod-v1.0-ci3.zip sha256 " "$1" &&
        grep -qx "==> published v1.0-ci3" "$1" && grep -q "^==> done: .*/update.json -> v1.0-ci3$" "$1" && ! grep -q "^ERROR" "$1"' sh "$D/log"
RACE=1 HISTORY=past_tip release_case tiprace v1.0
check "run after a release, main moves while it runs: released" released_from_base 7
check "run after a release, main moves while it runs: the commit in between kept" \
    git --git-dir="$D/forge/$REPOSITORY.git" cat-file -e main:foreign.txt

past_moved() {
    past_tip
    past_commit three; past_commit four
}
HISTORY=past_moved release_case moved v1.0
check "failed run started again, no newer release, main moved on with other commits: released" released_from_base 7
check "failed run started again, no newer release, main moved on with other commits: they are kept" \
    [ "$(git --git-dir="$D/forge/$REPOSITORY.git" show main:code.txt)" = four ]

# the commit of update.json comes after the released commit: neither of these two contains it
past_same() {
    past_commit one; BASE=$C
    past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
}
HISTORY=past_same release_case same v1.0
check "the commit of the last release once more with a new run number: released one above it" released_from_base 7
past_twice() {
    past_commit one; BASE=$C
    past_release v1.0-ci4 6 "$C"; past_feed v1.0-ci4 6
}
HISTORY=past_twice release_case twice v1.0
check "failed run started again after a later run released the same commit: released one above it" released_from_base 7
past_during() {
    past_commit one; past_release v1.0-ci2 6 "$C"
    past_commit two; BASE=$C
    past_feed v1.0-ci2 6
}
HISTORY=past_during release_case during v1.0
check "a commit that came to main while the last release ran, before its update.json: released" released_from_base 7

# the last release is public, but its run ended before the commit of update.json
past_unfed() {
    past_commit one; past_release v1.0-ci1 6 "$C"; past_feed v1.0-ci1 6
    past_commit two; past_release v1.0-ci2 7 "$C"
    past_commit three; BASE=$C
}
HISTORY=past_unfed release_case unfed v1.0
check "run after a release that update.json does not name, its commit contained: released one above that release" released_from_base 8
# the same for this very run: its own release is public already
past_own() {
    past_commit one; past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
    past_release v1.0-ci3 7 "$C"
}
HISTORY=past_own release_case own v1.0
check "run started again after its own release came out: stops at the existing release, nothing made twice" \
    sh -c '[ "$1" != 0 ] && grep -qF "ERROR: release v1.0-ci3 exists" "$2/log" && ! grep -qE "^(POST|PATCH|DELETE)" "$2/state/calls.tsv" &&
        [ "$(git --git-dir="$3" for-each-ref)" = "$(cat "$2/state/refs-before")" ]' sh "$RC" "$D" "$D/forge/$REPOSITORY.git"

# a tag alone is no release: upstream's tags are in the clone too, here one on a commit main lacks
past_tagonly() {
    past_commit one; past_stray
    git -C "$H/seed" push -q "$H/forge/$REPOSITORY.git" "$STRAY:refs/tags/v9.0"
    past_commit two; BASE=$C
}
HISTORY=past_tagonly release_case tagonly v1.0
check "first release, a tag without a release is on a commit main does not have: released" released_from_base 5

# nor do these stop a run for ever: main contains none of their commits
past_hand() {
    past_commit one; past_stray; past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
    past_release v9.0 0 "$STRAY" hand
}
HISTORY=past_hand release_case hand v1.0
check "run after a hand-made release without a versionCode, its commit not on main: released" released_from_base 7
past_old() {
    past_commit one; past_stray; past_release v1.0-ci1 6 "$STRAY"
    past_commit two; past_release v1.0-ci2 7 "$C"; past_feed v1.0-ci2 7
    past_commit three; BASE=$C
}
HISTORY=past_old release_case old v1.0
check "run after a release, an older release is of a commit not on main: released" released_from_base 8
past_notag() {
    past_commit one
    past_release v1.0-ci2 6 0123456789abcdef0123456789abcdef01234567 notag; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
}
HISTORY=past_notag release_case notag v1.0
check "run after a release whose tag and commit are gone from the repository: released one above it" released_from_base 7

# drafts and pre-releases are no published release (whether a pre-release raises the versionCode is
# left open here: above what update.json offers is enough)
past_draft() {
    past_commit one; past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
    past_commit three; past_release v1.0-ci4 50 "$C" draft
}
HISTORY=past_draft release_case draft v1.0
check "failed run started again, a later commit has only a draft: released, the draft not counted" released_from_base 7
past_pre() {
    past_commit one; past_release v1.0-ci2 6 "$C"; past_feed v1.0-ci2 6
    past_commit two; BASE=$C
    past_commit three; past_release v1.0-ci4 40 "$C" pre
}
HISTORY=past_pre release_case pre v1.0
PRE_VC=$(main_vc)
check "failed run started again, a later commit has only a pre-release: released above update.json" \
    sh -c '[ "$1" = true ] && [ "$2" -gt 6 ]' sh "$(released_from_base "$PRE_VC" && echo true)" "${PRE_VC:-0}"

# an update.json with fewer keys, of a release with the older kind of tag
past_oldfeed() {
    past_commit one; past_release v1.0-fork2 6 "$C"
    printf '{"version": "v1.0-fork2", "versionCode": 6}\n' >"$H/seed/.forgejo/update.json"
    past_commit "update.json: v1.0-fork2"; BASE=$C
}
HISTORY=past_oldfeed release_case oldfeed v1.0
check "run after a release with an older kind of update.json and tag: released one above it" released_from_base 7

# ---------------------------------------------------------------------------
# The forge fails for a moment during the release step: a server error with a text in front of the good
# answer, a connection refused or reset while it restarts, a fetch or a push of main that does not get
# through. Reads are asked again and only the good answer counts, writes are sent once, update.json gets
# five tries with a pause between them. FAULTS, FETCHES and PUSHES say what fails (see the curl stub
# and the git wrapper above); every pause only moves the clock of the case.
# ---------------------------------------------------------------------------

# later <arguments of release_case>: that case at the side of the others, eight at a time
LATER=0 LATER_CASES=""
later() {
    LATER_CASES="$LATER_CASES $1"
    (
        release_case "$@"
        printf 'RC=%q D=%q TAG=%q UPDATE_URL=%q MAIN_PROP=%q\n' "$RC" "$D" "$TAG" "$UPDATE_URL" "$MAIN_PROP" >"$W/$1.vars"
    ) &
    LATER=$((LATER + 1))
    [ $((LATER % 8)) != 0 ] || wait
}
# seen <case>: the results of that case are the ones the checks below look at
seen() { RC=lost D="$W/$1"; . "$W/$1.vars"; }

# tries <what>: how often it was asked, repeats by curl itself counted too
tries() { awk -F'\t' -v w="$1" '$3 == w { n++ } END { print n + 0 }' "$D/state/tries.tsv"; }
git_tries() { awk -F'\t' -v op="$1" '$1 == op { n++ } END { print n + 0 }' "$D/state/git-net.tsv" 2>/dev/null || echo 0; }
waited() { cat "$D/state/clock"; }
forge_main() { git --git-dir="$D/forge/$REPOSITORY.git" "$@"; }
main_commits() { forge_main rev-list --count main; }
# released with versionCode $1, update.json on main names it, no draft or release deleted
went_well() { [ "$RC" = 0 ] && [ -f "$D/state/published" ] && [ ! -f "$D/state/deleted" ] && released_vc "$1"; }
# ended with an error before the publish and the draft is gone
draft_gone() { [ "$RC" != 0 ] && [ ! -f "$D/state/published" ] && [ -f "$D/state/deleted" ]; }
# the release is out, the run ended with an error, nothing deleted, main as it was
out_but_unfed() {
    [ "$RC" != 0 ] && [ -f "$D/state/published" ] && [ "$(tries delete)" = 0 ] && [ "$(main_commits)" = 1 ]
}
# the log names the status $1 (the folder of the case is in many lines: taken out first)
log_names() { sed "s|$W||g" "$D/log" | grep -qw -e "$1"; }
# asked again after a pause, given up within three minutes (with room for other ways to count it)
gave_up_in_time() { [ "$(tries "$1")" -gt 1 ] && [ "$(waited)" -ge 1000 ] && [ "$(waited)" -le 180000 ]; }
# the forge got every request that changes something once at most
writes_once() {
    awk -F'\t' '$1 != "GET" && $1 != "HEAD" && seen[$1 " " $2]++ { bad = 1 } END { exit bad }' "$D/state/tries.tsv"
}
# there is time between each try for update.json and the next (a try starts with its fetch)
pause_between_tries() {
    awk -F'\t' '$1 == "fetch" { if (n++ && $2 <= last) bad = 1; last = $2 } END { exit !(n > 1 && !bad) }' "$D/state/git-net.tsv"
}

# a published release above update.json: the answer of the release list decides about the versionCode
FAIL_LIST='[{"id": 3, "draft": false, "body": "Built by module-release #2 from 0123456789ab (test build).\nversionCode 9"}]'
# release_files that writes one more file, from the values of the run
MORE_FILES='release_files() { printf "%s %s\n" "$VERSION" "$VC" >extra.txt; RELEASE_FILES=extra.txt; }'
HAVE_KEY=""
[ -z "${KEY_B64:-}" ] || [ ! -s "$W/sign.pub" ] || HAVE_KEY=1

# reads
RELEASES=$FAIL_LIST FAULTS="list:500:1" later errlist v1.0
FAULTS="freerelease:502:1 freetag:503:1" later errfree v1.0
FAULTS="asset:503:1" later errasset v1.0
FAULTS="back:504:1" later errback v1.0
FAULTS="tag:502:1" later errtag v1.0
FAULTS="state:500:1" later errstate v1.0 back
RELEASES=$FAIL_LIST FAULTS="list:refused:4" later awaylist v1.0
FAULTS="freerelease:refused:4 freetag:refused:4" later awayfree v1.0
FAULTS="asset:refused:4" later awayasset v1.0
FAULTS="back:refused:4" later awayback v1.0
FAULTS="tag:refused:4" later awaytag v1.0
FAULTS="state:refused:4" later awaystate v1.0 back
FAULTS="asset:reset:4 back:reset:4" later cutoffbefore v1.0
FAULTS="tag:reset:4" later cutoffafter v1.0
FAULTS="tag:refused:2 tag:502:1" later comesback v1.0
FAULTS="tag:silent:75" later silentafter v1.0
FAULTS="tag:refused:ever" later goneafter v1.0
FAULTS="list:refused:ever" later gonebefore v1.0
if [ -n "$HAVE_KEY" ]; then
    SIGN_KEY=$KEY_B64 SIGN_PUB="$W/sign.pub" FAULTS="sigasset:502:1 backsig:502:1" later errsig v1.0
    SIGN_KEY=$KEY_B64 SIGN_PUB="$W/sign.pub" FAULTS="sigasset:refused:4 backsig:refused:4" later awaysig v1.0
fi
RELEASES=$FAIL_LIST FAULTS="list:403:1" later nolist v1.0
RELEASES=$FAIL_LIST FAULTS="list:emptylist:1" later errlooksgood v1.0
FAULTS="asset:404:1" later noasset v1.0
FAULTS="asset:499:1" later lastclient v1.0
FAULTS="back:404:1" later noback v1.0
FAULTS="tag:404:1" later notag2 v1.0
FAULTS="tag:502:1 tag:404:1" later errthennone v1.0
FAULTS="freerelease:403:1" later nofree v1.0
FAULTS="list:500:999" later errlistever v1.0
FAULTS="asset:503:999" later errassetever v1.0
FAULTS="state:502:999" later errstateever v1.0 back
RELEASES=$FAIL_LIST FAULTS="list:cut:1" later halflist v1.0
FAULTS="asset:cut:1" later halfasset v1.0
FAULTS="back:cut:1" later halfback v1.0
FAULTS="tag:cut:1" later halftag v1.0
# writes
FAULTS="create:502:1" later errcreate v1.0
FAULTS="upload:502:1" later errupload v1.0
FAULTS="publish:502:1" later errpublish v1.0
FAULTS="delete:502:1" later errdelete v1.0 back
FAULTS="create:refused:4" later awaycreate v1.0
FAULTS="upload:refused:4" later awayupload v1.0
FAULTS="publish:refused:4" later awaypublish v1.0
FAULTS="publish:refused:ever" later gonepublish v1.0
# update.json
FETCHES=x later nofetch v1.0
PUSHES=x FETCHES=.x later nopushfetch v1.0
FETCHES=xxxx later fifthfetch v1.0
FETCHES=xxxxx later nofetches v1.0
FETCHES=x.x.. PUSHES=xx later mixedlands v1.0
FETCHES=x.x.x PUSHES=xx later mixedends v1.0
PUSHES=rrrrr later nopushes v1.0
RACE=1 FETCHES=.x later movednofetch v1.0
PUSHES=l FETCHES=.x later landednofetch v1.0
CONF_MORE=$MORE_FILES FETCHES=x PUSHES=r later morefiles v1.0
CONF_MORE=$MORE_FILES PUSHES=rrrr later fifthpush v1.0
FAULTS="feed:old:4" later fourold v1.0
FAULTS="feed:old:5" later fiveold v1.0
FAULTS="feed:refused:4" later awayfeed v1.0
FAULTS="anon:refused:15" later awayanon v1.0
later nofaults v1.0
FAULTS="back:ended:1" later ended v1.0
wait

# A server error with a text, then the good answer: the reader gets the good one only
seen errlist
check "release list, a server error first: the good answer counts, released above the release it names" went_well 10
seen errfree
check "the questions whether release and tag are free, a server error first: released" went_well 5
seen errasset
check "address of the uploaded zip, a server error first: released" went_well 5
seen errback
check "download of the zip for the check, a server error first: released" went_well 5
seen errtag
check "tag after the publish, a server error first: released, update.json names the release" went_well 5
seen errstate
check "state of the draft at a failed run's end, a server error first: the draft is deleted" draft_gone
if [ -n "$HAVE_KEY" ]; then
    seen errsig
    check "address and download of the signature, a server error first: released" went_well 5
fi

# The forge restarts and is away for some seconds
seen awaylist
check "forge away for some seconds at the release list: released above the release it names" went_well 10
seen awayfree
check "forge away for some seconds at the questions whether release and tag are free: released" went_well 5
seen awayasset
check "forge away for some seconds after the upload: released" went_well 5
seen awayback
check "forge away for some seconds at the download of the zip for the check: released" went_well 5
seen awaytag
check "forge away for some seconds after the publish: released, update.json names the release" went_well 5
seen awaystate
check "forge away for some seconds at a failed run's end: the draft is deleted" draft_gone
if [ -n "$HAVE_KEY" ]; then
    seen awaysig
    check "forge away for some seconds at the address and the download of the signature: released" went_well 5
fi
seen cutoffbefore
check "connections reset for some seconds before the publish: released" went_well 5
seen cutoffafter
check "connections reset for some seconds after the publish: released, update.json names the release" went_well 5
seen comesback
check "forge away, then a server error, then well again after the publish: released" went_well 5
seen silentafter
check "host of the forge down for 75 seconds after the publish: released, update.json names the release" went_well 5
seen goneafter
check "forge away for good after the publish: asked again with pauses, given up in time with an error" \
    eval 'out_but_unfed && gave_up_in_time tag'
seen gonebefore
check "forge away for good at the release list: asked again with pauses, given up in time, nothing made" \
    eval 'no_draft_request "cannot read the release list" && gave_up_in_time list'
seen awayupload
check "forge away for some seconds at the upload: the draft is deleted when it is back" draft_gone
seen awaypublish
check "forge away for some seconds at the publish: the draft is deleted when it is back" draft_gone

# An answer that says no is an answer: no second question, no pause
seen nolist
check "release list refused with a client error: ends at once, nothing made, the status in the log" \
    eval 'no_draft_request "cannot read the release list" && [ "$(tries list):$(waited)" = 1:0 ] && log_names 403'
seen errlooksgood
check "release list refused with a text that reads like an empty list: an error all the same, nothing made" \
    no_draft_request "cannot read the release list"
seen noasset
check "address of the zip not found: ends at once, the draft deleted, the status in the log" \
    eval 'draft_gone && [ "$(tries asset):$(waited)" = 1:0 ] && log_names 404'
seen lastclient
check "address of the zip, the last status before the server errors: ends at once, the draft deleted" \
    eval 'draft_gone && [ "$(tries asset):$(waited)" = 1:0 ] && log_names 499'
seen noback
check "zip for the check not found: ends at once, the draft deleted, the status in the log" \
    eval 'draft_gone && [ "$(tries back):$(waited)" = 1:0 ] && log_names 404'
seen notag2
check "tag not found after the publish: ends at once with an error, the release stays, main unchanged" \
    eval 'out_but_unfed && [ "$(tries tag):$(waited)" = 1:0 ] && log_names 404'
seen errthennone
check "tag after the publish, a server error, then not found: ends there with an error, the release stays" \
    eval 'out_but_unfed && [ "$(tries tag)" = 2 ] && log_names 404'
seen nofree
check "the question whether the release is free gets a client error: ends at once, nothing made" \
    eval 'no_draft_request "release v1.0-ci3 exists (or the check failed)" && [ "$(tries freerelease):$(waited)" = 1:0 ]'

# Server errors without end, half answers
seen errlistever
check "release list, only server errors: given up in time, nothing made" \
    eval 'no_draft_request "cannot read the release list" && gave_up_in_time list'
seen errassetever
check "address of the zip, only server errors: given up in time, the draft deleted" eval 'draft_gone && gave_up_in_time asset'
seen errstateever
check "state of the draft, only server errors: nothing deleted, the log asks for a check by hand" \
    eval '[ "$RC" != 0 ] && [ "$(tries delete)" = 0 ] && gave_up_in_time state && grep -q "release 7 not deleted.*check it by hand" "$D/log"'
seen halflist
check "half a release list: never taken as the list" \
    eval 'went_well 10 || no_draft_request "cannot read the release list"'
seen halfasset
check "half an answer with the address of the zip: never taken as the address" eval 'went_well 5 || draft_gone'
seen halfback
check "half a zip downloaded for the check: never published on it" eval 'went_well 5 || draft_gone'
seen halftag
check "half an answer about the tag after the publish: never taken as the tag, the release stays" eval 'went_well 5 || out_but_unfed'

# What changes something on the forge is sent once
seen errcreate
check "draft request gets a server error: sent once, nothing uploaded, its tag logged for a check by hand" \
    eval '[ "$RC" != 0 ] && [ "$(tries create):$(tries upload):$(tries publish)" = 1:0:0 ] && grep -qF "the draft request for $TAG failed or its reply was lost" "$D/log"'
seen errupload
check "upload gets a server error: sent once, the draft deleted" eval 'draft_gone && [ "$(tries upload)" = 1 ]'
seen errpublish
check "publish request gets a server error: sent once, the draft deleted" eval 'draft_gone && [ "$(tries publish)" = 1 ]'
seen errdelete
check "delete of the draft gets a server error: sent once, the run ends with an error" \
    eval '[ "$RC" != 0 ] && [ "$(tries delete)" = 1 ] && [ ! -f "$D/state/published" ]'
seen awaycreate
check "forge away at the draft request: sent once, nothing uploaded, its tag logged for a check by hand" \
    eval '[ "$RC" != 0 ] && [ "$(tries create):$(tries upload):$(tries publish)" = 1:0:0 ] && grep -qF "the draft request for $TAG failed or its reply was lost" "$D/log"'
seen gonepublish
check "forge away for good at the publish: sent once, nothing deleted unasked, the log asks for a check by hand" \
    eval '[ "$RC" != 0 ] && [ "$(tries publish):$(tries delete)" = 1:0 ] && grep -q "release 7 not deleted.*check it by hand" "$D/log"'

# The tries for update.json
seen nofetch
check "update.json, the first fetch of main fails: the next try gets it to main" \
    eval 'went_well 5 && [ "$(git_tries fetch):$(main_commits)" = 2:2 ]'
seen nopushfetch
check "update.json, the push and the fetch after it fail: the next try gets it to main" \
    eval 'went_well 5 && [ "$(git_tries fetch):$(main_commits)" = 3:2 ]'
seen fifthfetch
check "update.json, only the last of the five fetches gets through: on main" \
    eval 'went_well 5 && [ "$(git_tries fetch):$(main_commits)" = 5:2 ]'
seen nofetches
check "update.json, all five fetches fail: ends with an error after the fifth, nothing pushed, the release stays" \
    eval 'out_but_unfed && [ "$(git_tries fetch):$(git_tries push)" = 5:0 ] && grep -q "^ERROR: .*update\.json" "$D/log"'
check "update.json, all five fetches fail: a pause between each try and the next" \
    eval '[ "$(git_tries fetch)" = 5 ] && pause_between_tries'
seen mixedlands
check "update.json, fetches and pushes fail in turn, the fifth try gets through: on main" \
    eval 'went_well 5 && [ "$(git_tries fetch):$(git_tries push):$(main_commits)" = 5:3:2 ]'
seen mixedends
check "update.json, fetches and pushes fail in turn: counted together, ends with an error after five tries" \
    eval 'out_but_unfed && [ "$(git_tries fetch):$(git_tries push)" = 5:2 ] && grep -q "^ERROR: .*update\.json" "$D/log"'
seen nopushes
check "update.json, every push refused: a pause between each try and the next" \
    eval '[ "$RC" != 0 ] && [ "$(git_tries push)" = 5 ] && pause_between_tries'
seen movednofetch
check "update.json, main moved and the next fetch fails: on the new tip of main, the commit in between kept" \
    eval 'went_well 5 && [ "$(main_commits)" = 3 ] && forge_main cat-file -e main:foreign.txt'
seen landednofetch
check "update.json, the push landed with its reply lost and the next fetch fails: seen as done, one commit" \
    eval 'went_well 5 && [ "$(git_tries push):$(main_commits)" = 1:2 ]'
# update.json, module.prop and the file of release_files in one commit on main
all_files_in_one_commit() {
    [ "$(main_commits)" = 2 ] && synced v1.0-ci3 && [ "$(forge_main show main:extra.txt)" = "v1.0-ci3 5" ] &&
        [ "$(forge_main diff-tree -r --name-only --no-commit-id main | tr '\n' ' ')" = ".forgejo/update.json extra.txt module.prop " ]
}
seen morefiles
check "update.json, a fetch fails and then a push: module.prop and the files of the project come with it in one commit" \
    eval 'went_well 5 && all_files_in_one_commit'
seen fifthpush
check "update.json, only the last of the five pushes gets through: on main with all files in one commit" \
    eval 'went_well 5 && [ "$(git_tries push)" = 5 ] && all_files_in_one_commit'

# The last look at update.json and the public downloads keep their own tries
seen fourold
check "public update.json is still the old one for four looks: the fifth counts" \
    eval 'went_well 5 && [ "$(tries feed)" = 5 ]'
seen fiveold
check "public update.json is still the old one at the fifth look: an error that names both versions, nothing deleted" \
    eval '[ "$RC" != 0 ] && [ "$(tries feed):$(tries delete)" = 5:0 ] && grep -qF "answers versionCode '"'1'"', expected 5" "$D/log"'
seen awayfeed
check "forge away for some seconds at the last look at update.json: released" went_well 5
seen awayanon
check "forge away for a quarter of a minute at the public download: released" went_well 5

# A run without failures, and what no run may do
seen nofaults
check "release without failures: no pause, every question and every request once" \
    eval 'went_well 5 && [ "$(waited)" = 0 ] && [ "$(git_tries fetch):$(git_tries push)" = 1:1 ] && [ -z "$(cut -f3 "$D/state/tries.tsv" | sort | uniq -d)" ]'
seen ended
check "release ended by a signal: the folder with the token and the answers is removed" \
    eval '[ -f "$D/state/signalled" ] && [ "$RC" != lost ] && header_file_0600_and_gone "$D" && [ -z "$(ls -A "$D/tmp")" ]'
# in_all <check>: it holds for every case of this block
in_all() {
    local c n=0
    for c in $LATER_CASES; do
        seen "$c"
        n=$((n + 1))
        eval "$1" || { echo "     not in: $c"; return 1; }
    done
    [ "$n" -gt 0 ]
}
check "releases with failures: every draft request, upload, publish and delete sent once" in_all writes_once
check "releases with failures: the token in no argv and no output" \
    in_all 'no_token_in_argv "$D" && ! grep -qF "$TOKEN" "$D/log" && [ ! -e "$D/state/token-env" ]'
check "releases with failures: every curl call has time limits, every API call gets the token from a file" \
    in_all 'all_calls_time_limited "$D" && api_auth_from_file "$D"'
check "releases with failures: no temporary file and no answer of the forge left" \
    in_all 'header_file_0600_and_gone "$D" && [ -z "$(ls -A "$D/tmp")" ] && ! grep -rqs answer-of-the-forge "$D/run"'
