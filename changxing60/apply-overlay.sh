#!/bin/sh
# Apply the changxing60 overlay onto a mu300-linux work tree.
# Usage: run from the repository root: sh changxing60/apply-overlay.sh
# The mu300 tree must already exist (scripts/fetch-mu300.sh). The overlay is
# applied to mu300/, NOT to this repository: this repo stays overlay-only.
# Idempotent for the copy and delete steps. Patches are applied once; a second
# run detects they are already applied and skips them.
set -eu

TOP=$(cd "$(dirname "$0")/.." && pwd)
OVL=$TOP/changxing60
WORK=$TOP/mu300
[ -d "$WORK/.git" ] || { echo "mu300/ not found. Run sh scripts/fetch-mu300.sh first." >&2; exit 1; }

# 1. Copy overlay files into the mu300 tree (overwrites same-path files, adds new ones).
cp -a --no-preserve=ownership "$OVL/overlay/." "$WORK/"

# Overlay scripts edited through the GitHub API lose their executable bit
# (stored 100644), so the cp above can overwrite mu300's executable script
# with a non-executable one and direct invocation fails (run #19:
# openwrt/build-rootfs.sh Permission denied). Restore +x on all scripts.
find "$WORK" -name '*.sh' -exec chmod +x {} +

# 2. Apply unified-diff patches. A patch that does not apply cleanly stops the
# build: it means upstream changed the same lines, and the change needs review
# instead of silently shipping a stale file.
for p in "$OVL"/patches/*.patch; do
  [ -f "$p" ] || continue
  if git -C "$WORK" apply --unidiff-zero --check "$p" 2>/dev/null; then
    git -C "$WORK" apply --unidiff-zero "$p"
    echo "patched: $(basename "$p")"
  elif git -C "$WORK" apply --unidiff-zero --check --reverse "$p" 2>/dev/null; then
    echo "already applied, skipping: $(basename "$p")"
  else
    echo "PATCH FAILED: $p (upstream may have changed the same lines)" >&2
    exit 1
  fi
done

# 3. Delete mu300-only files the 7552N build does not use (see delete-list.txt).
# rm -rf handles both files and directories; missing entries are not an error.
while IFS= read -r f; do
  case "$f" in ''|'#'*) continue ;; esac
  rm -rf "$WORK/$f"
done < "$OVL/delete-list.txt"

# 4. Summary: how far the work tree now stands from pristine mu300.
n=$(git -C "$WORK" status --porcelain | wc -l)
echo "overlay applied: $n files changed vs pristine mu300-linux"
