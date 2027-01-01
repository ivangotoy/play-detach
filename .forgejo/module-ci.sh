#!/usr/bin/env bash
# KernelSU module release pipeline (this repo's own copy; module repos are not kept in sync).
#
#   module-ci.sh build <workdir>    no forge token: check that upstream is merged, build the zip
#                                   (the build runs as an unprivileged user)
#   module-ci.sh release <workdir>  forge token: version + updateJson into the zip,
#                                   draft -> upload -> download back and verify ->
#                                   publish -> commit update.json
#                                   With RELEASE_SIGN_KEY (base64 of an Ed25519 private key PEM) set
#                                   and not empty, the zip is signed (<zip>.sig, raw 64-byte Ed25519)
#                                   and the signature must verify against .forgejo/release-signing.pub
#                                   of the dispatched commit before the draft. Without it, a commit
#                                   that has .forgejo/release-signing.pub is refused before the draft
#                                   (a missing secret never ships an unsigned zip); a commit without
#                                   that file is released unsigned.
# The release step runs this script and the config as fetched from the dispatched
# commit, never the copies in the build workspace. A failure before publish
# deletes the draft once the forge confirms it is still one (a lost reply to the
# draft request is logged instead). The release builds the dispatched commit as it is: upstream
# commits that are not in it stop the build (merge and review them in main first), so no
# upstream code reaches a release unreviewed.
#
# Per-repo settings: .forgejo/module-ci.conf (sourced shell)
#   UPSTREAM_URL, UPSTREAM_BRANCH   upstream that must be merged into main before a release ("" = none)
#   ZIP_PREFIX                      release zip name prefix
#   VERSION_CODE_FLOOR              lowest versionCode allowed to release
#   VERSION_CODE_OFFSET             added to the built versionCode (default 0); the release is then
#                                   raised to one above the update.json at main's tip and every
#                                   published release (their body line "versionCode N") when not above them
#   UPDATE_JSON_PATH                update.json path in main (default .forgejo/update.json)
#   SYNC_ROOT_PROP                  fork-owned module.prop in main kept at the released version
#   CHANGELOG_PATH                  changelog file in the tree ("" = none); its section headed
#                                   "... after <last released version>" goes into the release body
#   build()                         runs in the tree, leaves the module zip at "$OUT/module.zip"
#   prebuilt()                      instead of the upstream check + build: puts an upstream release zip at
#                                   "$OUT/module.zip" and a one-line source note in "$OUT/upstream-desc"
#   release_files()                 optional, release step: writes extra fork-only files for the
#                                   update.json commit (in-app update feeds) and lists them in
#                                   RELEASE_FILES; sees VERSION VC TAG ZIP_NAME ZIP_URL ZIP_SHA ZIP_SIZE
#                                   BUILT_VERSION SRC_SHA BODY CHANGELOG_URL UPDATE_URL
set -euo pipefail

# bash hands environment entries whose names are no shell identifier (X-TOKEN=...) to every child
# and cannot unset them: release mode starts once more with those entries removed (names only, never
# values, in argv); MCI_ENV_CLEAN stops a second round
if [ "${1:-}" = release ] && [ -z "${MCI_ENV_CLEAN:-}" ]; then
    MCI_UNSET=()
    while IFS= read -r -d '' e; do
        [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || MCI_UNSET+=("--unset=${e%%=*}")
    done < "/proc/$$/environ"
    [ "${#MCI_UNSET[@]}" -eq 0 ] || exec env "${MCI_UNSET[@]}" MCI_ENV_CLEAN=1 "$BASH" "$0" "$@"
fi
MODE="${1:?mode}"; WORK="$(cd "${2:?workdir}" && pwd)"
: "${SERVER_URL:?}" "${REPOSITORY:?}" "${BASE_SHA:?}"
BUILD_UID=1000
OUT="$WORK/.ci-out"
export GIT_AUTHOR_NAME="Ivan Angelov" GIT_AUTHOR_EMAIL="ivangotoy@gmail.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# first value of a key; the reader takes all its input (head -n1 would leave sed to die of SIGPIPE
# under pipefail on a key with many lines: status 141, no error line)
prop_get() { sed -n "s/^$1=//p" "$2" | sed -n 1p | tr -d '\r'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
sedq() { printf '%s' "$1" | sed 's/[\\|&]/\\&/g'; }  # text for the replacement of a s|...|...| command
jget() { python3 -I -c 'import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }
# versionCode of an update.json on stdin: an integer, else an error
feed_vc() { python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except ValueError: sys.exit("update.json is not JSON")
v=d.get("versionCode") if isinstance(d,dict) else None
if type(v) is not int or v<0: sys.exit("update.json versionCode is not an integer")
print(v)'; }
# highest versionCode of the published releases in a forge release list on stdin (JSON): from
# the body line "versionCode N" (drafts and bodies without it are not counted, 0 when none
# has one); after it the commit of the highest one that is no pre-release, from its body line
# "Built by module-release #N from <commit>" (empty when none has one); not a list: an error
release_vc() { python3 -I -c 'import json,re,sys
try: d=json.load(sys.stdin)
except ValueError: sys.exit("release list is not JSON")
if not isinstance(d,list): sys.exit("release list is not a list")
best=top=0; src=""
for r in d:
    if not isinstance(r,dict) or r.get("draft") is not False: continue
    head=re.split(r"\r?\n[ \t]*\r?\n", str(r.get("body") or ""), maxsplit=1)[0]
    m=re.search(r"^versionCode ([0-9]+)\r?$", head, re.M)
    if not m: continue
    vc=int(m.group(1)); best=max(best,vc)
    b=re.search(r"^Built by module-release #[0-9]+ from ([0-9a-f]+) ", head, re.M)
    if b and vc>top and not r.get("prerelease"): top,src=vc,b.group(1)
print(best,src)'; }
pack_paths() { (cd "$WORK" && zip -qr9 -X "$OUT/module.zip" "$@" -x '*/.gitkeep'); }
load_conf() {
    UPSTREAM_URL="" UPSTREAM_BRANCH="" ZIP_PREFIX="${REPOSITORY#*/}" VERSION_CODE_FLOOR=0 VERSION_CODE_OFFSET=0
    UPDATE_JSON_PATH=".forgejo/update.json" SYNC_ROOT_PROP="" CHANGELOG_PATH=""
    . "$1"
}

if [ "$MODE" = build-user ]; then
    # unprivileged part of the build step
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    if declare -F prebuilt >/dev/null; then prebuilt; else build; fi
    exit 0
fi

# git has no time limit of its own: a transfer that stalls (under 1 byte/s for 2 minutes) fails
# instead of waiting for the job timeout. Set after the build-user part, so the build does not get them.
export GIT_HTTP_LOW_SPEED_LIMIT=1 GIT_HTTP_LOW_SPEED_TIME=120

if [ "$MODE" = build ]; then
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    rm -rf "$OUT"; mkdir -p "$OUT"
    git checkout -q -B main "$BASE_SHA"
    printf '.ci-out/\n.ci-home/\n' >> .git/info/exclude
    DESC=""
    if ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ]; then
        # nothing is merged here: upstream code is released only after it was merged (and
        # reviewed) in main
        log "checking $UPSTREAM_URL $UPSTREAM_BRANCH"
        git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
        UP_SHA="$(git rev-parse FETCH_HEAD)"
        git merge-base --is-ancestor "$UP_SHA" HEAD \
            || die "upstream $UPSTREAM_BRANCH ${UP_SHA:0:12} has new commits: merge and review them in main first"
        UP_NAME="${UPSTREAM_URL#https://github.com/}"; UP_NAME="${UP_NAME%.git}"
        DESC="$UP_NAME@$UPSTREAM_BRANCH ${UP_SHA:0:12}"
    fi
    # The runner's file-command files of this step (FORGEJO_/GITHUB_ ENV, PATH, OUTPUT, STATE,
    # STEP_SUMMARY) are created mode 0666, and what they hold after the step becomes environment and
    # PATH of the next steps: the Release step would get what the build user writes there (BASH_ENV,
    # a PATH entry). They lose write for group and other before the build and must be unchanged after
    # it; a step without a named ENV and PATH file is not a runner step this script knows: refused.
    fc_files=() fc_marks=() fc_env="" fc_path=""
    for fc_k in ENV PATH OUTPUT STATE STEP_SUMMARY; do
        for fc_p in FORGEJO GITHUB; do
            fc_n="${fc_p}_$fc_k"; fc_f="${!fc_n:-}"
            [ -n "$fc_f" ] || continue
            [ -f "$fc_f" ] && [ ! -L "$fc_f" ] || die "$fc_n names no regular file: $fc_f"
            case "$fc_k" in ENV) fc_env=1 ;; PATH) fc_path=1 ;; esac
            fc_seen=""
            for fc_x in ${fc_files[@]+"${fc_files[@]}"}; do [ "$fc_x" != "$fc_f" ] || fc_seen=1; done
            [ -z "$fc_seen" ] || continue
            chmod go-w "$fc_f" || die "cannot take write access to $fc_f from the build user"
            fc_files+=("$fc_f"); fc_marks+=("$(stat -c '%d:%i:%u:%a' "$fc_f") $(sha "$fc_f")")
        done
    done
    [ -n "$fc_env" ] && [ -n "$fc_path" ] || die "FORGEJO_ENV/GITHUB_ENV or FORGEJO_PATH/GITHUB_PATH is not set: not a runner step"
    mkdir -p "$WORK/.ci-home"
    chown -R "$BUILD_UID:$BUILD_UID" "$WORK" "$OUT"
    log "building $BASE_SHA as uid $BUILD_UID"
    # The build user gets exactly the variables below. The signing secrets go by environment only,
    # never as argv (an `env -i NAME=value` argv is readable in /proc by other local users): unset
    # every other exported variable, export these with the builtin, and let env(1) drop by name
    # whatever bash cannot unset (readonly variables, names that are not identifiers, exported functions).
    build_rc=0  # set here: an exported build_rc must not fail a good build
    (   # the helper names below must not be exported variables (they would be unset by the loop)
        unset keep drop v e
        keep=" PATH JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_STORE_PASSWORD SIGN_KEY_PASSWORD SERVER_URL REPOSITORY BASE_SHA "
        drop=()
        for v in $(compgen -e); do
            case "$keep" in *" $v "*) ;; *) unset "$v" 2>/dev/null || drop+=(-u "$v") ;; esac
        done
        while IFS= read -r -d '' e; do
            [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || drop+=(-u "${e%%=*}")
        done < "/proc/$BASHPID/environ"
        export PATH HOME="$WORK/.ci-home" LANG=C.UTF-8 \
            JAVA_HOME="${JAVA_HOME:-}" JAVA_HOME_21="${JAVA_HOME_21:-}" JAVA_HOME_26="${JAVA_HOME_26:-}" \
            ANDROID_HOME=/opt/android-sdk ANDROID_SDK_ROOT=/opt/android-sdk \
            SIGN_KEYSTORE_B64="${SIGN_KEYSTORE_B64:-}" SIGN_KEY_ALIAS="${SIGN_KEY_ALIAS:-}" \
            SIGN_STORE_PASSWORD="${SIGN_STORE_PASSWORD:-}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD:-}" \
            SERVER_URL="$SERVER_URL" REPOSITORY="$REPOSITORY" BASE_SHA="$BASE_SHA" OUT="$OUT"
        exec env ${drop[@]+"${drop[@]}"} setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups \
            bash "$WORK/.forgejo/module-ci.sh" build-user "$WORK"
    ) || build_rc=$?
    # nothing the build user started outlives the build, whether it failed or not. With the "--":
    # the kill of procps-ng 4.0.4 (Ubuntu) refuses "-9 -1". A failure stops the step below, after
    # the file-command files are checked
    kill_rc=0
    setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || kill_rc=$?
    # a changed file-command file fails the step (the Release step then does not run); each changed
    # one is emptied
    fc_bad=""
    for fc_i in "${!fc_files[@]}"; do
        fc_f="${fc_files[$fc_i]}"
        if [ ! -f "$fc_f" ] || [ -L "$fc_f" ] || [ "$(stat -c '%d:%i:%u:%a' "$fc_f") $(sha "$fc_f")" != "${fc_marks[$fc_i]}" ]; then
            [ ! -f "$fc_f" ] || [ -L "$fc_f" ] || : > "$fc_f"
            fc_bad="$fc_bad $fc_f"
        fi
    done
    [ -z "$fc_bad" ] || die "the build changed the runner file(s)$fc_bad (the next steps would get what they hold)"
    [ "${build_rc:-0}" = 0 ] || die "build failed"
    [ "$kill_rc" = 0 ] || die "cannot end the processes of the build user (exit $kill_rc): the next step would run beside them"
    # $OUT belongs to the build user: root follows no link in it (a planted link would make
    # root read or overwrite any file) and reads only a file with a single name
    [ -d "$OUT" ] && [ ! -L "$OUT" ] || die "$OUT is not a directory"
    [ -f "$OUT/module.zip" ] || die "build left no $OUT/module.zip"
    if [ -e "$OUT/upstream-desc" ] || [ -L "$OUT/upstream-desc" ]; then
        [ -f "$OUT/upstream-desc" ] && [ ! -L "$OUT/upstream-desc" ] && [ "$(stat -c %h "$OUT/upstream-desc")" = 1 ] \
            || die "$OUT/upstream-desc is not a regular file"
        DESC="$(head -n1 "$OUT/upstream-desc")"
    fi
    rm -f "$OUT/desc"
    printf '%s\n' "$DESC" > "$OUT/desc"
    log "build done"
    exit 0
fi

[ "$MODE" = release ] || die "unknown mode $MODE"
: "${RELEASE_TOKEN:?}" "${RUN_NUMBER:?}"
# the token stays a shell variable: no child process (python3, unzip, curl, git) gets it in its
# environment
# nor does the forge's automatic token (FORGEJO_TOKEN, GITHUB_TOKEN, in every step's environment),
# which is not used here at all: every *TOKEN* variable loses its export, and so does the signing key
for v in $(compgen -e); do case "$v" in *TOKEN*|RELEASE_SIGN_KEY) export -n "$v" ;; esac; done
API="$SERVER_URL/api/v1/repos/$REPOSITORY"
# The token never goes into argv: curl reads the header from a 0600 file that is removed
# on exit, git gets it through GIT_CONFIG_* environment variables
AUTH_DIR="$(mktemp -d)"
trap 'rm -rf "$AUTH_DIR"' EXIT
AUTH_H="$AUTH_DIR/header"
(umask 077; printf 'Authorization: token %s\n' "$RELEASE_TOKEN" > "$AUTH_H")
auth() { printf 'Authorization: token %s' "$RELEASE_TOKEN"; }
# ask <file> <curl arguments>: a read, its answer in <file>, its HTTP status on stdout. No answer, a
# broken one or a 5xx (the forge restarts) is asked again with growing pauses, no more once two
# minutes have passed (four tries at a host that is down). Not curl's --retry: it leaves the bad
# answer on stdout in front of the good one, does not repeat a reset connection or every 5xx, and
# repeats 408 and 429
ask() {
    local f="$1" code rc pause=1 end=$((SECONDS + 120)); shift
    while :; do
        rc=0
        : > "$f" || return
        code="$(curl -sS --connect-timeout 30 --max-time 600 -o "$f" -w '%{http_code}' -H "@$AUTH_H" "$@")" || rc=$?
        case "$rc:$code" in 0:5*) ;; 0:*) break ;; esac
        [ "$SECONDS" -lt "$end" ] || break
        log "no good answer (HTTP $code, curl exit $rc): asking again in $pause s"
        sleep "$pause"; pause=$((pause * 2))
    done
    printf '%s' "$code"
    return "$rc"
}
# get <file> <curl arguments>: ask, with a 4xx or 5xx as an error and its text in the log
get() {
    local code
    code="$(ask "$@")" || return
    [ "$code" -lt 400 ] || { log "HTTP $code: $(cat "$1")"; return 22; }
}
# Only reads are retried: a retried POST/PATCH/DELETE can repeat a change the forge made
api() {
    local m="$1" p="$2" f; shift 2
    case "$m" in
        GET|HEAD) f="$(mktemp -p "$AUTH_DIR")" && get "$f" -X "$m" "$@" "$API$p" && cat "$f" ;;
        *) curl -sS --connect-timeout 30 --max-time 600 --fail-with-body -X "$m" -H "@$AUTH_H" "$@" "$API$p" ;;
    esac
}
http_code() { ask /dev/null "$API$1"; }
git_auth() {
    (n="${GIT_CONFIG_COUNT:-0}"
     export GIT_CONFIG_COUNT=$((n + 1)) "GIT_CONFIG_KEY_$n=http.extraHeader" "GIT_CONFIG_VALUE_$n=$(auth)"
     git "$@")
}

REL="$(pwd)/rel"
rm -rf "$REL"; mkdir -p "$REL"
git_auth clone -q --branch main "$SERVER_URL/$REPOSITORY.git" "$REL/repo"
cd "$REL/repo"
git cat-file -e "$BASE_SHA^{commit}" && git merge-base --is-ancestor "$BASE_SHA" HEAD || die "base $BASE_SHA not in main"
git show "$BASE_SHA:.forgejo/module-ci.conf" > "$REL/module-ci.conf"
load_conf "$REL/module-ci.conf"

# build results are data owned by the build user: regular files only, checked before use.
# The release is of the dispatched commit itself (the build merges nothing): no sha is read
# from the build
regular() { [ -f "$1" ] && [ ! -L "$1" ] || die "$1 is not a regular file"; }
regular "$OUT/desc"; regular "$OUT/module.zip"
SRC_SHA="$BASE_SHA"
# sed reads to the end: a reader that quits after one line can end the writer with SIGPIPE,
# which pipefail turns into a silent exit
DESC="$(head -c 200 "$OUT/desc" | sed -n 1p | tr -cd '[:print:]')"
cp "$OUT/module.zip" "$REL/module.zip"

# version and updateJson inside the zip
unzip -p "$REL/module.zip" module.prop > "$REL/built.prop" || die "zip has no module.prop at its root"
BUILT_VERSION="$(prop_get version "$REL/built.prop")"
BUILT_VC="$(prop_get versionCode "$REL/built.prop")"
case "$BUILT_VC" in ''|*[!0-9]*) die "built versionCode '$BUILT_VC' is not a number" ;; esac
VERSION="$(printf '%s' "$BUILT_VERSION" | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
VC=$((BUILT_VC + VERSION_CODE_OFFSET))
# Never at or below what is already offered: the update.json at main's tip (this clone) and the
# published releases. Read before anything is published; one that cannot be read stops here.
LAST_VC=0 FEED_TAG=""
if git cat-file -e "HEAD:$UPDATE_JSON_PATH" 2>/dev/null; then
    LAST_VC="$(git show "HEAD:$UPDATE_JSON_PATH" | feed_vc)" || die "$UPDATE_JSON_PATH on main has no integer versionCode"
    FEED_TAG="$(git show "HEAD:$UPDATE_JSON_PATH" | sed -n 's|.*/releases/download/\([^/"]*\)/.*|\1|p')"
fi
REL_VC="$(api GET "/releases?limit=50" | release_vc)" || die "cannot read the release list"
REL_SRC="${REL_VC#* }" REL_VC="${REL_VC%% *}"
case "$LAST_VC" in ''|*[!0-9]*) die "versionCode '$LAST_VC' of $UPDATE_JSON_PATH is not a number" ;; esac
case "$REL_VC" in ''|*[!0-9]*) die "versionCode '$REL_VC' of the release list is not a number" ;; esac
[ "$REL_VC" -le "$LAST_VC" ] || LAST_VC=$REL_VC
# An old run started again after a newer release would offer older code as an update: the commit must
# contain that of the newest release and of the one update.json names. One that is unknown here or not
# in main stops nothing: no later commit could ever contain it.
for c in "$REL_SRC" "refs/tags/$FEED_TAG"; do
    if git merge-base --is-ancestor "$c" HEAD 2>/dev/null && ! git merge-base --is-ancestor "$c" "$BASE_SHA"; then
        die "$BASE_SHA does not contain the newest published release (${c#refs/tags/}): older code would be offered as an update, start a new run on main instead"
    fi
done
if [ "$VC" -le "$LAST_VC" ]; then
    log "versionCode $VC is not above $LAST_VC (update.json on main or a published release): using $((LAST_VC + 1))"
    VC=$((LAST_VC + 1))
fi
[ "$VC" -ge "$VERSION_CODE_FLOOR" ] || die "versionCode $VC is below the floor $VERSION_CODE_FLOOR"
TAG="$(printf '%s' "$VERSION" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME="$ZIP_PREFIX-$TAG.zip"
UPDATE_URL="$SERVER_URL/$REPOSITORY/raw/branch/main/$UPDATE_JSON_PATH"
ZIP_URL="$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME"
CHANGELOG_URL=""
if [ -n "$CHANGELOG_PATH" ] && git cat-file -e "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null; then
    CHANGELOG_URL="$SERVER_URL/$REPOSITORY/raw/commit/$SRC_SHA/$CHANGELOG_PATH"
fi
log "version $VERSION versionCode $VC tag $TAG"

python3 -I - "$REL/module.zip" "$REL/$ZIP_NAME" "$VERSION" "$VC" "$UPDATE_URL" <<'PY'
import hashlib, sys, zipfile
src, dst, version, vc, url = sys.argv[1:]
zin = zipfile.ZipFile(src)
lines, seen = [], set()
for line in zin.read("module.prop").decode().splitlines():
    k = line.split("=", 1)[0]
    if k in ("version", "versionCode", "updateJson"):
        if k in seen:
            continue
        seen.add(k)
        line = f"{k}=" + {"version": version, "versionCode": vc, "updateJson": url}[k]
    lines.append(line)
for k, v in (("version", version), ("versionCode", vc), ("updateJson", url)):
    if k not in seen:
        lines.append(f"{k}={v}")
prop = ("\n".join(lines) + "\n").encode()
# install-time checks that pin module.prop (module.prop.sha256, verify scripts listing
# its sha256) are updated by replacing the old hash wherever an entry holds it
old_h = hashlib.sha256(zin.read("module.prop")).hexdigest().encode()
new_h = hashlib.sha256(prop).hexdigest().encode()
with zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        data = zin.read(info)
        if info.filename == "module.prop":
            data = prop
        elif old_h in data:
            data = data.replace(old_h, new_h)
            print(f"==> module.prop hash updated in {info.filename}", file=sys.stderr)
        zi = zipfile.ZipInfo(info.filename, info.date_time)
        zi.compress_type, zi.external_attr, zi.create_system = info.compress_type, info.external_attr, info.create_system
        zout.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
# every <file>.sha256 entry must hold the hash of <file>
z = zipfile.ZipFile(dst)
names = set(z.namelist())
for n in names:
    if n != "module.prop" and old_h != new_h and old_h in z.read(n):
        sys.exit(f"{n} still holds the old module.prop hash")
for n in names:
    if n.endswith(".sha256") and n[:-7] in names:
        want = z.read(n).decode().split()[0].strip()
        got = hashlib.sha256(z.read(n[:-7])).hexdigest()
        if want != got:
            sys.exit(f"sidecar {n} does not match {n[:-7]}")
PY
ZIP="$REL/$ZIP_NAME"
unzip -tq "$ZIP" >/dev/null || die "zip test failed"
[ "$(unzip -p "$ZIP" module.prop | prop_get updateJson /dev/stdin)" = "$UPDATE_URL" ] || die "updateJson not set"
ZIP_SHA="$(sha "$ZIP")"
log "zip $ZIP_NAME sha256 $ZIP_SHA"

# signature, before the draft: a key that does not match the committed public key stops here.
# The key reaches openssl only as a 0600 file in AUTH_DIR (removed on exit), never in argv or
# a child's environment
SIG=""
if [ -z "${RELEASE_SIGN_KEY:-}" ] && git cat-file -e "$BASE_SHA:.forgejo/release-signing.pub" 2>/dev/null; then
    die "release-signing.pub is committed but RELEASE_SIGN_KEY is empty: set the MODULE_SIGNING_KEY secret"
fi
if [ -n "${RELEASE_SIGN_KEY:-}" ]; then
    SIG="$REL/$ZIP_NAME.sig"
    (umask 077; printf '%s' "$RELEASE_SIGN_KEY" | base64 -d > "$AUTH_DIR/sign.pem") 2>/dev/null \
        || die "RELEASE_SIGN_KEY is not base64"
    openssl pkeyutl -sign -rawin -inkey "$AUTH_DIR/sign.pem" -in "$ZIP" -out "$SIG" 2>/dev/null \
        || die "signing failed: RELEASE_SIGN_KEY is not an Ed25519 private key PEM"
    rm -f "$AUTH_DIR/sign.pem"
    git show "$BASE_SHA:.forgejo/release-signing.pub" > "$REL/release-signing.pub" \
        || die ".forgejo/release-signing.pub is not in $BASE_SHA"
    openssl pkeyutl -verify -pubin -inkey "$REL/release-signing.pub" -rawin -in "$ZIP" -sigfile "$SIG" >/dev/null 2>&1 \
        || die "the signature does not verify against .forgejo/release-signing.pub: RELEASE_SIGN_KEY is another key"
    log "signed $ZIP_NAME.sig"
fi

RELEASE_ID="" PUBLISHED=0 DRAFT_REQUESTED=0
cleanup() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$RELEASE_ID" ] && [ "$DRAFT_REQUESTED" = 1 ]; then
        # a rejected request, or one the forge applied with its reply lost: no id to delete by
        log "failure: the draft request for $TAG failed or its reply was lost; the forge may hold that draft: check it by hand"
    fi
    if [ "$rc" -ne 0 ] && [ -n "$RELEASE_ID" ] && [ "$PUBLISHED" != 1 ]; then
        # a publish PATCH whose reply was lost may still have been applied: delete only a confirmed draft
        draft="$(api GET "/releases/$RELEASE_ID" | jget draft || true)"
        if [ "$draft" = True ]; then
            log "failure before publish: deleting draft release $RELEASE_ID"
            api DELETE "/releases/$RELEASE_ID" >/dev/null || true
        else
            log "failure: release $RELEASE_ID not deleted (draft state '${draft:-unreadable}'): check it by hand"
        fi
    fi
    rm -rf "$AUTH_DIR"
    exit "$rc"
}
trap cleanup EXIT

# draft release, upload, download back, verify
[ "$(http_code "/releases/tags/$TAG")" = 404 ] || die "release $TAG exists (or the check failed)"
[ "$(http_code "/tags/$TAG")" = 404 ] || die "tag $TAG exists (or the check failed)"
BODY="$(printf 'Built by module-release #%s from %s (%s).\nversionCode %s\nsha256 %s  %s\nupdateJson %s' \
    "$RUN_NUMBER" "${SRC_SHA:0:12}" "${DESC:-fork main}" "$VC" "$ZIP_SHA" "$ZIP_NAME" "$UPDATE_URL")"
[ -z "$SIG" ] || BODY="$(printf '%s\nsignature %s.sig  ed25519, public key .forgejo/release-signing.pub' "$BODY" "$ZIP_NAME")"
# notes - the section of CHANGELOG_PATH at SRC_SHA headed "... after <V>", V the version
# main's UPDATE_JSON_PATH names (the last release), up to the next heading or "---", cut
# (at a whole character) where it would take more than 60000 characters JSON-escaped:
# the body goes to python3 and, escaped in the request, to curl as one argument each, and
# Linux refuses one over 128 KiB (a non-ASCII character is 6 escaped, 3 UTF-8 bytes);
# nothing when there is no such section or it cannot be read, and then a warning on stderr
# (the release log; the release still goes ahead, with no list of changes)
notes() {
    local prev
    [ -n "$CHANGELOG_PATH" ] || return 0
    prev="$(git show "HEAD:$UPDATE_JSON_PATH" 2>/dev/null | python3 -I -c 'import json,sys
d=json.load(sys.stdin); v=d.get("version") if isinstance(d,dict) else None
print(v if isinstance(v,str) else "")')" || return 0
    [ -n "$prev" ] || return 0
    git show "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null | python3 -I -c 'import json,re,sys
want=re.compile(r"#{2,6} .* after "+re.escape(sys.argv[1])+r"[ \t]*")
out=None
for line in sys.stdin.read().splitlines():
    if out is None:
        if want.fullmatch(line): out=[line]
    elif re.match(r"#{1,6} |---[ \t]*$", line): break
    else: out.append(line)
if out:
    s="\n".join(out).strip(); n=0
    for i,c in enumerate(s):
        n+=len(json.dumps(c))-2
        if n>60000: s=s[:i]; break
    print(s)
else:
    print("WARNING: %s has no section headed \"... after %s\": the release text has no list of changes" % (sys.argv[2], sys.argv[1]), file=sys.stderr)' "$prev" "$CHANGELOG_PATH"
}
# this release's changelog section after a blank line (the release list's versionCode lines are read
# only above it)
NOTES="$(notes)" || NOTES=""
[ -z "$NOTES" ] || BODY="$BODY"$'\n\n'"$NOTES"
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"target_commitish":"main","name":sys.argv[2],"body":sys.argv[3],"draft":True}))' "$TAG" "$ZIP_PREFIX $VERSION" "$BODY")"
DRAFT_REQUESTED=1
RELEASE_ID="$(api POST /releases -H 'Content-Type: application/json' -d "$REQ" | jget id)"
log "draft release $RELEASE_ID, uploading $ZIP_NAME"
ASSET_ID="$(api POST "/releases/$RELEASE_ID/assets?name=$ZIP_NAME" -F "attachment=@$ZIP" | jget id)"
ASSET_URL="$(api GET "/releases/$RELEASE_ID/assets/$ASSET_ID" | jget browser_download_url)"
log "downloading back $ASSET_URL"
get "$REL/back.zip" -L "$ASSET_URL"
[ "$(sha "$REL/back.zip")" = "$ZIP_SHA" ] || die "downloaded asset sha256 differs"
unzip -tq "$REL/back.zip" >/dev/null || die "downloaded asset fails zip test"
if [ -n "$SIG" ]; then
    SIG_ID="$(api POST "/releases/$RELEASE_ID/assets?name=$ZIP_NAME.sig" -F "attachment=@$SIG" | jget id)"
    SIG_URL="$(api GET "/releases/$RELEASE_ID/assets/$SIG_ID" | jget browser_download_url)"
    get "$REL/back.sig" -L "$SIG_URL"
    cmp -s "$REL/back.sig" "$SIG" || die "downloaded signature differs"
fi

# publish at the built commit
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"draft":False,"target_commitish":sys.argv[1]}))' "$SRC_SHA")"
api PATCH "/releases/$RELEASE_ID" -H 'Content-Type: application/json' -d "$REQ" >/dev/null
PUBLISHED=1
TAG_SHA="$(api GET "/tags/$TAG" | jget commit.sha)"
[ "$TAG_SHA" = "$SRC_SHA" ] || die "published tag $TAG points at $TAG_SHA, expected $SRC_SHA"
for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.zip" "$ZIP_URL" && break; sleep 5; done
[ "$(sha "$REL/anon.zip")" = "$ZIP_SHA" ] || die "anonymous download of $ZIP_URL differs"
if [ -n "$SIG" ]; then
    for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.sig" "$ZIP_URL.sig" && break; sleep 5; done
    cmp -s "$REL/anon.sig" "$SIG" || die "anonymous download of $ZIP_URL.sig differs"
fi
log "published $TAG"

# update.json (and the fork-owned module.prop) in main. A push to main while the release ran makes
# this push a non-fast-forward: fetch main again and redo the commit on its new tip, at most 5 times
# (a fetch that fails is a failed try too), with a pause between two tries for a forge that restarts.
# Main that already holds these files (a push whose reply was lost) ends the loop as pushed.
pushed=0
for attempt in 1 2 3 4 5; do
    [ "$attempt" = 1 ] || sleep 5
    git_auth fetch -q origin main || { log "fetch of main for update.json failed (attempt $attempt of 5)"; continue; }
    git checkout -q -B main FETCH_HEAD
    mkdir -p "$(dirname "$UPDATE_JSON_PATH")"
    python3 -I - "$UPDATE_JSON_PATH" "$VERSION" "$VC" "$ZIP_URL" "$CHANGELOG_URL" <<'PY'
import json, sys
path, version, vc, zip_url, changelog = sys.argv[1:]
with open(path, "w") as f:
    f.write(json.dumps({"version": version, "versionCode": int(vc), "zipUrl": zip_url, "changelog": changelog}, indent=2) + "\n")
PY
    git add -- "$UPDATE_JSON_PATH"
    if declare -F release_files >/dev/null; then
        RELEASE_FILES="" ZIP_SIZE="$(stat -c %s "$ZIP")"
        release_files
        for f in $RELEASE_FILES; do git add -- "$f"; done
    fi
    if [ -n "$SYNC_ROOT_PROP" ]; then
        sed -i -E "s|^version=.*|version=$(sedq "$VERSION")|; s|^versionCode=.*|versionCode=$VC|; s|^updateJson=.*|updateJson=$(sedq "$UPDATE_URL")|" "$SYNC_ROOT_PROP"
        git add -- "$SYNC_ROOT_PROP"
    fi
    if git diff --cached --quiet; then pushed=1; break; fi
    git commit -q -m "update.json: $VERSION (versionCode $VC)"
    if git_auth push -q origin HEAD:refs/heads/main; then pushed=1; break; fi
    log "push of update.json refused (attempt $attempt of 5): fetching main again"
done
[ "$pushed" = 1 ] || die "push of update.json failed"
got=""
for i in 1 2 3 4 5; do
    got="$(curl -fsS --connect-timeout 30 --max-time 600 "$UPDATE_URL" | jget versionCode || true)"
    [ "$got" = "$VC" ] && break; sleep 5
done
[ "$got" = "$VC" ] || die "$UPDATE_URL answers versionCode '$got', expected $VC"
log "done: $UPDATE_URL -> $TAG"
