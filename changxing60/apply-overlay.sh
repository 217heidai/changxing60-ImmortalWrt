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
# Validate the whole list before deleting anything: an absolute or parent-escaping
# entry would rm -rf outside the work tree, and finding it halfway through the list
# would already have deleted the entries above it.
# read returns nonzero on a final line with no trailing newline even
# though it filled $f; the || arm keeps that last entry from being
# silently skipped by both loops.
while IFS= read -r f || [ -n "$f" ]; do
  case "$f" in ''|'#'*) continue ;; esac
  case "$f" in
    /*|.|..|../*|*/..|*/../*)
      echo "DELETE-LIST REJECTED: $f (must stay inside the mu300 tree)" >&2
      exit 1 ;;
    # Whitespace (incl. a CRLF carriage return) or a glob character makes
    # the entry name a path that does not exist: rm -rf silently deletes
    # nothing and the still-present assert below checks the same wrong
    # path, so the file the entry meant to drop ships.
    *[[:space:]]*|*[*?]*|*'['*)
      echo "DELETE-LIST REJECTED: $f (no whitespace or glob characters)" >&2
      exit 1 ;;
  esac
  # A symlinked intermediate component redirects the rm -rf below
  # outside the work tree (openwrt/overlay -> /etc would delete
  # /etc/init.d/...). Check every proper prefix; the final component
  # itself may be a symlink, rm -rf unlinks it without following it.
  # A trailing slash makes the final component intermediate too
  # (rm -rf link/ deletes the target contents), and the loop checks it.
  p= rest=$f
  while case "$rest" in */*) true ;; *) false ;; esac; do
    p=${p:+$p/}${rest%%/*}
    rest=${rest#*/}
    if [ -L "$WORK/$p" ]; then
      echo "DELETE-LIST REJECTED: $f (intermediate component $p is a symlink)" >&2
      exit 1
    fi
  done
done < "$OVL/delete-list.txt"
while IFS= read -r f || [ -n "$f" ]; do
  case "$f" in ''|'#'*) continue ;; esac
  rm -rf "$WORK/$f"
  # Assert, do not assume: a delete that silently did not happen (read-only mount,
  # a path that came back as a symlink) ships the mu300 file it was meant to drop.
  if [ -e "$WORK/$f" ] || [ -L "$WORK/$f" ]; then
    echo "DELETE FAILED: $f still present after rm -rf" >&2
    exit 1
  fi
done < "$OVL/delete-list.txt"

# 3b. Residual mu300 names in the trees that ship. The delete list only drops what it
# names, so an upstream addition under a mu300 name would sail through it; scan the
# two overlay trees (the parts that reach the image -- other-device files elsewhere
# in the mu300 tree are inert and kept, see delete-list.txt) and fail on any hit.
# The one allowlisted name is etc/mu300/model, which ufi-tools reads for the device
# model and build-rootfs.sh hard-gates on.
# No 2>/dev/null and the find rc is checked: a scan that could not walk
# part of the tree must fail the build, not report "nothing found".
leftover=$(find "$WORK/openwrt/overlay" "$WORK/rootfs/overlay" -iname '*mu300*' \
  ! -path "$WORK/openwrt/overlay/etc/mu300" \
  ! -path "$WORK/openwrt/overlay/etc/mu300/model") || {
  echo "RESIDUAL mu300 scan failed (find could not walk the shipped overlays)" >&2
  exit 1
}
if [ -n "$leftover" ]; then
  echo "RESIDUAL mu300 FILES in the shipped overlays (delete-list.txt needs them):" >&2
  echo "$leftover" >&2
  exit 1
fi

# 3c. No SSH authorized_keys ships (dropbear is password + LAN-only): a key
# file in either shipped overlay -- ours or an upstream addition -- would
# grant whoever holds that private key root on every device. build-rootfs.sh
# re-checks the assembled image; this fails earlier, at overlay time.
keys=$(find "$WORK/openwrt/overlay" "$WORK/rootfs/overlay" -name authorized_keys) || {
  echo "AUTHORIZED_KEYS scan failed (find could not walk the shipped overlays)" >&2
  exit 1
}
if [ -n "$keys" ]; then
  echo "AUTHORIZED_KEYS in the shipped overlays (none may ship):" >&2
  echo "$keys" >&2
  exit 1
fi

# 4. Summary: how far the work tree now stands from pristine mu300.
n=$(git -C "$WORK" status --porcelain | wc -l)
echo "overlay applied: $n files changed vs pristine mu300-linux"
