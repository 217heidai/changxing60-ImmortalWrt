#!/bin/sh
# Fetch mu300-linux at the pinned revision (mu300-rev.txt) into mu300/.
# Idempotent: if mu300/ already exists at the pinned SHA, does nothing
# (overlay dirt from apply-overlay.sh is expected and left alone).
# If it exists at a different SHA, fetches and checks out the pinned
# SHA, refusing a dirty tree rather than carrying local edits across.
# Usage: run from the repository root: sh scripts/fetch-mu300.sh
set -eu
TOP=$(cd "$(dirname "$0")/.." && pwd)
REV=$(cat "$TOP/mu300-rev.txt")
case "$REV" in *[!0-9a-f]*|'')
    echo "bad mu300-rev.txt (want 40 lowercase hex): $REV" >&2; exit 1 ;;
esac
[ "${#REV}" -eq 40 ] || { echo "bad mu300-rev.txt (want 40 lowercase hex): $REV" >&2; exit 1; }
DEST=$TOP/mu300
ORIGIN=https://github.com/dikeckaan/mu300-linux.git

# .git may be a gitfile (linked worktree/submodule), not a directory:
# testing -d sent such a tree down the fresh-clone path, which then
# failed (or worse, cloned over it). A symlink DEST is refused: the
# fetch/checkout would operate on whatever it points at.
[ ! -L "$DEST" ] || { echo "mu300 is a symlink, refusing: $DEST" >&2; exit 1; }
if [ -e "$DEST/.git" ]; then
    # Origin must be mu300-linux: a checkout of some other repo at a
    # coincidentally matching SHA, or a repointed origin, would fetch
    # and stamp unpinned code as mu300. Normalise .git/trailing slash
    # and the ssh spelling of the same repo.
    origin=$(git -C "$DEST" remote get-url origin 2>/dev/null) || {
        echo "mu300 checkout has no origin remote: $DEST" >&2; exit 1; }
    case "$origin" in
        https://github.com/dikeckaan/mu300-linux|https://github.com/dikeckaan/mu300-linux.git|\
        https://github.com/dikeckaan/mu300-linux.git/|git@github.com:dikeckaan/mu300-linux|\
        git@github.com:dikeckaan/mu300-linux.git|ssh://git@github.com/dikeckaan/mu300-linux|\
        ssh://git@github.com/dikeckaan/mu300-linux.git) ;;
        *) echo "mu300 origin is not dikeckaan/mu300-linux: $origin" >&2; exit 1 ;;
    esac
    cur=$(git -C "$DEST" rev-parse HEAD 2>/dev/null) || cur=
    if [ "$cur" = "$REV" ]; then
        echo "mu300-linux already at $REV"
        exit 0
    fi
    # Moving revisions with local edits: checkout would either fail
    # midway or carry the edits onto the pinned tree, where they ship
    # as if they were overlay content. Refuse; overlay dirt is only
    # legitimate at the pinned SHA (handled above).
    dirty=$(git -C "$DEST" status --porcelain) || {
        echo "cannot read git status of $DEST" >&2; exit 1; }
    # An interrupted --no-checkout clone has an empty index and every
    # file showing as deleted; that is recovery, not local edits.
    if [ -n "$dirty" ] && [ -n "$(git -C "$DEST" ls-files)" ]; then
        echo "mu300 tree is dirty and not at the pinned $REV; refusing to move it:" >&2
        printf '%s\n' "$dirty" >&2
        exit 1
    fi
    echo "mu300-linux at ${cur:-unknown}, moving to $REV"
    git -C "$DEST" fetch --depth 1 origin "$REV" 2>/dev/null || git -C "$DEST" fetch origin "$REV"
    git -C "$DEST" checkout -q "$REV"
    [ "$(git -C "$DEST" rev-parse HEAD)" = "$REV" ] || {
        echo "mu300 checkout did not land on $REV" >&2; exit 1; }
    echo "mu300-linux now at $REV"
    exit 0
fi
if [ -e "$DEST" ] && [ -n "$(ls -A "$DEST" 2>/dev/null)" ]; then
    echo "mu300 exists but is not a git checkout: $DEST" >&2; exit 1
fi

# Fresh clone. A shallow fetch of the exact SHA keeps it small; fall back to a
# full clone if the server refuses a shallow fetch of that commit.
if git clone --depth 1 --no-checkout "$ORIGIN" "$DEST" 2>/dev/null; then
    git -C "$DEST" checkout -q "$REV" 2>/dev/null || {
        git -C "$DEST" fetch --depth 1 origin "$REV"
        git -C "$DEST" checkout -q "$REV"
    }
else
    git clone "$ORIGIN" "$DEST"
    git -C "$DEST" checkout -q "$REV"
fi
[ "$(git -C "$DEST" rev-parse HEAD)" = "$REV" ] || {
    echo "mu300 clone did not land on $REV" >&2; exit 1; }
echo "mu300-linux fetched at $REV"
