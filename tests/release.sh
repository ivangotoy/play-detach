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
# (the git on PATH is the wrapper below, which logs calls of the script under test)
S=$CURL_STATE
printf '%s\n' "$*" >>"$S/argv.log"
# a child of the release step that got the token in its environment
[ -z "${RELEASE_TOKEN+x}${FORGEJO_TOKEN+x}${GITHUB_TOKEN+x}" ] || echo curl >>"$S/token-env"
[ -z "${RELEASE_SIGN_KEY+x}" ] || echo curl >>"$S/key-env"
m=GET out="" w="" url="" upload="" data="" ct=- mt=- retry=- auth=none hfile=- hmode=- fail=""
while [ $# -gt 0 ]; do
    case "$1" in
        -X) m=$2; shift ;;
        -o) out=$2; shift ;;
        -w) w=$2; shift ;;
        -F) upload=${2#attachment=@}; shift ;;
        --connect-timeout) ct=$2; shift ;;
        --max-time) mt=$2; shift ;;
        --retry) retry=$2; shift ;;
        -H)
            case "$2" in
                @*)
                    hfile=${2#@}
                    hmode=$(stat -c %a "$hfile" 2>/dev/null || echo missing)
                    if [ "$(cat "$hfile" 2>/dev/null)" = "Authorization: token $CURL_SECRET" ]; then auth=file-ok; else auth=file-bad; fi ;;
                Authorization:*) auth=literal ;;
            esac
            shift ;;
        -d) data=$2; shift ;;
        --fail | --fail-with-body) fail=1 ;;
        --*) ;;
        -*f*) fail=1 ;;
        -*) ;;
        *) url=$1 ;;
    esac
    shift
done
# one line per call: method url connect-timeout max-time retry auth header-file mode
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$m" "$url" "$ct" "$mt" "$retry" "$auth" "$hfile" "$hmode" >>"$S/calls.tsv"
api="$SERVER_URL/api/v1/repos/$REPOSITORY"
web="$SERVER_URL/$REPOSITORY"
say() { if [ -n "$out" ]; then printf '%s' "$1" >"$out"; else printf '%s' "$1"; fi; }
# answer <status> <body>: with -w the status follows the body; a 404 ends a --fail call with 22
answer() {
    say "$2"
    [ -z "$w" ] || printf '%s' "$1"
    [ "$1" != 404 ] || [ -z "$fail" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
    exit 0
}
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
case "$m $url" in
    # the release list: $S/releases.json, else none; "listfail": the call fails
    "GET $api/releases?"*)
        [ "$CURL_FAIL" = listfail ] && exit 22
        say "$(rels list "$url")" ;;
    "GET $api/releases/latest")
        r=$(rels latest) || not_found
        answer 200 "$r" ;;
    "GET $api/releases/tags/"*)
        r=$(rels tag "${url##*/}") || not_found
        answer 200 "$r" ;;
    # a tag: one of the forge's repo, or the one the publish request of this run makes
    "GET $api/tags/"*)
        sha=$("$CURL_GIT" --git-dir="$SERVER_URL/$REPOSITORY.git" rev-parse -q --verify "refs/tags/${url##*/}^{commit}")
        [ -n "$sha" ] || [ ! -f "$S/published" ] || [ "${url##*/}" != "$(dirname "$(cat "$S/tag")")" ] || sha=$(cat "$S/base")
        [ -n "$sha" ] || not_found
        answer 200 "{\"name\": \"${url##*/}\", \"commit\": {\"sha\": \"$sha\"}}" ;;
    "POST $api/releases")
        printf '%s' "$data" >"$S/draft.json"
        # the signing key file must be gone before the draft
        kf=$(cut -f1 "$S/sign-keyfile" 2>/dev/null)
        [ -z "$kf" ] || [ ! -e "$kf" ] || echo "$kf" >"$S/key-at-draft"
        [ "$CURL_FAIL" = draftlost ] && exit 28; say '{"id": 7}' ;;
    # assets by name: the zip (id 9, $S/asset.zip) and its signature (id 10, $S/asset.sig)
    "POST $api/releases/7/assets?name="*.sig)
        cp "$upload" "$S/asset.sig" && say '{"id": 10}' ;;
    "POST $api/releases/7/assets?name="*)
        cp "$upload" "$S/asset.zip" && say '{"id": 9}' ;;
    "GET $api/releases/7/assets/9")
        say "{\"browser_download_url\": \"$web/releases/download/$(cat "$S/tag")\"}" ;;
    "GET $api/releases/7/assets/10")
        say "{\"browser_download_url\": \"$web/releases/download/$(cat "$S/tag").sig\"}" ;;
    "GET $web/releases/download/"*.sig)
        # "backsig": the download back before publish is corrupt, "anonsig": the
        # anonymous one after publish
        case "$CURL_FAIL:$([ -f "$S/published" ] && echo published)" in
            backsig: | anonsig:published) echo corrupt >"$out" ;;
            *) cp "$S/asset.sig" "$out" ;;
        esac ;;
    "GET $api/releases/7")
        if [ -f "$S/published" ]; then say '{"id": 7, "draft": false}'; else say '{"id": 7, "draft": true}'; fi ;;
    "PATCH $api/releases/7") touch "$S/published"; [ "$CURL_FAIL" = publishlost ] && exit 28; say '{}' ;;
    "DELETE $api/releases/7") touch "$S/deleted"; say '{}' ;;
    "GET $web/releases/download/"*)
        if [ "$CURL_FAIL" = back ]; then echo corrupt >"$out"; else cp "$S/asset.zip" "$out"; fi ;;
    "GET $web/raw/branch/main/"*)
        "$CURL_GIT" --git-dir="$SERVER_URL/$REPOSITORY.git" show "main:${url#"$web/raw/branch/main/"}" ;;
    *) echo "curl stub: unexpected $m $url" >&2; exit 22 ;;
esac
EOF
chmod 755 "$STUBS/curl"

# head stub: with PD_TEST_SLOW_HEAD set, "head -c N file" writes the file a line at a
# time with a pause, as a head that writes in several pieces can; a reader that has
# quit by then ends it (SIGPIPE, or status 141 when SIGPIPE is ignored). Else the real head.
REAL_HEAD=$(command -v head)
cat >"$STUBS/head" <<EOF
#!/usr/bin/env bash
if [ -n "\${PD_TEST_SLOW_HEAD:-}" ] && [ "\$1" = -c ]; then
    while IFS= read -r line; do printf '%s\\n' "\$line" || exit 141; sleep 0.3; done <"\$3"
    exit 0
fi
exec "$REAL_HEAD" "\$@"
EOF
chmod 755 "$STUBS/head"

# git wrapper: records argv and whether the token came in through
# GIT_CONFIG_* (never through argv), then runs the real git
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
    # push-lost: the first push lands on the forge but reports a failure (its reply was lost)
    if [ "\${1:-}" = push ] && [ -e "\$CURL_STATE/push-lost" ]; then
        rm -f "\$CURL_STATE/push-lost"
        "$REAL_GIT" "\$@"
        exit 1
    fi
    # push-refused: every push is refused and nothing lands
    [ "\${1:-}" != push ] || [ ! -e "\$CURL_STATE/push-refused" ] || exit 1
fi
exec "$REAL_GIT" "\$@"
EOF
chmod 755 "$STUBS/git"

# release_case <name> <built version> [side|back|publishlost|draftlost|listfail]: a forge repo
# with a fork-owned module.prop (SYNC_ROOT_PROP), a built zip with that version (versionCode 5,
# offset 0), one release run. With "side" the dispatched commit is on a branch other than
# main; with "back" the asset downloaded back is corrupt (fails after the draft);
# with "publishlost" or "draftlost" the publish or draft request gets no reply; with
# "listfail" the release list cannot be read. SEED_FEED: an update.json committed on main
# after the dispatched commit; RELEASES: the forge's release list (JSON). HISTORY: a function that
# makes earlier commits, releases and tags on the forge and sets BASE, the dispatched commit.
release_case() {
    local built=$2 d="$W/$1"
    rm -rf "$d"
    mkdir -p "$d/forge/owner" "$d/seed/.forgejo" "$d/state" "$d/run" "$d/src/.ci-out"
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
            PATH="$STUBS:$PATH" CURL_STATE="$d/state" CURL_GIT=$REAL_GIT CURL_SECRET=$TOKEN CURL_FAIL=${3:-} PD_TEST_SLOW_HEAD=${SLOW_HEAD:-} \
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
reads_retried() {
    awk -F'\t' -v api="$1/forge/api/v1/repos/$REPOSITORY" '$1 == "GET" && index($2, api) == 1 && $3 != "-" && $5 != "-" { r = 1 }
        END { exit !r }' "$1/state/calls.tsv"
}
check "release: every curl call has connect and total time limits" all_calls_time_limited "$W/token"
check "release: no retry on POST, PATCH or DELETE" no_retry_on_changes "$W/token"
check "failed release: no retry on the draft DELETE" no_retry_on_changes "$W/tokenfail"
check "failed release: every curl call has time limits" all_calls_time_limited "$W/tokenfail"
check "release: API reads are still retried" reads_retried "$W/token"
# git has no time limit of its own: every git call gets a stall limit
# (GIT_HTTP_LOW_SPEED_*) from the environment
git_stall_limited() {
    awk -F'\t' '{ n++; if ($3 !~ /^[0-9]+\/[0-9]+$/) bad++ } END { exit !(n > 0 && bad == 0) }' "$1/state/git-env.tsv"
}
check "release: every git call has a stall limit" git_stall_limited "$W/token"
check "failed release: every git call has a stall limit" git_stall_limited "$W/tokenfail"

# Build step, offline. setpriv and chown are stubs: the build runs as the
# tester (no uid change), and the stub records "kill -9 -1" and never runs it. build() in
# module-ci.conf plays the untrusted build: it leaves files in $OUT the way
# build code could. After the build root must follow no link in $OUT.
# Build mode runs only inside a container and only when asked for
# (PD_TEST_BUILD_MODE=1): with the real setpriv on PATH it would kill every
# process of the build uid, which on a workstation is the tester.
cat >"$STUBS/setpriv" <<'EOF2'
#!/bin/sh
# setpriv stub: drops the options and runs the command as is, except kill
case " $* " in *" kill "*) echo "kill-requested $*" >>"$SETPRIV_LOG"; exit 0 ;; esac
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
# "secret"; NAME=value are extra variables in the environment of the build step
build_case() {
    local d="$W/b-$1" body=$2
    shift 2
    rm -rf "$d"
    mkdir -p "$d/work/.forgejo" "$d/v"
    cp "$ROOT/.forgejo/module-ci.sh" "$d/work/.forgejo/module-ci.sh"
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
    check "build: the build user's processes are killed after the build" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -1' "$D/setpriv.log"
    # a failed build: whatever the build user started is killed before the script stops
    build_case failed 'echo "example build failure" >&2; return 1'
    check "build failed: exit non-zero with the build's error" \
        sh -c '[ "$1" != 0 ] && grep -q "example build failure" "$2" && ! grep -q "unbound variable" "$2"' sh "$RC" "$D/log"
    check "build failed: the build user's processes are killed too" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -1' "$D/setpriv.log"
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
