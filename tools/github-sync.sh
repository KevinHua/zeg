#!/bin/sh
# Mirror this repository (and its prebuilt-library submodule) to GitHub.
#
# The public repository must never receive the private history, so `public` is a
# snapshot branch with no shared commits: its root is the single `import: zeg
# source` commit, and every later run appends exactly one commit whose tree is
# `main`'s tree.
#
#   sh tools/github-sync.sh sync   # push lib + one snapshot commit (the pre-push hook runs this)
#   sh tools/github-sync.sh reset  # start over: one root commit, force-pushed (CONFIRM=1)
#   sh tools/github-sync.sh hook   # install/refresh .git/hooks/pre-push
#
# A fresh clone has no local `public` branch (it is never pushed to `origin`):
# `sync` adopts the snapshot GitHub already holds, and only `reset` starts a new
# history from scratch.
#
# `zeg-web-gateway-lib` is published with its full history, because the
# snapshot's gitlink names a concrete commit and a gitlink is only resolvable
# when that commit exists upstream. The snapshot's gitlink therefore always
# points at the lib commit that was just pushed.
#
# Everything is plumbing (`read-tree`, `write-tree`, `commit-tree`,
# `update-ref`) against a temporary index: the working tree, the current branch
# and any uncommitted work are never touched.
#
#   DRY_RUN=1 ...   print what would be published, change nothing
#   FORCE=1   ...   allow overwriting a GitHub branch that moved behind our back
#   CONFIRM=1 ...   required by `reset`, which throws away the published history
#
# See docs/github-publish.md in the superproject for the reasoning and the
# measurements behind this design.
set -eu

LIB_PATH=zeg-web-gateway-lib
SNAPSHOT_REF=refs/heads/public
REMOTE=${REMOTE:-github}
BRANCH=${BRANCH:-main}
ROOT_MESSAGE="import: zeg source"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '%s\n' "$*"; }
dry() { [ "${DRY_RUN:-0}" = 1 ]; }

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

# A pre-push hook exports GIT_DIR / GIT_WORK_TREE, which would make every
# `git -C zeg-web-gateway-lib …` below operate on *this* repository instead of
# the submodule (observed: the lib push ended up trying to push `main` to
# zeg.git and dying on a non-fast-forward). `--local-env-vars` lists exactly the
# variables git uses for repository discovery, so drop them all up front.
for v in $(git rev-parse --local-env-vars) GIT_INDEX_FILE; do
    unset "$v"
done

cd "$REPO_DIR"

MODE=${1:-sync}

git rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $REPO_DIR"

# ── preconditions ───────────────────────────────────────────────────────────

git rev-parse -q --verify "refs/heads/$BRANCH" >/dev/null \
    || die "no local branch '$BRANCH' to snapshot"

git config --get "remote.$REMOTE.url" >/dev/null 2>&1 \
    || die "no '$REMOTE' remote for this repository; add one:
      git remote add $REMOTE https://github.com/KevinHua/zeg.git
      git remote set-url --push $REMOTE git@github.com:KevinHua/zeg.git"

[ -e "$LIB_PATH/.git" ] \
    || die "$LIB_PATH is not initialised; run: git submodule update --init $LIB_PATH"

git -C "$LIB_PATH" config --get "remote.$REMOTE.url" >/dev/null 2>&1 \
    || die "no '$REMOTE' remote inside $LIB_PATH; add one there first"

# ── helpers ─────────────────────────────────────────────────────────────────

short() { git rev-parse --short "$1"; }
subject() { git log -1 --format=%s "$1"; }

# Publish the libraries. Their commits are the ones the snapshot's gitlink
# points at, so they have to be upstream first.
push_lib() {
    LIB_SHA=$(git -C "$LIB_PATH" rev-parse "$BRANCH")
    if dry; then
        log "[dry-run] would push $LIB_PATH $BRANCH ($(git -C "$LIB_PATH" rev-parse --short "$BRANCH")) to $REMOTE"
        return 0
    fi
    if ! git -C "$LIB_PATH" push --quiet "$REMOTE" "$BRANCH"; then
        [ "${FORCE:-0}" = 1 ] \
            || die "pushing $LIB_PATH to $REMOTE was rejected; re-run with FORCE=1 to force-with-lease"
        git -C "$LIB_PATH" push --quiet --force-with-lease "$REMOTE" "$BRANCH" \
            || die "force-pushing $LIB_PATH to $REMOTE failed"
    fi
    LIB_SHA=$(git -C "$LIB_PATH" rev-parse "$BRANCH")
    log "pushed $LIB_PATH $(git -C "$LIB_PATH" rev-parse --short "$LIB_SHA") -> $REMOTE/$BRANCH"
}

# A tree built from $BRANCH, with the lib gitlink pinned at $1. Computed in a
# throwaway index so the real index/worktree stay untouched.
snapshot_tree() {
    lib_sha=$1
    idx=$(mktemp "${TMPDIR:-/tmp}/zeg-snapshot-index.XXXXXX")
    rm -f "$idx"                       # git wants to create it itself
    GIT_INDEX_FILE=$idx git read-tree "refs/heads/$BRANCH" \
        || die "read-tree from refs/heads/$BRANCH failed"
    GIT_INDEX_FILE=$idx git update-index --add \
        --cacheinfo "160000,$lib_sha,$LIB_PATH" \
        || die "could not pin $LIB_PATH to $lib_sha"
    GIT_INDEX_FILE=$idx git write-tree || die "write-tree failed"
    rm -f "$idx"
}

push_snapshot() {
    if dry; then
        log "[dry-run] would push $SNAPSHOT_REF -> $REMOTE/$BRANCH (no history, one snapshot commit per run)"
        return 0
    fi
    if ! git push --quiet "$REMOTE" "$SNAPSHOT_REF:refs/heads/$BRANCH"; then
        [ "${FORCE:-0}" = 1 ] \
            || die "pushing $SNAPSHOT_REF to $REMOTE was rejected (did $REMOTE/$BRANCH move?); re-run with FORCE=1"
        git push --quiet --force-with-lease "$REMOTE" "$SNAPSHOT_REF:refs/heads/$BRANCH" \
            || die "force-pushing $SNAPSHOT_REF to $REMOTE failed"
    fi
    log "pushed $SNAPSHOT_REF $(short "$SNAPSHOT_REF") -> $REMOTE/$BRANCH"
}

# ── modes ───────────────────────────────────────────────────────────────────

# `public` never leaves this machine, so every fresh clone starts without it.
# Adopt the snapshot GitHub already holds instead of inventing a new root (that
# would force-push over the published history on every new clone).
ensure_snapshot_ref() {
    ADOPT_DRY=0
    git rev-parse -q --verify "$SNAPSHOT_REF" >/dev/null && return 0
    if dry; then
        log "[dry-run] would adopt $REMOTE/$BRANCH as $SNAPSHOT_REF"
        ADOPT_DRY=1
        return 0
    fi
    git fetch -q "$REMOTE" "+refs/heads/$BRANCH:refs/remotes/$REMOTE/$BRANCH" 2>/dev/null \
        || die "no local $SNAPSHOT_REF and $REMOTE/$BRANCH is unreachable; check the remote, or start over with CONFIRM=1 reset"
    remote_head=$(git rev-parse "refs/remotes/$REMOTE/$BRANCH")
    root=$(git rev-list --max-parents=0 "$remote_head" | head -n 1)
    [ "$(subject "$root")" = "$ROOT_MESSAGE" ] \
        || die "$REMOTE/$BRANCH is not a '$ROOT_MESSAGE' snapshot; start over with CONFIRM=1 reset"
    git update-ref "$SNAPSHOT_REF" "$remote_head"
    log "adopted $REMOTE/$BRANCH ($(short "$remote_head"), $(git rev-list --count "$remote_head") commits) as $SNAPSHOT_REF"
}

do_sync() {
    ensure_snapshot_ref
    push_lib
    tree=$(snapshot_tree "$LIB_SHA")
    if [ "$ADOPT_DRY" = 1 ]; then
        log "[dry-run] would then add one snapshot commit with the tree of refs/heads/$BRANCH"
        push_snapshot
        return 0
    fi
    parent=$(git rev-parse "$SNAPSHOT_REF")
    if [ "$(git rev-parse "$parent^{tree}")" = "$tree" ]; then
        log "no source change: $BRANCH $(short "refs/heads/$BRANCH") has the same tree as $SNAPSHOT_REF $(short "$parent")"
        push_snapshot
        return 0
    fi
    # `.gitmodules` marks the lib `ignore = all`, which also silences diffs of
    # its gitlink; force it back on so a lib bump is visible in the log.
    git diff --ignore-submodules=none --stat "$parent" "$tree" | sed 's/^/  /'
    if dry; then
        log "[dry-run] would commit the above as one snapshot commit on $SNAPSHOT_REF"
        push_snapshot
        return 0
    fi
    msg=$(printf 'sync: %s %s\n\nzeg-web-gateway-lib: %s %s\nzeg main: %s\n' \
        "$(short "refs/heads/$BRANCH")" "$(subject "refs/heads/$BRANCH")" \
        "$(git -C "$LIB_PATH" rev-parse --short "$LIB_SHA")" \
        "$(git -C "$LIB_PATH" log -1 --format=%s "$LIB_SHA")" \
        "$(git rev-parse "refs/heads/$BRANCH")")
    new=$(git commit-tree "$tree" -p "$parent" -m "$msg")
    git update-ref "$SNAPSHOT_REF" "$new" "$parent"
    log "committed $SNAPSHOT_REF $(short "$new") ($(git rev-list --count "$parent..$new") commit on top of $(short "$parent"))"
    push_snapshot
}

# Start the published history over: everything that was pushed before is
# replaced by a single parentless snapshot of today's `main`. Use this when the
# published commits carry something that must not stay in the history (a leaked
# template, a personal path, credentials), or simply to keep the mirror at one
# commit. The old commits become unreachable on the remote; GitHub still holds
# their objects until its own garbage collection.
do_reset() {
    [ "${CONFIRM:-0}" = 1 ] \
        || die "reset rewrites the published history; re-run with CONFIRM=1"
    if git rev-parse -q --verify "$SNAPSHOT_REF" >/dev/null; then
        old=$(git rev-parse "$SNAPSHOT_REF")
        log "dropping $(git rev-list --count "$old") published commit(s), root $(short "$(git rev-list --max-parents=0 "$old" | head -n 1)")"
    else
        old=
        log "no local $SNAPSHOT_REF; starting a new published history"
    fi
    push_lib
    tree=$(snapshot_tree "$LIB_SHA")
    if dry; then
        log "[dry-run] would replace $SNAPSHOT_REF with a new parentless '$ROOT_MESSAGE' and force-push"
        return 0
    fi
    new=$(git commit-tree "$tree" -m "$ROOT_MESSAGE")
    if [ -n "$old" ]; then
        git update-ref "$SNAPSHOT_REF" "$new" "$old"
    else
        git update-ref "$SNAPSHOT_REF" "$new"
    fi
    log "reset $SNAPSHOT_REF -> $(short "$new") (1 commit, $(git rev-list --objects "$new" | wc -l | tr -d ' ') objects)"
    # Refresh the lease first: the snapshot we are about to overwrite is whatever
    # the remote holds now, not what we last fetched.
    git fetch -q "$REMOTE" "+refs/heads/$BRANCH:refs/remotes/$REMOTE/$BRANCH" 2>/dev/null || true
    git push --quiet --force-with-lease "$REMOTE" "$SNAPSHOT_REF:refs/heads/$BRANCH" \
        || die "force-push to $REMOTE/$BRANCH failed; check the remote by hand"
    log "force-pushed $REMOTE/$BRANCH: the previous commits are no longer referenced there"
}

do_hook() {
    hook=$(git rev-parse --git-path hooks/pre-push)
    case $hook in
        /*) ;;
        *) hook="$REPO_DIR/$hook" ;;
    esac
    if dry; then
        log "[dry-run] would write $hook"
        return 0
    fi
    mkdir -p "$(dirname "$hook")"
    [ -f "$hook" ] && cp "$hook" "$hook.bak.$(date +%s)"
    cat >"$hook" <<'HOOK'
#!/bin/sh
# Installed by `make github-hook` (tools/github-sync.sh hook).
#
# Mirrors to GitHub after a push to the private origin. The mirror must never
# block a private push: a failed sync costs a warning, not a release. Note this
# runs before the private push lands, so GitHub can briefly run ahead of origin
# when that push is later rejected.
remote_url=${2:-}
# Mirror on every push that is not going to GitHub itself (this keeps the hook
# free of the private host's name, which must not be published).
case $remote_url in
    *github.com*) exit 0 ;;
    '') exit 0 ;;
esac
top=$(git rev-parse --show-toplevel) || exit 0
( cd "$top" && sh tools/github-sync.sh sync ) \
    || printf 'warning: GitHub mirror failed; run "make github-sync" to retry\n' >&2
exit 0
HOOK
    chmod +x "$hook"
    log "installed $hook"
}

case $MODE in
    sync) do_sync ;;
    reset) do_reset ;;
    hook) do_hook ;;
    *) die "unknown mode '$MODE'; use sync, reset or hook" ;;
esac
