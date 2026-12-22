#!/bin/sh
# changxing60/package.sh — assemble the openwrt-tools installer package.
#
# Takes the already-built pieces (5.4 vendor kernel, ImmortalWrt rootfs,
# static busybox, stock dumps) plus the e5 installer bundle files, and
# produces an installable changxing60-*.zip in the e5 layout that
# kanoqwq/openwrt-tools accepts (adapter=e5, profile=changxing60,
# kernel=e5-boot-v2, layout=e5root-ext4).
#
# It does NOT build the kernel or the rootfs (the CI kernel/rootfs jobs do
# that), and it does NOT reimplement e5's installer: OpenWrt-Installer.py
# is e5's flash.py, copied verbatim from the installer bundle input, because
# openwrt-tools loads it and calls its functions (android_tools, push,
# su_checked, gz_metadata, ...). Same for scripts/tools/e5-update.py.
#
# Usage (all paths relative to the repo root unless absolute):
#   sh changxing60/package.sh \
#     --kernel <5.4 Image> --modules <dir of .ko> \
#     --rootfs <immortalwrt rootfs .tar.gz> \
#     --busybox <static arm64 busybox> \
#     --dumps <dir with boot_a.img + misc-head.bin> \
#     --installer-bundle <dir with e5 bundle files, see below> \
#     --mu300-tree <mu300 dir after fetch+overlay, default mu300> \
#     [--logdw <prebuilt static logdw>] [--profile <profile json>] \
#     [--version <string>] [--rootfs-size 2048M] \
#     --out <releases dir>
#
# The installer bundle dir must contain (flat, no subdirs):
#   flash.py boot-slots.py part-two-stage.py storage-api.py boot-control.py
#   storage-lib.sh boot-args.sh gpt-api.py e5-update.py collect-device-files.sh
#   part-write.sh userdata-image.sh android-loop.sh ext4-geometry.sh
# The CI workflow stages it from the vendored changxing60/installer-bundle/
# (see its README.md; the upstream e5-linux repo is gone). The packager
# only copies these files; it never modifies them.
#
# The mu300 tree must contain (after fetch-mu300.sh + apply-overlay.sh):
#   boot/build-boot-image.py boot/init boot/module-order.txt
#   android-vendor/ueventd-perms.sh tools/logdw/logdw.c
# logdw is compiled from source unless --logdw is given.
#
# Outputs (under <out>/<version>/):
#   changxing60-<version>.zip  (+ .sha256, + .json, + BUILD-RUN.json)
# The zip holds, at its root: OpenWrt-Installer.py, scripts/, files/.
# files/ holds: boot.img, boot.json, boot-misc-slot-b.bin, openwrt.ext4.gz,
#   ext4-tools.tar, device-profile.json, RELEASE.json, BUILD.json, VERSION,
#   SHA256SUMS, busybox, kernel.config + modules.in-tree (if present),
#   collect-device-files.sh, part-write.sh, userdata-image.sh, android-loop.sh.
#
# Must run as root (or via sudo): mke2fs -d and the rootfs chown need it.
# Fails with a clear message if any required input is missing.
set -eu

PROG=package.sh
die() { echo "$PROG: $*" >&2; exit 1; }
need_file() { [ -f "$1" ] || die "missing required file: $1"; }
# Payload inputs must be non-empty too: an empty kernel/rootfs/bundle
# file passes need_file and only fails hours later (or ships).
need_nonempty() { [ -f "$1" ] && [ -s "$1" ] || die "missing or empty required file: $1"; }
need_dir() { [ -d "$1" ] || die "missing required directory: $1"; }
need_exec() { [ -x "$1" ] || die "not executable: $1"; }
# Revision stamps, located from this script (changxing60/package.sh in the
# repo), never from the cwd: a cwd guess silently stamped "unknown" when
# the packager ran from anywhere but the repo root. They are read after
# argument parsing below, as part of the cheap validation that runs
# before the output lock deletes the previous package.
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$SCRIPT_DIR/.." && pwd)

KERNEL= MODULES= ROOTFS= BUSYBOX= DUMPS= PROFILE= INSTALLER_BUNDLE=
MU300_TREE=mu300 LOGDW= VERSION= OUT= ROOTFS_SIZE=2048M
# Version metadata single source: every stamp below (default --version,
# RELEASE.json, BUILD.json) derives from these two. MU300_WRT_VER is the
# workflow env of the same name build-rootfs.sh consumes, so the rootfs
# actually built and the version stamped on the package cannot drift.
FLAVOUR=${MU300_FLAVOUR:-immortalwrt}
case "$FLAVOUR" in
    immortalwrt) WRT_VER=${MU300_WRT_VER:-25.12.2} ;;
    openwrt)     WRT_VER=${MU300_WRT_VER:-25.12.6} ;;
    *) die "bad MU300_FLAVOUR: $FLAVOUR (openwrt or immortalwrt)" ;;
esac
KERNEL_VER=${CHANGXING60_KERNEL_VER:-5.4.254}
case "$WRT_VER" in
    25.12.[0-9]*) case ${WRT_VER#25.12.} in *[!0-9]*) die "bad MU300_WRT_VER: $WRT_VER (want 25.12.<digits>)";; esac ;;
    *) die "bad MU300_WRT_VER: $WRT_VER (want 25.12.<digits>)" ;;
esac
case "$KERNEL_VER" in ''|*[!A-Za-z0-9._-]*) die "bad CHANGXING60_KERNEL_VER: $KERNEL_VER";; esac
# Build epoch, honouring SOURCE_DATE_EPOCH: timestamps stamped into
# the package (zip/tar entries, RELEASE/BUILD) derive from it. This
# does NOT make the package reproducible: mke2fs UUID/superblock,
# rootfs tar contents, apk/regdb/hosts inputs still vary per build.
EPOCH=${SOURCE_DATE_EPOCH:-$(date -u +%s)}
case "$EPOCH" in ''|*[!0-9]*) die "bad SOURCE_DATE_EPOCH: $EPOCH";; esac
[ "${#EPOCH}" -le 10 ] || die "bad SOURCE_DATE_EPOCH: $EPOCH"
SOURCE_DATE_EPOCH=$EPOCH; export SOURCE_DATE_EPOCH
# Every option takes a value, exactly once. Validated here, before
# the output lock below deletes the previous package: a missing value
# used to die on an unbound $2, a duplicate silently took the last,
# and a bad --rootfs-size only failed at mke2fs, after the boot image
# was built and the old package already deleted.
seen_args=
while [ $# -gt 0 ]; do
    case "$1" in --kernel|--modules|--rootfs|--busybox|--dumps|--profile|--installer-bundle|--mu300-tree|--logdw|--version|--rootfs-size|--out) ;;
        *) die "unknown argument: $1";; esac
    [ $# -ge 2 ] || die "missing value for $1"
    [ -n "$2" ] || die "empty value for $1"
    case " $seen_args " in *" $1 "*) die "duplicate argument: $1";; esac
    seen_args="$seen_args $1"
    case "$1" in
        --kernel) KERNEL=$2; shift 2;;
        --modules) MODULES=$2; shift 2;;
        --rootfs) ROOTFS=$2; shift 2;;
        --busybox) BUSYBOX=$2; shift 2;;
        --dumps) DUMPS=$2; shift 2;;
        --profile) PROFILE=$2; shift 2;;
        --installer-bundle) INSTALLER_BUNDLE=$2; shift 2;;
        --mu300-tree) MU300_TREE=$2; shift 2;;
        --logdw) LOGDW=$2; shift 2;;
        --version) VERSION=$2; shift 2;;
        --rootfs-size) ROOTFS_SIZE=$2; shift 2;;
        --out) OUT=$2; shift 2;;
    esac
done
[ -n "$KERNEL" ] || die "missing --kernel"
[ -n "$MODULES" ] || die "missing --modules"
[ -n "$ROOTFS" ] || die "missing --rootfs"
[ -n "$BUSYBOX" ] || die "missing --busybox"
[ -n "$DUMPS" ] || die "missing --dumps"
[ -n "$INSTALLER_BUNDLE" ] || die "missing --installer-bundle"
[ -n "$OUT" ] || die "missing --out"
# Default profile located from this script, not the cwd (same rule as
# the rev stamps above): running from elsewhere failed late on a
# missing changxing60/files/device-profile.json.
[ -z "$PROFILE" ] && PROFILE=$SCRIPT_DIR/files/device-profile.json
case "$ROOTFS_SIZE" in
    [0-9]*[KMG]|[0-9]*) ;;
    *) die "bad --rootfs-size: $ROOTFS_SIZE (want e.g. 2048M)";;
esac
case "$ROOTFS_SIZE" in *[KMG][0-9]*|*[KMG][KMG]*|0|0[KMG]|00*) die "bad --rootfs-size: $ROOTFS_SIZE";; esac

# A previous run's package must not survive this run: once the cheap
# input validation below has passed, take the exclusive OUTDIR lock
# and delete the old trio and verified stamp, so no later failure
# leaves BUILD-RUN.json claiming state=verified (or a zip an upload
# step picks up) for a package this run never produced. The cheap
# checks run BEFORE the lock on purpose: a typo'd input path used to
# delete the previous good package and only then fail. The lock is
# held to exit (fd 9): a second run on the same OUTDIR dies there
# instead of the two deleting and rewriting each other's outputs.
# Stale .part files from a killed run are dropped under the lock,
# where no live run can own them. The new stamp is written last,
# after validation.
lock_outdir() {
    # Canonicalise before judging: --out as a symlink (or ./, ../, a
    # symlinked parent) to / or $HOME bypassed the old string match
    # and the cleanup below then deleted package-named files there.
    [ ! -L "$OUT" ] || die "refusing --out $OUT (symlink)"
    mkdir -p "$OUT" || die "cannot create output directory: $OUT"
    OUT=$(cd "$OUT" && pwd -P) || die "cannot resolve output directory: $OUT"
    _home=$(cd "$HOME" 2>/dev/null && pwd -P) || _home=$HOME
    case "$OUT" in /|"$_home"|/root|/etc|/usr|/var|/bin|/sbin|/boot|/dev|/proc|/sys)
        die "refusing --out $OUT (cleanup would run in a system/home directory)";; esac
    PKGNAME="changxing60-$VERSION"
    OUTDIR="$OUT/$VERSION"
    [ ! -L "$OUTDIR" ] || die "refusing output directory $OUTDIR (symlink)"
    command -v flock >/dev/null 2>&1 || die "missing host tool: flock"
    # Lock the whole --out, not just this version: the cleanup below
    # removes old packages of every version, which a concurrent run
    # for another version would be rewriting. A symlinked lock file
    # would truncate its target before flock ever runs.
    [ ! -L "$OUT/.package.lock" ] || die "refusing lock file $OUT/.package.lock (symlink)"
    exec 9>"$OUT/.package.lock"
    flock -n 9 || die "another package.sh run holds $OUT"
    mkdir -p "$OUTDIR" || die "cannot create output directory: $OUTDIR"
    [ ! -L "$OUTDIR" ] || die "refusing output directory $OUTDIR (symlink)"
    # Old packages of OTHER versions too: deleting only this version
    # left a previous release zip in --out for a glob upload (or a
    # human) to pick up as this run's output. Only the known package
    # names are removed, never other files in --out.
    # Narrow scope: only this packager's own names. A changxing60-*.json
    # glob in every subdirectory deleted unrelated files that merely
    # matched the prefix; a version dir's package is named after the
    # directory, and root sidecars only go with a same-stem zip.
    for z in "$OUT"/changxing60-*.zip; do
        [ -f "$z" ] || continue
        rm -f "$z" "$z.sha256" "${z%.zip}.json"
    done
    rm -f "$OUT"/BUILD-RUN.json
    for d in "$OUT"/*/; do
        [ -d "$d" ] && [ ! -L "${d%/}" ] || continue
        v=${d%/}; v=${v##*/}
        case "$v" in .*|*[!A-Za-z0-9._-]*) continue ;; esac
        rm -f "$d".changxing60-"$v".zip.part.* "$d".changxing60-"$v".json.part.* \
            "$d".BUILD-RUN.json.part.* "$d"changxing60-"$v".zip \
            "$d"changxing60-"$v".zip.sha256 "$d"changxing60-"$v".json \
            "$d"BUILD-RUN.json
    done
}
MU300_REV=$(cat "$TOP/mu300-rev.txt") || die "cannot read $TOP/mu300-rev.txt"
# Exactly one full commit id: a short rev, a branch name or trailing
# junk would stamp a package that does not identify its mu300 source,
# and could never equal the tree HEAD checked below.
case "$MU300_REV" in *[!0-9a-f]*|'') die "bad mu300-rev.txt (want 40 lowercase hex): $MU300_REV";; esac
[ "${#MU300_REV}" -eq 40 ] || die "bad mu300-rev.txt (want 40 lowercase hex): $MU300_REV"
E5_REV=$(cat "$SCRIPT_DIR/e5-rev.txt") || die "cannot read $SCRIPT_DIR/e5-rev.txt"
case "$E5_REV" in *[!0-9a-f]*|'') die "bad e5-rev.txt (want 40 lowercase hex): $E5_REV";; esac
[ "${#E5_REV}" -eq 40 ] || die "bad e5-rev.txt (want 40 lowercase hex): $E5_REV"
# Version: explicit --version wins, else date + flavour + mu300 short rev.
if [ -z "$VERSION" ]; then
    VERSION="$(date -u +%Y%m%d)-$FLAVOUR-$WRT_VER-${MU300_REV%"${MU300_REV#???????}"}"
fi
# Dot-leading (., .., .hidden) rejected too: the version becomes a
# directory under --out, and .. would escape it.
case "$VERSION" in .*|-*|*[!A-Za-z0-9._-]*|'') die "bad --version: $VERSION";; esac
[ "${#VERSION}" -le 100 ] || die "bad --version (over 100 chars): $VERSION"
# A version naming a sidecar/lock file would make OUTDIR collide with
# the cleanup targets in lock_outdir (rm of a directory, mid-cleanup).
case "$VERSION" in BUILD-RUN.json|.package.lock|*.zip|*.zip.sha256|*.json)
    die "bad --version (collides with package sidecar names): $VERSION" ;; esac
# A quoted rootfs glob must resolve to exactly one tarball here, not
# pick the first of several stale ones (or die later as a missing file
# named with a literal *): the workflow gates its glob the same way.
# A literal existing path wins first, so a tarball whose name holds
# brackets is not glob-expanded away; IFS= keeps a pattern whose
# directory holds spaces one word while it expands.
if [ ! -f "$ROOTFS" ]; then
    case "$ROOTFS" in *[*?[]*)
        _ifs=$IFS; IFS=; set -- $ROOTFS; IFS=$_ifs
        [ $# -eq 1 ] && [ -f "$1" ] || die "--rootfs glob must match exactly one file, got: $*"
        ROOTFS=$1 ;;
    esac
fi
# The mu300 tree the boot material is taken from must be the pinned
# revision the package stamps claim (build-rootfs.sh gates its tree
# the same way); a tree at another HEAD would ship unpinned boot code
# under a pinned rev stamp.
need_dir "$MU300_TREE"
MU300_HEAD=$(git -C "$MU300_TREE" rev-parse HEAD 2>/dev/null) || \
    die "cannot read HEAD of --mu300-tree $MU300_TREE (not a git checkout?)"
[ "$MU300_HEAD" = "$MU300_REV" ] || \
    die "mu300 tree HEAD $MU300_HEAD is not the pinned mu300-rev.txt $MU300_REV"

# Host tools first: file/od below are used by the architecture gates,
# and a missing one used to surface as a misleading gate failure.
for cmd in python3 mke2fs dumpe2fs e2fsck gzip readelf zip unzip file od flock git sha256sum; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing host tool: $cmd"
done
need_nonempty "$KERNEL"
need_dir "$MODULES"
need_nonempty "$ROOTFS"
need_nonempty "$BUSYBOX"; need_exec "$BUSYBOX"
# Key binaries must be ARM64 ELF: a wrong-arch busybox/e5-ufs-id is
# executable and passes every existence check, then fails on the device
# with exec format error mid-install. file(1) names the architecture.
check_arm64() {
    file -b "$1" | grep -q '^ELF 64-bit LSB.*ARM aarch64' || die "not an ARM64 binary: $1"
}
check_arm64 "$BUSYBOX"
# Static, like logdw below: the boot ramdisk and installer run it
# where no loader exists, so a dynamically linked busybox passes the
# architecture gate and fails only on the device. Judged by PT_INTERP,
# not file(1) wording: a static-pie binary has no interpreter segment
# but file calls it neither "statically" nor "dynamically" linked.
check_static() {
    prog=$(readelf -l "$1" 2>/dev/null) || die "readelf failed on $1"
    if printf '%s\n' "$prog" | grep -qE '^[[:space:]]*INTERP[[:space:]]'; then
        die "dynamically linked (PT_INTERP present, must be static): $1"
    fi
}
check_static "$BUSYBOX"
# PT_INTERP whitelist: a dynamic glibc ARM64 tool passes the arch gate
# and fails on the musl device. Static (no INTERP) or musl/bionic only.
check_interp() {
    prog=$(readelf -l "$1" 2>/dev/null) || die "readelf failed on $1"
    interp=$(printf '%s\n' "$prog" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p')
    case "$interp" in ''|/lib/ld-musl-aarch64.so.1|/system/bin/linker64) ;;
        *) die "interpreter $interp will not run on the device: $1";; esac
}
need_dir "$DUMPS"
need_nonempty "$DUMPS/boot_a.img"
need_nonempty "$DUMPS/misc-head.bin"
need_nonempty "$PROFILE"
# Stock boot hard gate, pre-lock: exactly 64 MiB, ANDROID! header v4,
# and a sane AVB footer (magic AVBf, vbmeta block inside the image,
# AVB0 magic at its offset). A truncated/wrong dump otherwise failed
# inside build-boot-image.py after the old package was deleted, or
# worse, produced a boot.img LK rejects. misc-head is exactly 4 KiB.
python3 - "$DUMPS/boot_a.img" "$DUMPS/misc-head.bin" <<'PYEOF' || die "stock dumps failed the boot/AVB gate (see above)"
import os, struct, sys
boot, misc = sys.argv[1], sys.argv[2]
if os.path.getsize(misc) != 4096:
    sys.exit('misc-head.bin is %d bytes, want exactly 4096' % os.path.getsize(misc))
with open(boot, 'rb') as fh:
    head = fh.read(4096)
    fh.seek(0, 2); size = fh.tell()
    fh.seek(size - 64); footer = fh.read(64)
if size != 67108864:
    sys.exit('boot_a.img is %d bytes, want exactly 67108864 (64 MiB)' % size)
if head[:8] != b'ANDROID!' or struct.unpack_from('<I', head, 40)[0] != 4:
    sys.exit('boot_a.img is not an Android boot image header v4')
if footer[:4] != b'AVBf':
    sys.exit('boot_a.img has no AVB footer magic (AVBf) at end-64')
orig, vb_off, vb_size = struct.unpack_from('>QQQ', footer, 12)
if not (0 < vb_size and 0 < vb_off and vb_off + vb_size <= size - 64):
    sys.exit('boot_a.img AVB vbmeta block out of range: off=%d size=%d' % (vb_off, vb_size))
if orig > vb_off:
    sys.exit('boot_a.img AVB original_image_size %d past vbmeta offset %d' % (orig, vb_off))
with open(boot, 'rb') as fh:
    fh.seek(vb_off); magic = fh.read(4)
if magic != b'AVB0':
    sys.exit('boot_a.img vbmeta block has no AVB0 magic at offset %d' % vb_off)
PYEOF
# Full profile validation here, not only at staging time below: the
# weak check let a bad profile (or another device's) through the
# rootfs extraction and boot build before failing. The normalised
# minimal profile (exactly what the installer reads) is captured
# here and written verbatim at staging time -- one validation, not
# two copies that can drift.
PROFILE_JSON=$(python3 - "$PROFILE" <<'PYEOF'
import json, re, sys
src = json.load(open(sys.argv[1]))
profile, models = src.get('profile'), src.get('android_models', [])
assert isinstance(profile, str) and re.fullmatch(r'[A-Za-z0-9_-]+', profile)
assert profile == 'changxing60'
assert isinstance(models, list) and models
assert all(isinstance(m, str) and m.strip() for m in models)
print(json.dumps({'profile': profile, 'android_models': models}, indent=2))
PYEOF
) || die "invalid device profile (need profile=changxing60 + non-empty android_models): $PROFILE"
need_dir "$INSTALLER_BUNDLE"
BOOT_BUILD="$MU300_TREE/boot/build-boot-image.py"
need_nonempty "$BOOT_BUILD"
need_nonempty "$MU300_TREE/boot/init"
need_nonempty "$MU300_TREE/boot/module-order.txt"
need_nonempty "$MU300_TREE/android-vendor/ueventd-perms.sh"

# The installer bundle files (e5's flash.py and its runtime helpers).
# The packager copies them verbatim; it never edits them.
for f in flash.py boot-slots.py part-two-stage.py storage-api.py boot-control.py \
    storage-lib.sh boot-args.sh gpt-api.py e5-update.py collect-device-files.sh \
    part-write.sh userdata-image.sh android-loop.sh ext4-geometry.sh \
    android-bootchain.sh nv-persistence.py android-tf.sh storage.sh \
    device-flash-boot.sh device-install-image.sh device-stage-part-update.sh e5-gpt \
    e5-ufs-id sprd-bt-config.py \
    adb.exe AdbWinApi.dll AdbWinUsbApi.dll adb-macos adb-linux; do
    need_nonempty "$INSTALLER_BUNDLE/$f"
done

# The modules dir must hold every module the boot image's module-order lists.
n_ko=$(find "$MODULES" -maxdepth 1 -name '*.ko' | wc -l)
[ "$n_ko" -gt 0 ] || die "no .ko files in --modules $MODULES"
# Architecture early: a wrong-arch Image/.ko set (x86_64 build
# output, another board) passes every existence check and only fails
# on the device. The arm64 Image header magic is "ARMd" at offset
# 56; every .ko is checked, not a sample -- one wrong-arch module in
# an otherwise arm64 set is exactly what a sample misses.
[ "$(od -An -tx1 -j 56 -N 4 "$KERNEL" 2>/dev/null | tr -d ' \n')" = 41524d64 ] ||
    die "kernel is not an ARM64 Image (no ARMd magic at offset 56): $KERNEL"
# Full vermagic string, not just the release token: modules built
# with different config flags (SMP/preempt/modversions) share the
# release but insmod rejects them. Every boot-set module must carry
# exactly the same whole string, and be ET_REL (check_arm64 alone
# passes an ET_DYN/ET_EXEC ARM64 file renamed .ko).
VMAGIC=$(grep -aoh 'vermagic=[ -~]*' "$MODULES"/*.ko | sort -u) || die "cannot read vermagic in --modules $MODULES"
[ -n "$VMAGIC" ] && [ "$(printf '%s\n' "$VMAGIC" | wc -l)" -eq 1 ] ||
    die "no single vermagic in --modules $MODULES (got: $VMAGIC)"
for ko in "$MODULES"/*.ko; do
    [ -f "$ko" ] && [ ! -L "$ko" ] && [ -s "$ko" ] || die "module is not a non-empty regular file: $ko"
    check_arm64 "$ko"
    head -c 20 "$ko" | od -An -tx1 | tr -d ' \n' |
        grep -qE '^7f454c460201[0-9a-f]{20}0100b700$' ||
        die "module is not an ARM64 ET_REL ELF: $ko"
    v=$(grep -aoh 'vermagic=[ -~]*' "$ko") || die "module has no vermagic: $ko"
    [ "$v" = "$VMAGIC" ] || die "module vermagic $v != $VMAGIC: $ko"
done

# Root (or sudo) is needed: mke2fs -d populates the image from the rootfs
# tree, and the tree must be owned by root:root inside the image.
if [ "$(id -u)" -eq 0 ]; then SUDO=; elif command -v sudo >/dev/null 2>&1; then SUDO=sudo;
else die "run as root or install sudo (mke2fs/chown need it)"; fi
# logdw inputs are cheap to check too; compiling waits for $WORK below.
# A provided logdw and the bundle e5-ufs-id get their arch/interp gates
# HERE, before the lock deletes the previous package: both used to be
# checked only after rootfs extraction / boot build, so a wrong-arch
# input destroyed the old package and then failed.
if [ -n "$LOGDW" ]; then
    need_nonempty "$LOGDW"; need_exec "$LOGDW"
    check_arm64 "$LOGDW"; check_static "$LOGDW"
else
    need_nonempty "$MU300_TREE/tools/logdw/logdw.c"
    command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 || \
        die "missing aarch64-linux-gnu-gcc (install gcc-aarch64-linux-gnu, or pass --logdw)"
fi
check_arm64 "$INSTALLER_BUNDLE/e5-ufs-id"
check_interp "$INSTALLER_BUNDLE/e5-ufs-id"
# Identity, not just arch: any static ARM64 binary passed as busybox,
# logdw or e5-ufs-id, and the same file passed for two roles passed
# every gate. Each must carry its own name/applets in its strings and
# the three must be three different files. (A provided logdw is gated
# here; a compiled one is gated where it is built, below.)
grep -aq 'BusyBox v' "$BUSYBOX" || die "busybox has no BusyBox banner string: $BUSYBOX"
for applet in switch_root insmod mount; do
    grep -aq "$applet" "$BUSYBOX" || die "busybox lacks the $applet applet string: $BUSYBOX"
done
grep -aqi 'ufs' "$INSTALLER_BUNDLE/e5-ufs-id" || die "e5-ufs-id carries no ufs identity string: $INSTALLER_BUNDLE/e5-ufs-id"
if [ -n "$LOGDW" ]; then
    grep -aq 'logdw' "$LOGDW" || die "logdw carries no logdw identity string: $LOGDW"
fi
python3 - "$BUSYBOX" "$INSTALLER_BUNDLE/e5-ufs-id" ${LOGDW:+"$LOGDW"} <<'PYEOF' || die "busybox/logdw/e5-ufs-id are not distinct files (see above)"
import hashlib, sys
seen = {}
for path in sys.argv[1:]:
    h = hashlib.sha256(open(path, 'rb').read()).hexdigest()
    if h in seen:
        sys.exit('%s is byte-identical to %s' % (path, seen[h]))
    seen[h] = path
PYEOF
# Every module-order entry must exist in --modules (build-boot-image.py
# is the first other reader, after extraction): cheap, pre-lock.
python3 - "$MU300_TREE/boot/module-order.txt" "$MODULES" <<'PYEOF' || die "module-order.txt names a module missing from --modules $MODULES"
import sys
from pathlib import Path
mods = Path(sys.argv[2])
bad, entries = [], 0
for line in Path(sys.argv[1]).read_text().splitlines():
    name = line.strip()
    if not name or name.startswith('#'):
        continue
    entries += 1
    if '/' in name or not (mods / name).is_file() or (mods / name).stat().st_size == 0:
        bad.append(name)
if entries == 0:
    sys.exit('module-order.txt lists no modules')
if bad:
    sys.exit('module-order entries missing/empty in --modules: ' + ', '.join(bad[:10]))
PYEOF
# WORK/OUT space, pre-lock: WORK holds the extracted rootfs plus the
# ext4 image (ROOTFS_SIZE) and OUT the zip; on a small tmpfs the build
# died mid-mke2fs/gzip after the old package was already deleted.
# Estimate: ext4 size + rootfs tarball (extracted tree is larger, so
# also count it twice) for WORK, tarball + half the ext4 for OUT.
python3 - "$ROOTFS_SIZE" "$ROOTFS" "${TMPDIR:-/tmp}" "$OUT" <<'PYEOF' || die "not enough free space for packaging (see above)"
import os, re, shutil, sys
m = re.fullmatch(r'([0-9]+)([KMG]?)', sys.argv[1])
ext4 = int(m.group(1)) * {'': 1, 'K': 1024, 'M': 1024**2, 'G': 1024**3}[m.group(2)]
tar = os.path.getsize(sys.argv[2])
for label, path, need in (('WORK', sys.argv[3], ext4 + 2 * tar),
                          ('OUT', sys.argv[4], tar + ext4 // 2)):
    probe = path
    while not os.path.isdir(probe):
        probe = os.path.dirname(probe) or '.'
    free = shutil.disk_usage(probe).free
    if free < need:
        sys.exit('%s filesystem %s: %d MiB free, need about %d MiB'
                 % (label, probe, free // 1048576, need // 1048576))
PYEOF

# Rootfs tar pre-validation, pre-lock, with tarfile: extraction used
# to trust the tarball, so a member escaping via ../, an absolute
# path, a hardlink out of the tree, or a path through an earlier
# symlink member wrote onto the build host before any gate ran.
# Absolute symlink targets are normal rootfs content (device paths);
# they are rebased onto the extraction root when a later member
# traverses them, exactly as they resolve on the device.
python3 - "$ROOTFS" <<'PYEOF' || die "rootfs tarball failed pre-validation (see above)"
import posixpath, sys, tarfile
links = {}
def resolve(path, follow_final=True):
    parts, out, hops = path.split('/'), [], 0
    while parts:
        part = parts.pop(0)
        if part in ('', '.'):
            continue
        if part == '..':
            if not out:
                sys.exit('rootfs tar member escapes extraction root: ' + path)
            out.pop(); continue
        cand = '/'.join(out + [part])
        if cand in links and (parts or follow_final):
            hops += 1
            if hops > 40:
                sys.exit('rootfs tar symlink loop at: ' + cand)
            target = links[cand]
            if target.startswith('/'):
                out = []
            parts = target.split('/') + parts
        else:
            out.append(part)
    return '/'.join(out)
try:
    tf = tarfile.open(sys.argv[1], 'r:gz')
except Exception as e:
    sys.exit('rootfs tarball is not a readable .tar.gz: %s' % e)
seen = set()
for m in tf:
    name = m.name
    if name.startswith('/') or name.split('/')[0] == '..':
        sys.exit('rootfs tar member is absolute or escaping: ' + name)
    clean = posixpath.normpath(name)
    if clean in ('.', ''):
        continue
    if clean.startswith('../') or clean == '..':
        sys.exit('rootfs tar member escapes extraction root: ' + name)
    parent = posixpath.dirname(clean)
    if parent:
        resolve(parent)
    if clean in seen and not m.isdir():
        sys.exit('rootfs tar has a duplicate member: ' + clean)
    seen.add(clean)
    if m.issym():
        links[clean] = m.linkname
    elif m.islnk():
        if m.linkname.startswith('/'):
            sys.exit('rootfs tar hardlink target is absolute: ' + name)
        resolve(m.linkname)
    elif m.isdev() and not (clean == 'dev' or clean.startswith('dev/')):
        sys.exit('rootfs tar device/fifo member outside dev/: ' + name)
    elif not (m.isfile() or m.isdir()):
        sys.exit('rootfs tar member of unsupported type: ' + name)
PYEOF
# Overlay content hash for the rootfs marker (49): the marker bound
# only rev/flavour/version, so a rootfs built before an overlay edit
# (same mu300 rev) packaged as current. Hash the two trees that ship
# in the image, as build-rootfs.sh hashes them; keep the two copies
# of this algorithm in sync.
OVERLAY_SHA=$(python3 - "$MU300_TREE/openwrt/overlay" "$MU300_TREE/rootfs/overlay/opt/changxing60" <<'PYEOF'
import hashlib, os, sys
h = hashlib.sha256()
for label, root in zip(('openwrt/overlay', 'rootfs/overlay/opt/changxing60'), sys.argv[1:]):
    if not os.path.isdir(root):
        sys.exit('overlay tree missing: ' + root)
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(dirnames + filenames):
            path = os.path.join(dirpath, name)
            rel = label + '/' + os.path.relpath(path, root)
            if os.path.islink(path):
                h.update(rel.encode() + b'\0l\0' + os.readlink(path).encode() + b'\0')
            elif os.path.isdir(path):
                h.update(rel.encode() + b'\0d\0')
            elif os.path.isfile(path):
                h.update(rel.encode() + b'\0f' + (b'x' if os.access(path, os.X_OK) else b'-') + b'\0')
                h.update(hashlib.sha256(open(path, 'rb').read()).digest())
            else:
                sys.exit('overlay entry of unsupported type: ' + path)
print(h.hexdigest())
PYEOF
) || die "cannot hash overlay content under $MU300_TREE"
case "$OVERLAY_SHA" in *[!0-9a-f]*|'') die "bad overlay content hash: $OVERLAY_SHA";; esac
[ "${#OVERLAY_SHA}" -eq 64 ] || die "bad overlay content hash: $OVERLAY_SHA"

# --out must not swallow an input: cleanup under an --out that is (or
# contains, or sits inside) the mu300 tree or an input dir
# would delete package-named inputs before failing. Judged on canonical
# paths, still before the lock deletes anything.
python3 - "$OUT" "$MU300_TREE" "$DUMPS" "$MODULES" "$INSTALLER_BUNDLE" \
    "$KERNEL" "$ROOTFS" "$BUSYBOX" "$PROFILE" <<'PYEOF' || die "--out overlaps an input path (see above)"
import os, sys
out = os.path.realpath(sys.argv[1])
for raw in sys.argv[2:]:
    p = os.path.realpath(raw)
    if out == p or out.startswith(p + '/') or p.startswith(out + '/'):
        sys.exit('--out %s overlaps input %s' % (out, p))
PYEOF

# Cheap validation passed: now lock --out and delete the previous
# package (see lock_outdir above), so a failure from here on cannot
# leave a stale verified stamp or zip behind.
lock_outdir

WORK=$(mktemp -d)
ARCHIVE_TMP=
cleanup_package() {
    $SUDO rm -rf "$WORK"
    if [ -n "$ARCHIVE_TMP" ]; then rm -f "$ARCHIVE_TMP" "$OUTDIR"/.*.part.$$; fi
    return 0
}
# Signal traps must exit: a cleanup-only handler lets the script
# resume after SIGTERM/SIGINT and keep packaging (and finally stamp
# BUILD-RUN verified) for a run the caller believes is stopped.
trap cleanup_package EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
STAGE="$WORK/pkg"
mkdir -p "$STAGE/files" "$STAGE/scripts/installer" "$STAGE/scripts/tools"
echo "$PROG: building $PKGNAME"

# --- logdw (static arm64 helper the boot ramdisk needs) ---
if [ -z "$LOGDW" ]; then
    # Source/gcc/a provided logdw were all gated pre-lock above; only
    # the freshly compiled binary still needs its arch/static gate.
    LOGDW="$WORK/logdw"
    aarch64-linux-gnu-gcc -static -Os -s -Wall -o "$LOGDW" "$MU300_TREE/tools/logdw/logdw.c"
    chmod 755 "$LOGDW"
    check_arm64 "$LOGDW"; check_static "$LOGDW"
    grep -aq 'logdw' "$LOGDW" || die "compiled logdw carries no logdw identity string: $LOGDW"
fi

# --- rootfs: extract first (boot ramdisk takes its ucode set from here) ---
ROOT="$WORK/rootfs"
mkdir -p "$ROOT"
tar -xzf "$ROOTFS" -C "$ROOT"
# No SSH authorized_keys, host key or private .key may ship inside
# the ext4 image (dropbear is password + LAN-only, and a shipped host
# key clones one identity onto every device): apply-overlay.sh and
# build-rootfs.sh gate their
# trees, but the rootfs tarball is an input here, so re-check the
# extracted tree that actually goes into the image. The find rc is
# checked, not swallowed: an unwalkable subtree must fail, not pass.
keys=$(find "$ROOT" \( -name authorized_keys -o -name '*host_key*' -o -name '*.key' \) -print) || die "key scan of extracted rootfs failed"
[ -z "$keys" ] || die "authorized_keys/host key/private .key in rootfs (none may ship; host keys are per-device): $keys"
# Overlay marker: the rootfs tarball is an input here, and a vanilla or
# pre-overlay tarball would package cleanly into a release that boots
# without the changxing60 services. build-rootfs.sh gates the marker in
# the image it builds; re-check the extracted tree that actually ships.
{ [ -f "$ROOT/etc/changxing60/overlay-marker" ] && [ ! -L "$ROOT/etc/changxing60/overlay-marker" ] &&
  grep -qx "changxing60-overlay v1 $MU300_REV $FLAVOUR $WRT_VER $OVERLAY_SHA" "$ROOT/etc/changxing60/overlay-marker"; } 2>/dev/null ||
    die "rootfs overlay marker is not 'changxing60-overlay v1 $MU300_REV $FLAVOUR $WRT_VER $OVERLAY_SHA' (etc/changxing60/overlay-marker): not a changxing60 rootfs, or built from another mu300 revision/flavour/version/overlay content than the RELEASE.json stamp"
# Re-gate what actually ships in the image, not what build-rootfs.sh
# claimed: the tarball is an input here. The eight vendor firmware
# files with a zeroed pskey device_addr (leading whitespace counts,
# the ini parser reads indented lines too), the executable sysupgrade
# wrapper, and every ELF in the tree ARM64 -- a wrong-arch binary
# anywhere (a host-built tool, an x86_64 .so) passes existence checks
# and fails on the device. lib/firmware is exempt from the ELF scan:
# coprocessor blobs there are not executed by the CPU.
python3 - "$ROOT" "${VMAGIC#vermagic=}" <<'PYEOF'
import os, re, struct, sys
from pathlib import Path
root = Path(sys.argv[1])
def no_link_components(rel):
    p = root
    for part in Path(rel).parts:
        p = p / part
        if p.is_symlink():
            sys.exit('rootfs path component is a symlink: ' + str(p.relative_to(root)))
# Same eight as FW_FILES in openwrt/build-rootfs.sh (the definition
# there is the single source; keep this copy in sync with it).
fw = ('wcnmodem.bin gnssmodem.bin wifi_board_config.ini wifi_board_config_aa.ini '
      'wifi_board_config.xpe.ini wifi_board_config_aa.xpe.ini bt_configure_pskey.ini '
      'bt_configure_rf.ini').split()
for name in fw:
    no_link_components('lib/firmware/' + name)
    p = root / 'lib/firmware' / name
    if p.is_symlink() or not p.is_file() or p.stat().st_size == 0:
        sys.exit('rootfs firmware missing, empty or a symlink: lib/firmware/' + name)
pskey = (root / 'lib/firmware/bt_configure_pskey.ini').read_text(errors='replace')
addrs = [l for l in pskey.splitlines() if re.match(r'\s*device_addr\s*=', l)]
zero = r'\s*device_addr\s*=\s*(0x0+|0)(\s*,\s*(0x0+|0)){5}\s*$'
if len(addrs) != 1 or not re.fullmatch(zero, addrs[0]):
    sys.exit('rootfs bt_configure_pskey.ini device_addr is not exactly one all-zero line')
no_link_components('etc/changxing60/overlay-marker')
# e5 installer verify_preserved reads etc/e5/device-profile (run #83
# install died on its absence); e5 rootfs carries the profile name there.
no_link_components('etc/e5/device-profile')
prof = root / 'etc/e5/device-profile'
if prof.is_symlink() or not prof.is_file() or prof.read_text().strip() != 'changxing60':
    sys.exit('rootfs etc/e5/device-profile missing or not changxing60')
no_link_components('sbin/sysupgrade')
no_link_components('sbin/sysupgrade.openwrt')
wrap = root / 'sbin/sysupgrade'
if wrap.is_symlink() or not wrap.is_file() or not os.access(wrap, os.X_OK):
    sys.exit('rootfs sbin/sysupgrade wrapper missing or not executable')
if b'sysupgrade is disabled on the changxing60' not in wrap.read_bytes():
    sys.exit('rootfs sbin/sysupgrade is not the changxing60 wrapper')
if not os.access(root / 'sbin/sysupgrade.openwrt', os.X_OK):
    sys.exit('rootfs sbin/sysupgrade.openwrt missing or not executable')
for name in ('regulatory.db', 'regulatory.db.p7s'):
    no_link_components('lib/firmware/' + name)
    p = root / 'lib/firmware' / name
    if p.is_symlink() or not p.is_file() or p.stat().st_size == 0:
        sys.exit('rootfs regulatory database missing, empty or a symlink: lib/firmware/' + name)
bad, bad_interp, checked = [], [], 0
for dirpath, dirnames, filenames in os.walk(root):
    rel = Path(dirpath).relative_to(root)
    if rel.parts[:2] == ('lib', 'firmware'):
        dirnames[:] = []
        continue
    for name in filenames:
        p = Path(dirpath) / name
        if p.is_symlink():
            continue
        with p.open('rb') as fh:
            head = fh.read(20)
        if head[:4] != b'\x7fELF':
            continue
        checked += 1
        if len(head) < 20 or head[4] != 2 or head[5] != 1 or head[18:20] != b'\xb7\x00' or head[16:18] not in (b'\x01\x00', b'\x02\x00', b'\x03\x00'):
            bad.append(str(p.relative_to(root)))
            continue
        if p.suffix == '.ko' and head[16:18] != b'\x01\x00':
            bad.append(str(p.relative_to(root)) + ' (.ko not ET_REL)')
            continue
        # PT_INTERP whitelist over EVERY ELF in the tree (logdw,
        # cltest, overlay tools included), not just the named key
        # binaries: a glibc dynamic binary anywhere passes the arch
        # check and fails exec on the musl device.
        if head[16:18] == b'\x01\x00':
            continue
        data = p.read_bytes()
        try:
            phoff, = struct.unpack_from('<Q', data, 32)
            phentsize, phnum = struct.unpack_from('<HH', data, 54)
            for i in range(phnum):
                off = phoff + i * phentsize
                p_type, = struct.unpack_from('<I', data, off)
                if p_type == 3:
                    p_offset, = struct.unpack_from('<Q', data, off + 8)
                    p_filesz, = struct.unpack_from('<Q', data, off + 32)
                    interp = data[p_offset:p_offset + p_filesz].rstrip(b'\0').decode()
                    if interp not in ('/lib/ld-musl-aarch64.so.1', '/system/bin/linker64'):
                        bad_interp.append(str(p.relative_to(root)) + ' (' + interp + ')')
        except Exception:
            bad.append(str(p.relative_to(root)) + ' (unparseable program headers)')
kos = sorted((root / 'lib/modules').rglob('*.ko'))
if any(p.is_symlink() for p in kos):
    sys.exit('rootfs lib/modules contains a symlinked .ko')
# Exactly lib/modules/<release>/<name>.ko: a deeper (or shallower) .ko
# escaped the one-layer glob this replaced, and kmodloader never sees
# it -- or sees a set the vermagic gate below never checked.
for p in kos:
    if len(p.relative_to(root / 'lib/modules').parts) != 2:
        sys.exit('rootfs .ko not directly under lib/modules/<release>/: ' +
                 str(p.relative_to(root)))
if not kos:
    sys.exit('rootfs has no lib/modules/*/*.ko modules')
if bad:
    sys.exit('rootfs ELF files that are not ARM64: ' + ', '.join(bad[:10]))
if bad_interp:
    sys.exit('rootfs ELF files with a non-musl/bionic interpreter: ' + ', '.join(bad_interp[:10]))
# Whole vermagic per module directory (vendor and mainline sets):
# one string per directory, and its release token names the directory.
by_dir = {}
for p in kos:
    found = set(re.findall(rb'vermagic=([ -~]+)', p.read_bytes()))
    if len(found) != 1:
        sys.exit('rootfs module without exactly one vermagic: ' + str(p.relative_to(root)))
    by_dir.setdefault(p.parent.name, set()).update(found)
for dirname, magics in by_dir.items():
    if len(magics) != 1:
        sys.exit('rootfs lib/modules/%s mixes vermagic strings: %s' % (dirname, magics))
    if next(iter(magics)).split()[0].decode() != dirname:
        sys.exit('rootfs lib/modules/%s vermagic release does not name the directory' % dirname)
# Cross-check against --modules (the boot set): per-directory
# consistency alone let a rootfs whose vendor modules were built with
# different config flags (same release, different whole vermagic)
# package beside this kernel -- insmod then rejects every module.
# Exactly the vendor directory must carry the boot set whole string;
# a second directory sharing its release token is the same trap.
want = sys.argv[2].encode()
vendor = [d for d, magics in by_dir.items() if want in magics]
if len(vendor) != 1:
    sys.exit('rootfs has no lib/modules directory with the --modules vermagic %r (got %s)'
             % (sys.argv[2], {d: sorted(m) for d, m in by_dir.items()}))
release = want.split()[0].decode()
if vendor[0] != release:
    sys.exit('rootfs vendor modules under lib/modules/%s, vermagic release is %s'
             % (vendor[0], release))
print('rootfs gates: firmware 8/8, pskey zeroed, sysupgrade wrapper, %d ELF files ARM64' % checked)
PYEOF
# usr/bin too: the flock rm/cp below writes through a symlinked
# usr/bin onto the build host.
[ ! -L "$ROOT/usr" ] && [ ! -L "$ROOT/usr/libexec" ] && [ ! -L "$ROOT/usr/bin" ] || die "rootfs usr/libexec or usr/bin is a symlink"
mkdir -p "$ROOT/usr/libexec"
rm -f "$ROOT/usr/libexec/e5-ufs-id"
cp "$INSTALLER_BUNDLE/e5-ufs-id" "$ROOT/usr/libexec/e5-ufs-id"
chmod 755 "$ROOT/usr/libexec/e5-ufs-id"
# flock may ship as util-linux-flock (ALTERNATIVES) with /usr/bin/flock a
# dangling absolute-target symlink in the extracted rootfs; normalize to a
# real file now so both the ext4 image and install-lock-tools.tar get a
# working flock (cp refuses to write through a dangling symlink: rm first).
if [ ! -f "$ROOT/usr/bin/flock" ] && [ -f "$ROOT/usr/bin/util-linux-flock" ]; then
    rm -f "$ROOT/usr/bin/flock"
    cp "$ROOT/usr/bin/util-linux-flock" "$ROOT/usr/bin/flock"
fi

# --- boot.img (5.4 kernel + modules + ramdisk) ---
# Offline-update panel page: display .ko set from the extracted rootfs
# (same vermagic-gated modules the rootfs ships) + the part-screen painter
# compiled like logdw. Missing pieces only lose the panel page, never the
# package: the update then runs blind as before.
# Pin the one vendor module directory the vermagic gate above proved
# (release token of $VMAGIC): a lib/modules/* glob with a second kernel
# directory present copies both sets into one dir, last writer wins, and
# the panel set can silently be the wrong kernel's.
KREL=${VMAGIC#vermagic=}; KREL=${KREL%% *}
DISPLAY_MODDIR="$ROOT/lib/modules/$KREL"
DISPLAY_OK=
for ko in unisoc-iommu zte_lcdbl_vsp_vsn sprd-vpu-pd pwm-sprd sprd-drm; do
    [ -f "$DISPLAY_MODDIR/$ko.ko" ] || break
    [ "$ko" = sprd-drm ] && DISPLAY_OK=1
done
# Compile/check failures degrade to the blind update too, never abort the
# package (set -eu): the check_* helpers die(), so run them in a subshell
# whose exit only fails this if. cp/mkdir failures land here as well.
if [ -n "$DISPLAY_OK" ] && command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 &&
   [ -s "$MU300_TREE/boot/part-screen.c" ] &&
   mkdir -p "$WORK/display-modules" &&
   cp "$DISPLAY_MODDIR/unisoc-iommu.ko" "$DISPLAY_MODDIR/zte_lcdbl_vsp_vsn.ko" \
      "$DISPLAY_MODDIR/sprd-vpu-pd.ko" "$DISPLAY_MODDIR/pwm-sprd.ko" \
      "$DISPLAY_MODDIR/sprd-drm.ko" "$WORK/display-modules/" &&
   aarch64-linux-gnu-gcc -static -Os -s -Wall -o "$WORK/part-screen" \
       "$MU300_TREE/boot/part-screen.c" &&
   chmod 755 "$WORK/part-screen" &&
   ( check_arm64 "$WORK/part-screen"; check_static "$WORK/part-screen" ); then
    echo "$PROG: offline-update panel page embedded"
else
    DISPLAY_OK=
    echo "$PROG: WARNING no display module set/painter; offline update will run blind" >&2
fi
# Quoted positional args, not an unquoted $DISPLAY_ARGS string: a $WORK
# path with spaces must not split into bogus build-boot-image arguments.
set --
[ -z "$DISPLAY_OK" ] || set -- --display-modules "$WORK/display-modules" \
    --part-screen "$WORK/part-screen"
python3 "$BOOT_BUILD" "$@" \
    --stock-boot "$DUMPS/boot_a.img" --misc-head "$DUMPS/misc-head.bin" \
    --kernel "$KERNEL" --modules "$MODULES" \
    --module-order "$MU300_TREE/boot/module-order.txt" \
    --init "$MU300_TREE/boot/init" \
    --busybox "$BUSYBOX" --logdw "$LOGDW" \
    --ueventd-perms "$MU300_TREE/android-vendor/ueventd-perms.sh" \
    --rootfs-tree "$ROOT" --ufs-helper "$INSTALLER_BUNDLE/e5-ufs-id" \
    --out "$STAGE/files/boot.img"
# build-boot-image.py also writes boot.misc-slot-b-trial.bin + boot.json
# next to the output; the installer expects boot-misc-slot-b.bin.
mv "$STAGE/files/boot.misc-slot-b-trial.bin" "$STAGE/files/boot-misc-slot-b.bin"
need_file "$STAGE/files/boot.json"
# The boot.json must describe this boot.img (the installer checks it).
python3 - "$STAGE/files/boot.json" "$STAGE/files/boot.img" <<'PYEOF'
import hashlib, json, sys
bj = json.load(open(sys.argv[1]))
h = hashlib.sha256(open(sys.argv[2], 'rb').read()).hexdigest()
if bj.get('sha256') != h:
    sys.exit('boot.json sha256 does not match boot.img')
PYEOF

# --- rootfs ext4 image ---
# The rootfs must be owned by root inside the image; chown it now.
$SUDO chown -R 0:0 "$ROOT"
# File times at $EPOCH, like the zip/tar entries below: extraction
# preserved the tarball builder's clock, so inode times in the image
# (and every archive entry) changed on each rebuild. The ext4
# superblock mkfs time is mke2fs's own and still varies.
$SUDO find "$ROOT" -exec touch -h -d "@$EPOCH" {} +
# Pin the feature set instead of inheriting host defaults: newer
# e2fsprogs defaults (orphan_file, metadata_csum_seed) are unknown to
# the vendor 5.4 kernel and make the image unmountable on device.
$SUDO mke2fs -q -t ext4 -L changxing60 -m 1 \
    -O has_journal,ext_attr,resize_inode,dir_index,filetype,extent,64bit,flex_bg,sparse_super,large_file,huge_file,dir_nlink,extra_isize,metadata_csum \
    -d "$ROOT" "$WORK/openwrt.ext4" "$ROOTFS_SIZE"
# Feature gate: mke2fs defaults drift with the host e2fsprogs version,
# and a feature the vendor 5.4 kernel does not know (orphan_file,
# metadata_csum_seed on newer hosts) makes the image unmountable on
# the device while e2fsck on the host stays green. Allowlist the
# features 5.4 mounts; anything else fails here, naming the feature.
features=$($SUDO dumpe2fs -h "$WORK/openwrt.ext4" 2>/dev/null | sed -n 's/^Filesystem features:[[:space:]]*//p') ||
    die "dumpe2fs failed on the ext4 image"
[ -n "$features" ] || die "dumpe2fs reported no filesystem features for the ext4 image"
for feat in $features; do
    case "$feat" in
        has_journal|ext_attr|resize_inode|dir_index|filetype|needs_recovery|extent|64bit|flex_bg|sparse_super|large_file|huge_file|dir_nlink|extra_isize|metadata_csum) ;;
        *) die "ext4 feature $feat is not in the vendor 5.4 allowlist (host mke2fs defaults drifted): $features" ;;
    esac
done
echo "$PROG: ext4 features: $features"
$SUDO e2fsck -fn "$WORK/openwrt.ext4" >/dev/null
gzip -n -1 -c "$WORK/openwrt.ext4" > "$STAGE/files/openwrt.ext4.gz"
rm -f "$WORK/openwrt.ext4"

# --- ext4-tools.tar (e2fsck + resize2fs + musl loader + deps, from rootfs) ---
# Same contents as e5's prepare-ext4-tools.py: the two tools, their loader
# and every NEEDED shared lib (resolved with readelf), plus
# ext4-geometry.sh, a manifest.json and a SHA256SUMS.
# copy_closure DEST SEED...: copy each seed plus its NEEDED-library closure
# from $ROOT into DEST. Files already copied by an earlier call (tracked in
# $seen) are skipped, so a second addon tar ships only what the first lacks.
seen=""
# resolve_in_root NAME: print NAME with every symlink component resolved
# INSIDE $ROOT (an absolute target is rebased onto $ROOT, the way it will
# resolve on the device). Plain [ -f ]/cp follow an absolute symlink to
# the build host, so a rootfs entry pointing at /usr/lib/... shipped the
# host file. A .. at the root stays at the root, exactly as the kernel
# resolves it on the device: a root-level link to ../lib/libc.so is a
# legitimate chain to /lib/libc.so, not an escape.
resolve_in_root() {
    python3 - "$ROOT" "$1" <<'PYEOF'
import os, sys
root, name = sys.argv[1], sys.argv[2]
parts, resolved, hops = name.split('/'), [], 0
while parts:
    part = parts.pop(0)
    if part in ('', '.'):
        continue
    if part == '..':
        if resolved:
            resolved.pop()
        continue
    cand = '/'.join(resolved + [part])
    path = os.path.join(root, cand)
    if os.path.islink(path):
        hops += 1
        if hops > 40:
            sys.exit('symlink loop in rootfs: ' + name)
        target = os.readlink(path)
        if os.path.isabs(target):
            resolved = []
        parts = target.split('/') + parts
    else:
        resolved.append(part)
print('/'.join(resolved))
PYEOF
}
copy_closure() {
    dest=$1; shift
    pending="$*"
    while [ -n "$pending" ]; do
        set -- $pending; pending=""
        for name in "$@"; do
            case " $seen " in *" $name "*) continue;; esac
            seen="$seen $name"
            resolved=$(resolve_in_root "$name") || die "copy_closure: $name does not resolve inside rootfs"
            src="$ROOT/$resolved"
            [ -f "$src" ] && [ ! -L "$src" ] || die "copy_closure: $name not in rootfs"
            # Must be an ARM64 ELF (musl), or the on-device tools cannot run:
            # ELF64 little-endian magic plus e_machine EM_AARCH64 (b7 00 at
            # offset 18); magic alone would pass an x86_64 ELF64 binary.
            head -c 20 "$src" | od -An -tx1 | tr -d ' \n' | \
                grep -qE '^7f454c460201[0-9a-f]{24}b700$' || \
                die "copy_closure: $name is not an ARM64 ELF"
            mkdir -p "$dest/$(dirname "$name")"
            cp "$src" "$dest/$name"; chmod 755 "$dest/$name"
            # Every NEEDED must resolve inside the rootfs: an unresolved
            # library used to be skipped silently and the addon tar shipped
            # a tool that cannot start on the device. readelf failing is
            # likewise fatal, not an empty dependency list.
            dyn=$(readelf -d "$src") || die "copy_closure: readelf failed on $name"
            # DT_RPATH/DT_RUNPATH dirs are searched before lib/ and
            # usr/lib/: a tool carrying its libs in a private dir
            # (usr/lib/e2fsprogs) otherwise resolved the wrong copy
            # or none. $ORIGIN is relative to the binary in the rootfs.
            rpaths=$(printf '%s\n' "$dyn" | sed -n 's/.*(RPATH).*\[\(.*\)\]/\1/p; s/.*(RUNPATH).*\[\(.*\)\]/\1/p' | tr ':' ' ')
            for lib in $(printf '%s\n' "$dyn" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'); do
                # A NEEDED name is a bare soname; a / (or space/glob
                # char, which the pending word-split would mangle)
                # would resolve outside lib/ and usr/lib/.
                case "$lib" in ''|*[!A-Za-z0-9._+-]*)
                    die "copy_closure: $name has a bad NEEDED library name: $lib" ;;
                esac
                found=
                for d in $rpaths lib usr/lib; do
                    case "$d" in
                        '$ORIGIN'*) d=$(dirname "$name")${d#\$ORIGIN} ;;
                        /*) d=${d#/} ;;
                    esac
                    case "$d" in ''|..|../*|*/..|*/../*|*[[:space:]]*|*[*?]*|*'['*) continue ;;
                    esac
                    if [ -f "$ROOT/$d/$lib" ]; then pending="$pending $d/$lib"; found=1; break; fi
                done
                [ -n "$found" ] || die "copy_closure: $name needs $lib, not in rootfs RPATH, lib/ or usr/lib/"
            done
            # PT_INTERP is not a NEEDED entry, so the closure above never
            # sees the program loader: a tool linked against a loader the
            # rootfs does not carry (a glibc ld-linux in a musl image)
            # shipped and then could not start. Resolve the interpreter
            # inside the rootfs and queue it like a library, so the tar
            # carries the loader the binary actually names. Shared
            # libraries have no PT_INTERP and skip this.
            prog=$(readelf -l "$src") || die "copy_closure: readelf -l failed on $name"
            interp=$(printf '%s\n' "$prog" | sed -n 's/.*Requesting program interpreter: \(.*\)\]/\1/p')
            if [ -n "$interp" ]; then
                case "$interp" in
                    /*) ;;
                    *) die "copy_closure: $name has a non-absolute PT_INTERP: $interp" ;;
                esac
                rel=${interp#/}
                case "$rel" in
                    ''|..|../*|*/..|*/../*|*[[:space:]]*|*[*?]*|*'['*)
                        die "copy_closure: $name has a bad PT_INTERP: $interp" ;;
                esac
                resolved_interp=$(resolve_in_root "$rel") || \
                    die "copy_closure: $name PT_INTERP $interp does not resolve inside rootfs"
                [ -f "$ROOT/$resolved_interp" ] && [ ! -L "$ROOT/$resolved_interp" ] || \
                    die "copy_closure: $name PT_INTERP $interp not in rootfs"
                pending="$pending $rel"
            fi
        done
    done
}
EXT="$WORK/ext4-tools"
mkdir -p "$EXT"
copy_closure "$EXT" usr/sbin/e2fsck usr/sbin/resize2fs lib/ld-musl-aarch64.so.1
cp "$INSTALLER_BUNDLE/ext4-geometry.sh" "$EXT/ext4-geometry.sh"
chmod 755 "$EXT/ext4-geometry.sh"
# manifest.json + SHA256SUMS inside the tar (same format as e5's builder).
python3 - "$EXT" <<'PYEOF'
import hashlib, json, sys
from pathlib import Path
stage = Path(sys.argv[1])
hashes = {}
for p in sorted(stage.rglob('*')):
    if p.is_file():
        hashes[p.relative_to(stage).as_posix()] = hashlib.sha256(p.read_bytes()).hexdigest()
(stage / 'manifest.json').write_text(json.dumps({'sha256': hashes}, indent=2) + '\n')
(stage / 'SHA256SUMS').write_text(''.join(v + '  ' + k + '\n' for k, v in sorted(hashes.items())))
PYEOF
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$EPOCH" -cf "$STAGE/files/ext4-tools.tar" -C "$EXT" .
# part-update runs these via the musl loader from the extracted tar; a
# layout change here must fail the build, not the on-device update.
for need in ./lib/ld-musl-aarch64.so.1 ./usr/sbin/e2fsck ./usr/sbin/resize2fs; do
    tar -tf "$STAGE/files/ext4-tools.tar" | grep -qx "$need" ||
        die "ext4-tools.tar missing $need (part-update loader path)"
done

# --- install-lock-tools.tar (flock addon, same format as e5's lock_addon) ---
# part-write.sh extracts this over the ext4-tools stage and verifies
# INSTALL-LOCK-SHA256SUMS; only files not already in ext4-tools.tar ship.
LOCK="$WORK/install-lock-tools"
mkdir -p "$LOCK"
copy_closure "$LOCK" usr/bin/flock
[ -f "$LOCK/usr/bin/flock" ] || die "install-lock-tools: flock missing from addon"
python3 - "$LOCK" <<'PYEOF2'
import hashlib, sys
from pathlib import Path
stage = Path(sys.argv[1])
hashes = {p.relative_to(stage).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
          for p in sorted(stage.rglob('*')) if p.is_file()}
(stage / 'INSTALL-LOCK-SHA256SUMS').write_text(
    ''.join(v + '  ' + k + '\n' for k, v in sorted(hashes.items())))
PYEOF2
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$EPOCH" -cf "$STAGE/files/install-lock-tools.tar" -C "$LOCK" .

# --- installer bundle files (copied verbatim, never edited) ---
cp "$INSTALLER_BUNDLE/flash.py" "$STAGE/OpenWrt-Installer.py"
chmod 755 "$STAGE/OpenWrt-Installer.py"
# scripts/ helpers are chmodded like files/ ones: cp preserves the
# bundle mode, and a helper the installer executes by path must not
# ship 644 because its source checkout stored it that way. The staging
# exec gate below checks every one of these by name.
for f in boot-slots.py part-two-stage.py storage-api.py boot-control.py \
    storage-lib.sh boot-args.sh gpt-api.py; do
    cp "$INSTALLER_BUNDLE/$f" "$STAGE/scripts/installer/$f"
    chmod 755 "$STAGE/scripts/installer/$f"
done
cp "$INSTALLER_BUNDLE/e5-update.py" "$STAGE/scripts/tools/e5-update.py"
chmod 755 "$STAGE/scripts/tools/e5-update.py"
for f in collect-device-files.sh part-write.sh userdata-image.sh android-loop.sh \
    android-bootchain.sh nv-persistence.py android-tf.sh storage.sh \
    device-flash-boot.sh device-install-image.sh device-stage-part-update.sh e5-gpt \
    e5-ufs-id; do
    cp "$INSTALLER_BUNDLE/$f" "$STAGE/files/$f"; chmod 755 "$STAGE/files/$f"
done
# Host adb for the GUI backend (transport.py looks in tools/, then PATH;
# a package without it dies with 'ADB is missing from tools' on any host
# with no adb installed). Pinned platform-tools, staged by CI.
mkdir -p "$STAGE/tools/macos"
cp "$INSTALLER_BUNDLE/adb.exe" "$STAGE/tools/adb.exe"
cp "$INSTALLER_BUNDLE/AdbWinApi.dll" "$STAGE/tools/AdbWinApi.dll"
cp "$INSTALLER_BUNDLE/AdbWinUsbApi.dll" "$STAGE/tools/AdbWinUsbApi.dll"
cp "$INSTALLER_BUNDLE/adb-macos" "$STAGE/tools/macos/adb"
cp "$INSTALLER_BUNDLE/adb-linux" "$STAGE/tools/adb"
chmod 755 "$STAGE/tools/adb.exe" "$STAGE/tools/macos/adb" "$STAGE/tools/adb"
cp "$INSTALLER_BUNDLE/sprd-bt-config.py" "$STAGE/scripts/tools/sprd-bt-config.py"
chmod 755 "$STAGE/scripts/tools/sprd-bt-config.py"

# --- device files ---
cp "$BUSYBOX" "$STAGE/files/busybox"; chmod 755 "$STAGE/files/busybox"
# kernel.config / modules.in-tree are copied when the kernel job provides
# them (next to the Image); the installer does not require them.
for f in kernel.config modules.in-tree; do
    for d in "$(dirname "$KERNEL")" "$MODULES"; do
        if [ -f "$d/$f" ]; then cp "$d/$f" "$STAGE/files/$f"; break; fi
    done
done
# device-profile.json: the normalised profile validated and captured
# before the output lock (see PROFILE_JSON above). The full hardware
# fingerprint profile lives in the overlay, not in the package.
printf '%s\n' "$PROFILE_JSON" > "$STAGE/files/device-profile.json"

# --- RELEASE.json + BUILD.json + VERSION ---
python3 - "$STAGE/files" "$VERSION" "$MU300_REV" "$EPOCH" "$E5_REV" "$WRT_VER" "$KERNEL_VER" "$FLAVOUR" \
    "$OVERLAY_SHA" "$KERNEL" "$ROOTFS" "$BUSYBOX" "$LOGDW" "$PROFILE" \
    "$DUMPS/boot_a.img" "$DUMPS/misc-head.bin" "$MU300_TREE/boot/module-order.txt" \
    "$MODULES" "$INSTALLER_BUNDLE" <<'PYEOF'
import hashlib, json, sys
from pathlib import Path
files, version, rev, epoch = Path(sys.argv[1]), sys.argv[2], sys.argv[3], int(sys.argv[4])
e5_rev, wrt_ver, kernel_ver = sys.argv[5], sys.argv[6], sys.argv[7]
overlay_sha = sys.argv[9]
flavour = sys.argv[8]
def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()
def aggregate(root, pattern):
    h = hashlib.sha256()
    for p in sorted(Path(root).glob(pattern)):
        if p.is_file():
            h.update(p.name.encode() + b'\0' + hashlib.sha256(p.read_bytes()).digest())
    return h.hexdigest()
# Version stamps bind the inputs, not just the version string: the
# same --version rebuilt from a different kernel/rootfs/bundle used
# to stamp identically. Every payload input is hashed here.
inputs = {
    'kernel_sha256': sha(sys.argv[10]),
    'rootfs_sha256': sha(sys.argv[11]),
    'busybox_sha256': sha(sys.argv[12]),
    'logdw_sha256': sha(sys.argv[13]),
    'profile_sha256': sha(sys.argv[14]),
    'stock_boot_sha256': sha(sys.argv[15]),
    'misc_head_sha256': sha(sys.argv[16]),
    'module_order_sha256': sha(sys.argv[17]),
    'modules_sha256': aggregate(sys.argv[18], '*.ko'),
    'installer_bundle_sha256': aggregate(sys.argv[19], '*'),
    'overlay_sha256': overlay_sha,
}
boot = json.loads((files / 'boot.json').read_text())
release = {
    'profile': 'changxing60',
    'image_version': version,
    'flavour': flavour,
    'openwrt': wrt_ver,
    'kernel': kernel_ver,
    'kernel_release': kernel_ver,
    'mu300_rev': rev,
    'e5_rev': e5_rev,
    'build_epoch': epoch,
    'package_name': 'changxing60-' + version,
    'inputs': inputs,
}
(files / 'RELEASE.json').write_text(json.dumps(release, indent=2) + '\n')
(files / 'VERSION').write_text('changxing60-' + version + '\n')
info = dict(release, boot_sha256=boot.get('sha256'),
            build_type='changxing60 overlay package; %s vendor kernel + %s %s rootfs' % (kernel_ver, flavour, wrt_ver))
(files / 'BUILD.json').write_text(json.dumps(info, indent=2) + '\n')
PYEOF

# --- staging content gate: no symlinks in the package stage ---
# Everything staged above is copied content; a symlink here means a copy
# silently became a link (dangling on the device, or pointing at a host
# path), and zip would store the link instead of the payload.
links=$(find "$STAGE" -type l) || die "symlink scan of package staging failed"
[ -z "$links" ] || die "symlinks in package staging: $links"
# Everything the installer executes by path must keep its exec bit through
# staging; a 644 copy fails only on the device, mid-install. scripts/ is
# listed by name, not globbed: an unmatched glob would check a literal
# pattern, and a helper dropped from the copy list above must fail here.
for f in "$STAGE/OpenWrt-Installer.py" "$STAGE/files/busybox" \
    "$STAGE/files/e5-ufs-id" "$STAGE/files/nv-persistence.py" \
    "$STAGE"/files/*.sh \
    "$STAGE/scripts/installer/boot-slots.py" \
    "$STAGE/scripts/installer/part-two-stage.py" \
    "$STAGE/scripts/installer/storage-api.py" \
    "$STAGE/scripts/installer/boot-control.py" \
    "$STAGE/scripts/installer/storage-lib.sh" \
    "$STAGE/scripts/installer/boot-args.sh" \
    "$STAGE/scripts/installer/gpt-api.py" \
    "$STAGE/scripts/tools/e5-update.py" \
    "$STAGE/scripts/tools/sprd-bt-config.py" \
    "$STAGE/tools/adb.exe" "$STAGE/tools/macos/adb" "$STAGE/tools/adb"; do
    [ -f "$f" ] && [ -x "$f" ] || die "not an executable file in package staging: $f"
done

# --- SHA256SUMS: package-root-relative paths, every file except itself ---
# openwrt-tools' inspect_package and flash.py's check_package both resolve
# entries against the package root (files/boot.img, scripts/..., ...).
python3 - "$STAGE" <<'PYEOF'
import hashlib, sys
from pathlib import Path
stage = Path(sys.argv[1])
lines = []
for p in sorted(stage.rglob('*')):
    if p.is_file() and p != stage / 'files/SHA256SUMS':
        lines.append(hashlib.sha256(p.read_bytes()).hexdigest() + '  ' +
                     p.relative_to(stage).as_posix())
(stage / 'files/SHA256SUMS').write_text('\n'.join(lines) + '\n')
PYEOF

# --- zip + sidecars ---
# Zip to a temporary name in the output directory (same filesystem, so
# the final mv is atomic), validate that file, and only then move it
# into place: a zip that fails validation, or a run killed mid-zip, must
# not leave a corrupt archive at the release path where a later upload
# step would pick it up as the finished package.
mkdir -p "$OUTDIR"
ARCHIVE="$(cd "$OUTDIR" && pwd)/$PKGNAME.zip"
ARCHIVE_TMP="$(cd "$OUTDIR" && pwd)/.$PKGNAME.zip.part.$$"
rm -f "$ARCHIVE_TMP"
# Reproducible zip: every entry stamped at $EPOCH, entries in sorted
# order, no host extra attributes (-X). Stage names are packager-made
# (no newlines), so the sorted list is one name per line.
find "$STAGE" -exec touch -d "@$EPOCH" {} +
(cd "$STAGE" && find . -mindepth 1 -print | sed 's|^\./||' | LC_ALL=C sort | zip -q -X -@ "$ARCHIVE_TMP")
[ -f "$ARCHIVE_TMP" ] || die "zip failed: $ARCHIVE_TMP"

# --- validate the zip the way openwrt-tools' inspect_package does ---
# (e5 layout: files/device-profile.json, files/SHA256SUMS, the three
# payloads, OpenWrt-Installer.py, and RELEASE.json image_version.)
python3 - "$ARCHIVE_TMP" "$VERSION" "$PKGNAME" "$MU300_REV" "$E5_REV" "$WRT_VER" "$KERNEL_VER" "$EPOCH" "$OVERLAY_SHA" "$FLAVOUR" <<'PYEOF'
import hashlib, json, re, sys, zipfile
archive = sys.argv[1]
with zipfile.ZipFile(archive) as z:
    names = z.namelist()
    infos = {i.filename: i for i in z.infolist()}
    assert z.testzip() is None, 'zip CRC failure'
    assert len(names) == len(set(names)), 'duplicate zip entries'
    for req in ('files/device-profile.json', 'files/SHA256SUMS',
                'files/boot.img', 'files/openwrt.ext4.gz',
                'files/ext4-tools.tar', 'files/install-lock-tools.tar',
                'files/e5-ufs-id', 'files/android-bootchain.sh',
                'files/device-install-image.sh', 'files/device-stage-part-update.sh',
                'files/e5-gpt',
                'files/nv-persistence.py', 'OpenWrt-Installer.py',
                'tools/adb.exe', 'tools/AdbWinApi.dll', 'tools/AdbWinUsbApi.dll',
                'tools/macos/adb', 'tools/adb'):
        assert req in names, 'missing in zip: ' + req
    sums = {}
    for line in z.read('files/SHA256SUMS').decode().splitlines():
        # Exact "<64 hex>  <relative path>": a loose split accepted a
        # short digest, a duplicate name silently overwriting the
        # first, and absolute or parent-escaping paths.
        m = re.fullmatch(r'([0-9a-f]{64})  (\S+)', line)
        assert m, 'bad SHA256SUMS line: ' + line
        digest, name = m.groups()
        assert not name.startswith('/') and '..' not in name.split('/'), \
            'bad SHA256SUMS path: ' + name
        assert name not in sums, 'duplicate SHA256SUMS entry: ' + name
        sums[name] = digest
    for name, digest in sums.items():
        assert name in names, 'SHA256SUMS entry not in zip: ' + name
        assert hashlib.sha256(z.read(name)).hexdigest() == digest, 'SHA256SUMS mismatch: ' + name
    for name in names:
        if not name.endswith('/'):
            assert name == 'files/SHA256SUMS' or name in sums, 'file not in SHA256SUMS: ' + name
    prof = json.loads(z.read('files/device-profile.json'))
    assert re.fullmatch(r'[A-Za-z0-9_-]+', prof['profile']), 'bad profile'
    assert prof['profile'] == 'changxing60', 'profile is not changxing60'
    assert isinstance(prof['android_models'], list) and prof['android_models'], 'no android_models'
    # Exec bits survive the zip: staging gated them, but a zip written
    # without unix modes (or a mode-stripping repack) ships helpers the
    # installer cannot execute by path. Payloads must be non-empty.
    for name in names:
        if name.endswith('/'):
            continue
        assert infos[name].file_size > 0, 'empty file in zip: ' + name
        if (name == 'OpenWrt-Installer.py' or name.startswith('scripts/')
                or name in ('tools/adb.exe', 'tools/macos/adb', 'tools/adb')
                or name in ('files/busybox', 'files/e5-ufs-id')
                or (name.startswith('files/') and name.endswith(('.sh', '.py')))):
            mode = infos[name].external_attr >> 16
            assert mode & 0o111, 'not executable in zip: %s (mode %o)' % (name, mode)
    rel = json.loads(z.read('files/RELEASE.json'))
    # Sidecar/zip filenames carry $VERSION; the stamps inside must be
    # that same version, not merely non-empty. Every RELEASE field is
    # checked against this run, not just present.
    assert rel['image_version'] == sys.argv[2], 'RELEASE.json image_version != package version'
    assert rel['package_name'] == sys.argv[3], 'RELEASE.json package_name != zip filename stem'
    assert rel['profile'] == 'changxing60', 'RELEASE.json profile is not changxing60'
    assert rel['flavour'] == sys.argv[10], 'RELEASE.json flavour != MU300_FLAVOUR'
    assert rel['mu300_rev'] == sys.argv[4], 'RELEASE.json mu300_rev != pinned rev'
    assert rel['e5_rev'] == sys.argv[5], 'RELEASE.json e5_rev != e5-rev.txt'
    assert rel['openwrt'] == sys.argv[6], 'RELEASE.json openwrt != rootfs version'
    assert rel['kernel'] == sys.argv[7] and rel['kernel_release'] == sys.argv[7], \
        'RELEASE.json kernel/kernel_release != kernel version'
    assert rel['build_epoch'] == int(sys.argv[8]), 'RELEASE.json build_epoch != build epoch'
    inputs = rel.get('inputs') or {}
    for key in ('kernel_sha256', 'rootfs_sha256', 'busybox_sha256', 'logdw_sha256',
                'profile_sha256', 'stock_boot_sha256', 'misc_head_sha256',
                'module_order_sha256', 'modules_sha256', 'installer_bundle_sha256',
                'overlay_sha256'):
        assert re.fullmatch(r'[0-9a-f]{64}', inputs.get(key, '')), \
            'RELEASE.json inputs.' + key + ' is not a sha256'
    assert inputs['overlay_sha256'] == sys.argv[9], 'RELEASE.json overlay hash != overlay content'
    assert z.read('files/VERSION').decode() == sys.argv[3] + '\n', 'VERSION != package name'
    build = json.loads(z.read('files/BUILD.json'))
    assert build['image_version'] == sys.argv[2], 'BUILD.json image_version != sidecar filename version'
    assert build.get('inputs') == inputs, 'BUILD.json inputs != RELEASE.json inputs'
print('package validated:', archive)
PYEOF
unzip -l "$ARCHIVE_TMP"
mv "$ARCHIVE_TMP" "$ARCHIVE"
# Sidecars land via .part.$$ + mv like the zip: a killed run must not
# leave a truncated .sha256/.json beside a good zip.
(cd "$OUTDIR" && sha256sum "$PKGNAME.zip" > ".$PKGNAME.zip.sha256.part.$$" \
    && mv ".$PKGNAME.zip.sha256.part.$$" "$PKGNAME.zip.sha256")
# Residual scan: no stale .part from another run may sit beside the
# sidecars (lock_outdir dropped them; anything new is not ours).
stale=$(find "$OUTDIR" -maxdepth 1 -name '.*.part.*' ! -name ".$PKGNAME.zip.part.$$") || die "residual .part scan failed in $OUTDIR"
[ -z "$stale" ] || die "residual .part files in $OUTDIR: $stale"
cp "$STAGE/files/BUILD.json" "$OUTDIR/.$PKGNAME.json.part.$$"
mv "$OUTDIR/.$PKGNAME.json.part.$$" "$OUTDIR/$PKGNAME.json"
# BUILD-RUN.json claims state=verified, so it is written last: only
# after the validation above passed and nothing after it can fail the
# run and leave a verified stamp on an unfinished package.
python3 - "$OUTDIR" "$PKGNAME" "$VERSION" "$MU300_REV" "$EPOCH" "$$" <<'PYEOF'
import hashlib, json, sys
from pathlib import Path
out, name, version, rev, epoch = Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
part = out / ('.BUILD-RUN.json.part.' + sys.argv[6])
z = out / (name + '.zip')
part.write_text(json.dumps({
    'state': 'verified', 'profile': 'changxing60', 'version': version,
    'mu300_rev': rev, 'build_epoch': epoch,
    'assets': [{'profile': 'changxing60', 'file': z.name,
                'bytes': z.stat().st_size,
                'sha256': hashlib.sha256(z.read_bytes()).hexdigest()}],
}, indent=2) + '\n')
part.replace(out / 'BUILD-RUN.json')
PYEOF
echo "$PROG: wrote $ARCHIVE"
