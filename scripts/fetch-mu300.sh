#!/bin/sh
# Fetch mu300-linux at the pinned revision (mu300-rev.txt) into mu300/.
# Idempotent: if mu300/ already exists at the pinned SHA, does nothing.
# If it exists at a different SHA, fetches and checks out the pinned SHA.
# Usage: run from the repository root: sh scripts/fetch-mu300.sh
set -eu
TOP=$(cd "$(dirname "$0")/.." && pwd)
REV=$(cat "$TOP/mu300-rev.txt")
DEST=$TOP/mu300

if [ -d "$DEST/.git" ]; then
    cur=$(git -C "$DEST" rev-parse HEAD)
    if [ "$cur" = "$REV" ]; then
        echo "mu300-linux already at $REV"
        exit 0
    fi
    echo "mu300-linux at $cur, moving to $REV"
    git -C "$DEST" fetch --depth 1 origin "$REV" 2>/dev/null || git -C "$DEST" fetch origin "$REV"
    git -C "$DEST" checkout "$REV"
    echo "mu300-linux now at $REV"
    exit 0
fi

# Fresh clone. A shallow fetch of the exact SHA keeps it small; fall back to a
# full clone if the server refuses a shallow fetch of that commit.
if git clone --depth 1 --no-checkout https://github.com/dikeckaan/mu300-linux.git "$DEST" 2>/dev/null; then
    git -C "$DEST" checkout "$REV" 2>/dev/null || {
        git -C "$DEST" fetch --depth 1 origin "$REV"
        git -C "$DEST" checkout "$REV"
    }
else
    git clone https://github.com/dikeckaan/mu300-linux.git "$DEST"
    git -C "$DEST" checkout "$REV"
fi
echo "mu300-linux fetched at $REV"
