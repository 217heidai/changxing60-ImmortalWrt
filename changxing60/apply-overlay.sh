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
# .git may be a gitfile (linked worktree/submodule), not a directory.
[ -e "$WORK/.git" ] || { echo "mu300/ not found. Run sh scripts/fetch-mu300.sh first." >&2; exit 1; }
# Pinned revision first, before the lock/manifest/copy touch the tree:
# overlaying any other mu300 HEAD silently ships unpinned upstream code
# under the pinned rev stamps (fetch-mu300.sh normally guarantees this,
# but a manual checkout or a stale tree bypassed it).
PINNED_REV=$(cat "$TOP/mu300-rev.txt") || { echo "cannot read $TOP/mu300-rev.txt" >&2; exit 1; }
case "$PINNED_REV" in *[!0-9a-f]*|'') echo "bad mu300-rev.txt (want 40 lowercase hex): $PINNED_REV" >&2; exit 1 ;; esac
[ "${#PINNED_REV}" -eq 40 ] || { echo "bad mu300-rev.txt (want 40 lowercase hex): $PINNED_REV" >&2; exit 1; }
WORK_HEAD=$(git -C "$WORK" rev-parse HEAD 2>/dev/null) || { echo "cannot read HEAD of $WORK" >&2; exit 1; }
[ "$WORK_HEAD" = "$PINNED_REV" ] || {
  echo "OVERLAY REJECTED: mu300 HEAD $WORK_HEAD is not the pinned mu300-rev.txt $PINNED_REV" >&2
  echo "Run sh scripts/fetch-mu300.sh first." >&2; exit 1; }
# One run at a time: two concurrent runs race the manifest, the copy
# and the delete list, and each can delete what the other just copied.
command -v flock >/dev/null 2>&1 || { echo "missing host tool: flock" >&2; exit 1; }
[ ! -L "$WORK/.changxing60-overlay.lock" ] || { echo "OVERLAY REJECTED: lock is a symlink" >&2; exit 1; }
exec 9>"$WORK/.changxing60-overlay.lock"
flock -n 9 || { echo "another apply-overlay.sh run holds $WORK" >&2; exit 1; }
# An overlay .git (top-level or nested) would be copied over the mu300
# checkout's own .git and silently repoint HEAD/index at another repo.
git_in_overlay=$(find "$OVL/overlay" -name .git -print) || {
  echo "OVERLAY LIST FAILED: cannot walk $OVL/overlay" >&2; exit 1; }
if [ -n "$git_in_overlay" ]; then
  echo "OVERLAY REJECTED: .git inside the overlay:" >&2
  echo "$git_in_overlay" >&2; exit 1
fi

# 1. Copy overlay files into the mu300 tree (overwrites same-path files, adds new ones).
# cp only adds/overwrites: a file removed from the overlay would stay in
# the work tree forever and keep shipping. Track what the overlay put
# there in a manifest at the work-tree root; on the next run, paths in
# the old manifest but not in the current overlay are cleaned up first
# (restored from mu300 HEAD if upstream tracks them -- the overlay had
# overwritten an upstream file -- deleted if they were overlay-only).
# First run has no manifest and just records one.
MANIFEST="$WORK/.changxing60-overlay-files"
new_list=$(mktemp)
# Signal traps must exit: a handler that only cleans up lets the script
# resume after SIGTERM/SIGINT and keep copying into a tree the caller
# believes is stopped. The EXIT trap then does the cleanup once.
trap 'rm -f "$new_list" "$new_list.raw" "$new_list.sorted" "$MANIFEST.part.$$"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
# find to a file first, rc checked: piped into sed/sort, a find that
# could not walk part of the overlay would report sort's rc and record
# a partial manifest, and the next run would delete the missing paths.
(cd "$OVL/overlay" && find . \( -type f -o -type l \) -print) > "$new_list.raw" || {
  echo "OVERLAY LIST FAILED: cannot walk $OVL/overlay" >&2; exit 1; }
# sort/sed rc checked separately: piped, a failed sort recorded a
# truncated manifest and the next run deleted the missing paths.
LC_ALL=C sort "$new_list.raw" > "$new_list.sorted" || {
  echo "OVERLAY LIST FAILED: cannot sort overlay file list" >&2; exit 1; }
sed 's|^\./||' "$new_list.sorted" > "$new_list" || {
  echo "OVERLAY LIST FAILED: cannot strip overlay file list" >&2; exit 1; }
rm -f "$new_list.raw" "$new_list.sorted"
# One path per line: whitespace/glob names cannot be represented safely.
if grep -q '[[:space:]*?[]' "$new_list"; then
  echo "OVERLAY LIST REJECTED: overlay path with whitespace or glob character:" >&2
  grep '[[:space:]*?[]' "$new_list" >&2; exit 1
fi
# Reserved root names: an overlay copy of the lock/manifest would
# unlink the held lock (cp --remove-destination) or overwrite the
# manifest just written. A root #-name is unrepresentable in the
# manifest (read back as a comment, so cleanup would skip it).
if grep -qE '^(\.changxing60-overlay\.lock|\.changxing60-overlay-files(\.part\..*)?|#)' "$new_list"; then
  echo "OVERLAY LIST REJECTED: reserved or #-leading root name:" >&2
  grep -E '^(\.changxing60-overlay\.lock|\.changxing60-overlay-files(\.part\..*)?|#)' "$new_list" >&2; exit 1
fi
# Normalise the delete list ONCE and use that form everywhere below
# (overlap check, dirty allow-list, validation, deletion): each site
# used to normalise differently, so ./foo//bar passed one check and
# named a different (or no) path at deletion time.
delete_list=$(mktemp)
trap 'rm -f "$new_list" "$new_list.raw" "$new_list.sorted" "$MANIFEST.part.$$" "$delete_list"' EXIT
while IFS= read -r d || [ -n "$d" ]; do
  case "$d" in ''|'#'*) continue ;; esac
  case "$d" in /*|*[[:space:]]*|*[*?]*|*'['*)
    echo "DELETE-LIST REJECTED: $d" >&2; exit 1 ;;
  esac
  while case "$d" in ./*) true ;; *) false ;; esac; do d=${d#./}; done
  while case "$d" in *//*) true ;; *) false ;; esac; do d=$(printf '%s' "$d" | sed 's|//*|/|g'); done
  while case "$d" in */./*) true ;; *) false ;; esac; do d=$(printf '%s' "$d" | sed 's|/\./|/|g'); done
  while case "$d" in */) true ;; *) false ;; esac; do d=${d%/}; done
  case "$d" in ''|.|..|../*|*/..|*/../*|.git|.git/*|*/.git|*/.git/*|.changxing60-overlay.lock|.changxing60-overlay-files|.changxing60-overlay-files.part.*)
    echo "DELETE-LIST REJECTED: $d (must stay inside the mu300 tree, not a reserved name)" >&2
    exit 1 ;;
  esac
  printf '%s\n' "$d" >> "$delete_list"
done < "$OVL/delete-list.txt"
# Overlay/delete-list overlap: a path the overlay copies and the delete
# list then removes shipped silently missing (copy, chmod, delete, all
# green). Reject before anything is copied or cleaned up. An entry
# overlaps when it equals an overlay path, is a parent directory of one,
# or sits under an overlay file.
while IFS= read -r d; do
  while IFS= read -r f; do
    case "$f" in
      "$d"|"$d"/*) echo "OVERLAY/DELETE-LIST OVERLAP: overlay $f is deleted by delete-list entry $d" >&2; exit 1 ;;
    esac
    case "$d" in
      "$f"/*) echo "OVERLAY/DELETE-LIST OVERLAP: delete-list entry $d is under overlay file $f" >&2; exit 1 ;;
    esac
  done < "$new_list"
done < "$delete_list"
# Dirty-tree gate: HEAD is pinned above, but uncommitted edits in the
# mu300 tree were silently overwritten by the copy, restored away by
# the manifest cleanup, or shipped as if they were overlay content.
# Dirt is expected only where a previous overlay run put it: the old
# manifest, the current overlay list, delete-list paths (deleted
# tracked files) and patch targets. Anything else is a local edit
# this run would destroy or ship unreviewed -- refuse before touching.
dirty=$(git -C "$WORK" -c core.quotePath=false status --porcelain) || {
  echo "OVERLAY REJECTED: cannot read git status of $WORK" >&2; exit 1; }
if [ -n "$dirty" ]; then
  allow_list=$(mktemp)
  trap 'rm -f "$new_list" "$new_list.raw" "$new_list.sorted" "$MANIFEST.part.$$" "$delete_list" "$allow_list"' EXIT
  cat "$new_list" > "$allow_list"
  [ -f "$MANIFEST" ] && cat "$MANIFEST" >> "$allow_list"
  # Both sides of every patch: a delete-file patch has +++ /dev/null
  # and its target only on the --- a/ side, so the deleted path was
  # not allowed and the second run rejected its own patch as dirt.
  sed -n 's|^+++ b/||p; s|^--- a/||p' "$OVL"/patches/*.patch | grep -vx /dev/null >> "$allow_list" || true
  cat "$delete_list" >> "$allow_list"
  printf '%s\n' .changxing60-overlay.lock .changxing60-overlay-files >> "$allow_list"
  bad_dirty=
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    p=${line#???}
    case "$p" in *' -> '*) p=${p##* -> } ;; esac
    # git collapses an untracked directory to "?? dir/"; strip the
    # slash so the prefix tests below compare whole components.
    p=${p%/}
    ok=
    case "$p" in .changxing60-overlay-files.part.*) ok=1 ;; esac
    while IFS= read -r a; do
      [ -n "$a" ] || continue
      # p under an allowed path, or an allowed path under p (git
      # collapses an untracked directory to one "?? dir/" line).
      case "$p" in "$a"|"$a"/*) ok=1; break ;; esac
      # Allowed path under a collapsed untracked dir: whole-component
      # prefix only -- "$p"* also allowed tools/foobar for dirty
      # tools/foo, waving through an unrelated local edit.
      case "$a" in "$p"/*) ok=1; break ;; esac
    done < "$allow_list"
    [ -n "$ok" ] || bad_dirty="$bad_dirty
$line"
  done <<EOF_DIRTY
$dirty
EOF_DIRTY
  rm -f "$allow_list"
  if [ -n "$bad_dirty" ]; then
    echo "OVERLAY REJECTED: mu300 tree has local changes outside the overlay/delete/patch set:" >&2
    printf '%s\n' "$bad_dirty" >&2
    echo "Commit, stash or discard them first; apply-overlay would overwrite or ship them." >&2
    exit 1
  fi
fi
if [ -f "$MANIFEST" ]; then
  # Two passes: validate every entry before deleting any. One pass
  # deleted the entries above a bad one, then died -- a half-cleaned
  # tree the next run could not tell from a finished cleanup.
  for pass in 1 2; do
  while IFS= read -r f || [ -n "$f" ]; do
    case "$f" in '' ) continue ;; esac
    case "$f" in
      /*|.|..|../*|*/..|*/../*|./*|*//*|*/./*|*/|.git|.git/*|*/.git|*/.git/*|*[[:space:]]*|*[*?]*|*'['*|'#'*|.changxing60-overlay.lock|.changxing60-overlay-files|.changxing60-overlay-files.part.*)
        echo "OVERLAY MANIFEST REJECTED: $f" >&2; exit 1 ;;
    esac
    grep -qxF -- "$f" "$new_list" && continue
    # A symlinked intermediate component would redirect the cleanup
    # outside the work tree (same guard as the delete list below).
    p= rest=$f
    while case "$rest" in */*) true ;; *) false ;; esac; do
      p=${p:+$p/}${rest%%/*}
      rest=${rest#*/}
      if [ -L "$WORK/$p" ]; then
        echo "OVERLAY MANIFEST REJECTED: $f (intermediate component $p is a symlink)" >&2
        exit 1
      fi
    done
    [ "$pass" -eq 2 ] || continue
    if git -C "$WORK" ls-files --error-unmatch -- "$f" >/dev/null 2>&1; then
      git -C "$WORK" checkout HEAD -- "$f"
      echo "overlay removed, restored upstream: $f"
    else
      rm -f "$WORK/$f"
      echo "overlay removed, deleted stale: $f"
    fi
    # Prune directories the removal emptied, up to the work-tree root.
    d=$(dirname "$f")
    while [ "$d" != "." ]; do
      rmdir "$WORK/$d" 2>/dev/null || break
      d=$(dirname "$d")
    done
  done < "$MANIFEST"
  done
fi
# Manifest lands (atomically) BEFORE the copy: killed mid-copy, the
# next run still knows the full overlay set and simply re-copies;
# with the old order it cleaned up against a stale manifest. Stale
# .part files from a killed run are dropped first (the trap above
# covers this run's own): left behind, they sit in the work tree
# root forever and count as changed files in the summary below.
rm -f "$MANIFEST".part.*
cp "$new_list" "$MANIFEST.part.$$" && mv "$MANIFEST.part.$$" "$MANIFEST"
# Reject symlinked intermediate components in the destination: cp
# --remove-destination unlinks a destination symlink file, but a
# symlinked directory component still redirects the copy outside.
while IFS= read -r f; do
  p= rest=$f
  while case "$rest" in */*) true ;; *) false ;; esac; do
    p=${p:+$p/}${rest%%/*}; rest=${rest#*/}
    if [ -L "$WORK/$p" ]; then
      echo "OVERLAY REJECTED: $f (destination component $p is a symlink)" >&2; exit 1
    fi
  done
done < "$new_list"
cp -a --remove-destination --no-preserve=ownership "$OVL/overlay/." "$WORK/"

# Overlay scripts edited through the GitHub API lose their executable bit
# (stored 100644), so the cp above can overwrite mu300's executable script
# with a non-executable one and direct invocation fails (run #19:
# openwrt/build-rootfs.sh Permission denied). Restore +x on overlay scripts.
# Only overlay scripts: chmodding every .sh in the whole mu300 tree
# also flipped upstream/data scripts the overlay never touched. Any
# shebang file, not just *.sh: extensionless and .py helpers invoked by
# path lost their bit the same way.
while IFS= read -r f; do
  if [ -f "$WORK/$f" ] && [ ! -L "$WORK/$f" ] &&
     [ "$(head -c 2 "$WORK/$f" 2>/dev/null)" = '#!' ]; then chmod +x "$WORK/$f"; fi
done < "$new_list"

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
    /*|.|..|../*|*/..|*/../*|.git|.git/*|*/.git|*/.git/*|.changxing60-overlay.lock|.changxing60-overlay-files|.changxing60-overlay-files.part.*)
      echo "DELETE-LIST REJECTED: $f (must stay inside the mu300 tree, not a reserved name)" >&2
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
done < "$delete_list"
while IFS= read -r f || [ -n "$f" ]; do
  case "$f" in ''|'#'*) continue ;; esac
  rm -rf "$WORK/$f"
  # Assert, do not assume: a delete that silently did not happen (read-only mount,
  # a path that came back as a symlink) ships the mu300 file it was meant to drop.
  if [ -e "$WORK/$f" ] || [ -L "$WORK/$f" ]; then
    echo "DELETE FAILED: $f still present after rm -rf" >&2
    exit 1
  fi
done < "$delete_list"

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
# The allowlisted etc/mu300 directory itself is excluded above, so a
# payload dropped inside it (etc/mu300/evil.sh, or etc/mu300 as a
# symlink out of the tree) matched nothing: only the model file may
# live there.
for d in openwrt rootfs; do
  mu_dir="$WORK/$d/overlay/etc/mu300"
  if [ -L "$mu_dir" ]; then
    echo "RESIDUAL mu300: $d/overlay/etc/mu300 is a symlink" >&2; exit 1
  fi
  if [ -d "$mu_dir" ]; then
    extra=$(find "$mu_dir" -mindepth 1 ! -path "$mu_dir/model" -print) || {
      echo "RESIDUAL mu300 scan failed (cannot walk $mu_dir)" >&2; exit 1; }
    if [ -n "$extra" ] || { [ "$d" = rootfs ] && [ -e "$mu_dir/model" ]; }; then
      echo "RESIDUAL mu300 FILES under $d/overlay/etc/mu300 (only openwrt etc/mu300/model may ship):" >&2
      echo "$extra" >&2; exit 1
    fi
    if [ -L "$mu_dir/model" ]; then
      echo "RESIDUAL mu300: etc/mu300/model is a symlink" >&2; exit 1
    fi
  fi
done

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
