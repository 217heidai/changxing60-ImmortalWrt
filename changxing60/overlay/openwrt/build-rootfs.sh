#!/bin/sh
# Build the changxing60 ImmortalWrt (or OpenWrt) rootfs tarball (runs on the host; needs Docker with arm64 support).
# Default flavour is ImmortalWrt 25.12.2; OpenWrt still builds with MU300_FLAVOUR=openwrt.
#   MU300_FLAVOUR=immortalwrt openwrt/build-rootfs.sh OUT.tar.gz
#   MU300_FLAVOUR=openwrt openwrt/build-rootfs.sh OUT.tar.gz
#
#   install.sh                                  <-- the canonical way to build an image
#   openwrt/build-rootfs.sh OUT.tar.gz          <-- only correct if the inputs are already staged
#
# install.sh is the entry point: it pulls what it needs off the device, stages the kernel modules,
# extracts android-subset, builds busybox/logdw/bt-init, and then calls this script with
# CHANGXING60_INPUTS=$WORK (default work/). Calling this script on its own with the default IN=$TOP
# is what its old usage line invited, and it silently omits busybox and android-subset -- an image
# that boots without a WAN. The required-input check below now fails the build instead.
#
# Inputs, all under $CHANGXING60_INPUTS (IN), not necessarily the checkout:
#   out/modules/*.ko  out/modules.builtin*  busybox (static, full)             [required]
#   firmware/ (the eight vendor files gated below; inputs/firmware/README.md) [required]
#   android-subset/                                                             [required]
#   tools/logdw/logdw  tools/bt-init/changxing60-bt-init  tools/screen/out  out/display
#   android-gpu-subset/  tools/gpu/cltest   (optional: the GPU userspace is not available yet)
#   upstream/out/modules/*.ko (optional: out-of-tree WCN modules for the mainline 6.18 kernel)
set -eu
# Flavour switch, restored from mu300-linux (6Leokk hardcoded OpenWrt 25.12.5 and
# dropped it). ImmortalWrt is the default; OpenWrt stays available.
FLAVOUR=${MU300_FLAVOUR:-immortalwrt}
case $FLAVOUR in
    openwrt)     VER=${MU300_WRT_VER:-25.12.6}; BASEURL=https://downloads.openwrt.org/releases ;;
    # ImmortalWrt is an OpenWrt fork: same package manager, same layout, more drivers and LuCI apps
    immortalwrt) VER=${MU300_WRT_VER:-25.12.2}; BASEURL=https://downloads.immortalwrt.org/releases ;;
    *) echo "unknown flavour '$FLAVOUR' (openwrt or immortalwrt)" >&2; exit 1 ;;
esac
# The hash comes from the release's sha256sums, and that file counts only with a valid usign signature by the
# release's key, pinned in openwrt/keys/usign/ (OpenWrt's keyring, git.openwrt.org/keyring.git usign/<number>): the
# 25.12 releases are signed by b5043e70f9a75cde (OpenWrt) and 467a35c14d7fbc5c (ImmortalWrt). Another release
# series is signed by another key, which has to be pinned here first.
# Exactly 25.12.<digits>: 25.12.* also matched 25.12.2-rc1/25.12.x, which
# then built a URL and a version stamp for a release that does not exist.
case $VER in
    25.12.[0-9]*) case ${VER#25.12.} in *[!0-9]*) echo "bad version '$VER' (want 25.12.<digits>)" >&2; exit 1 ;; esac ;;
    *) echo "bad version '$VER' (want 25.12.<digits>)" >&2; exit 1 ;;
esac
case $FLAVOUR:$VER in
    openwrt:25.12.*)     USIGN_KEY=b5043e70f9a75cde ;;
    immortalwrt:25.12.*) USIGN_KEY=467a35c14d7fbc5c ;;
    *) echo "no pinned usign key for $FLAVOUR $VER (openwrt/keys/usign, openwrt/build-rootfs.sh)" >&2; exit 1 ;;
esac
# OUT is a bare filename: the tarball always lands in openwrt/ (the
# container writes it via the .out mount), so a full path was silently
# reduced to its basename and the caller looked for it where it never
# was. Callers (install.sh, the CI workflow) pass the bare name and
# move openwrt/$OUT themselves. Extra arguments are likewise refused
# instead of ignored.
[ $# -le 1 ] || { echo "build-rootfs: usage: build-rootfs.sh [OUT.tar.gz]" >&2; exit 1; }
[ $# -eq 0 ] || [ -n "$1" ] || { echo "build-rootfs: OUT must not be empty" >&2; exit 1; }
if [ "$FLAVOUR" = immortalwrt ]; then OUT=${1:-changxing60-immortalwrt-$VER-rootfs.tar.gz}; else OUT=${1:-changxing60-openwrt-$VER-rootfs.tar.gz}; fi
# Charset-limited, .tar.gz-suffixed, no dot-leading: OUT is interpolated
# into container paths and the final mv lands in openwrt/, where a name
# like build-rootfs.sh, the cached base tarball or the lock file would
# be overwritten by the finished rootfs. Reserved names are refused
# outright, not just charset-checked.
case $OUT in ''|.*|-*|*[!A-Za-z0-9._-]*|*.tar.gz.tar.gz)
    echo "build-rootfs: OUT must be a bare [A-Za-z0-9._-] filename ending .tar.gz: $OUT" >&2; exit 1 ;;
esac
case $OUT in *.tar.gz) ;; *)
    echo "build-rootfs: OUT must end .tar.gz: $OUT" >&2; exit 1 ;;
esac
case $OUT in "$FLAVOUR-$VER-armsr-armv8-rootfs.tar.gz"|build-rootfs.sh|.changxing60-build-rootfs.lock)
    echo "build-rootfs: OUT is a reserved name in openwrt/: $OUT" >&2; exit 1 ;;
esac
TOP=$(cd "$(dirname "$0")/.." && pwd)
# OUT colliding with a directory (or a symlink to one) in openwrt/:
# the final mv would drop the tarball INSIDE that directory and the
# caller would look for openwrt/$OUT and find a directory. Same for
# the container output subdir. Refuse before any download/build.
for _d in "$TOP/openwrt/$OUT" "$TOP/openwrt/.out/$OUT" "$TOP/openwrt/.out/.$OUT.part"; do
    if [ -d "$_d" ] || [ -L "$_d" ]; then
        echo "build-rootfs: OUT collides with a directory/symlink: $_d" >&2; exit 1
    fi
done
if [ -L "$TOP/openwrt/.out" ]; then
    echo "build-rootfs: openwrt/.out is a symlink" >&2; exit 1
fi
# build inputs (out/, firmware/, android-subset/, tools binaries, busybox) may live outside the checkout
IN=${CHANGXING60_INPUTS:-$TOP}
# Absolutise now, while the cwd is still the caller's: a relative
# CHANGXING60_INPUTS resolved against the caller's cwd for the gates
# above the cd "$TOP" below and against $TOP after it, so the same
# build read two different input trees (and docker -v needs absolute).
case $IN in /*) ;; *) IN=$PWD/$IN ;; esac
# Every input reaches the container as a docker -v "$path:/in/...:ro"
# mount, and docker splits that string on colons: a colon in the
# checkout or inputs path silently mounts the wrong source (or fails
# with a message naming neither path). Refuse it up front.
case $TOP in *:*) echo "build-rootfs: checkout path contains a colon, docker -v mounts would misparse: $TOP" >&2; exit 1 ;; esac
case $IN in *:*) echo "build-rootfs: inputs path contains a colon, docker -v mounts would misparse: $IN" >&2; exit 1 ;; esac
# Temp state cleaned on every exit path, not just the happy one: a
# killed download used to leave its .part beside the cache, and the
# mktemp dirs leaked with it. PART/SUMS/REGDB are set where used.
PART= SUMS= REGDB=
BASE_IMG=
cleanup_tmp() {
    [ -n "$BASE_IMG" ] && docker rmi "$BASE_IMG" >/dev/null 2>&1
    [ -n "$PART" ] && rm -f "$PART"
    [ -n "$SUMS" ] && rm -rf "$SUMS"
    [ -n "$REGDB" ] && rm -rf "$REGDB"
    return 0
}
trap cleanup_tmp EXIT
trap 'exit 1' INT TERM
trap 'exit 129' HUP
# One build at a time per checkout (apply-overlay/package already lock):
# concurrent runs race the tarball cache, .out and staged tool outputs.
command -v flock >/dev/null 2>&1 || { echo "build-rootfs: missing host tool: flock (concurrent builds would race unchecked)" >&2; exit 1; }
[ ! -L "$TOP/.changxing60-build-rootfs.lock" ] || { echo "build-rootfs: lock is a symlink" >&2; exit 1; }
exec 8>"$TOP/.changxing60-build-rootfs.lock"
flock -n 8 || { echo "build-rootfs: another build holds $TOP" >&2; exit 1; }

# Kernel release for /lib/modules/<release>, read out of the modules
# themselves (same approach as the mainline-modules block in the container
# below): a hardcoded release silently goes stale on the next kernel build,
# and a mismatched directory means kmodloader finds nothing at boot. Every
# staged module must agree on one vermagic release.
# Whole vermagic string, not just the release token: modules built
# with different config flags share the release but insmod rejects
# them, and the in-image gate below compares whole strings.
VMAGIC=$(grep -aoh 'vermagic=[ -~]*' "$IN"/out/modules/*.ko 2>/dev/null | sed 's/^vermagic=//' | sort -u)
if [ -z "$VMAGIC" ] || [ "$(printf '%s\n' "$VMAGIC" | wc -l)" -ne 1 ]; then
    echo "build-rootfs: no single vermagic in $IN/out/modules/*.ko (got: $VMAGIC)" >&2
    exit 1
fi
KREL=${VMAGIC%% *}
case $KREL in ''|[!0-9]*|*[!0-9A-Za-z._+-]*) echo "build-rootfs: bad vermagic release: $KREL" >&2; exit 1 ;; esac
echo "kernel release from module vermagic: $KREL"

# Required inputs, checked FIRST -- before the tarball download, the checksum fetch and the two
# container runs below. The optional mounts further down expand to NOTHING when a path is absent, so a
# missing input does not fail the build: it silently produces an image without it, and nothing
# downstream notices. That is not hypothetical. tools/bt-init/changxing60-bt-init was absent from the
# repository for as long as this script existed, so every rebuild quietly dropped the Bluetooth init
# helper. busybox and android-subset are the same shape and worse: without busybox the tools that need
# od/timeout/losetup stop working, and without android-subset there is no modem_control, i.e. no WAN.
#
# Both live OUTSIDE the checkout in the canonical build. install.sh stages everything into
# $CHANGXING60_WORK (default work/) -- it copies the kernel modules there, extracts android-subset and
# builds busybox, logdw and bt-init -- and only then calls this script with CHANGXING60_INPUTS=$WORK.
# So running this script directly, which its own usage line above invites, omits both. Name them here
# so that mistake is a failed build with a reason, not an image that boots and has no WAN. Checked up
# here rather than beside the mounts so the failure costs a second instead of a download and an apt-get.
for req in busybox android-subset; do
    if [ ! -e "$IN/$req" ]; then
        echo "build-rootfs: required input $IN/$req is missing." >&2
        echo "  The image would silently ship without it." >&2
        echo "  Build via install.sh (the canonical path), or set CHANGXING60_INPUTS to the" >&2
        echo "  directory that holds busybox/ and android-subset/ (usually work/)." >&2
        exit 1
    fi
done

# Vendor firmware, same silent-omission shape and worse: the optional
# firmware mount below expands to nothing when $IN/firmware is absent, so CI -- which
# never staged it -- shipped images whose /lib/firmware held only
# regulatory.db: no WCN/GNSS modem firmware, no Wi-Fi board config, no
# Bluetooth PSKey/RF, and every job green.
# install.sh pulls the eight off the device. CI stages inputs/firmware/
# (see its README for sources). Gate each file here,
# before any download, and list every missing one at once.
# Single source for the eight: passed into the container as FW_FILES
# below; changxing60/package.sh re-gates the same list in the rootfs it
# packages (keep the two in sync -- package.sh names this definition).
FW_FILES="wcnmodem.bin gnssmodem.bin wifi_board_config.ini wifi_board_config_aa.ini
wifi_board_config.xpe.ini wifi_board_config_aa.xpe.ini bt_configure_pskey.ini bt_configure_rf.ini"
fw_missing=
fw_have=0
[ ! -L "$IN/firmware" ] || { echo "build-rootfs: $IN/firmware is a symlink" >&2; exit 1; }
for f in $FW_FILES; do
    if [ -f "$IN/firmware/$f" ] && [ ! -L "$IN/firmware/$f" ] && [ -s "$IN/firmware/$f" ]; then fw_have=$((fw_have + 1)); else fw_missing="$fw_missing $f"; fi
done
if [ -n "$fw_missing" ]; then
    echo "build-rootfs: vendor firmware missing or empty in $IN/firmware:" >&2
    for f in $fw_missing; do echo "  $f" >&2; done
    echo "  The image would ship without it (no WCN/GNSS/Wi-Fi/Bluetooth)." >&2
    echo "  CI: commit the files under inputs/firmware/ (see inputs/firmware/README.md)." >&2
    echo "  Local: install.sh pulls the .bin/.ini set off the device into work/firmware/;" >&2
    exit 1
fi
echo "vendor firmware: $fw_have/8 files in $IN/firmware"
# Content gate, not just presence: inputs/firmware/SHA256SUMS pins all
# eight blobs, and CI stages it alongside them, so a corrupted or
# swapped blob fails here instead of on the device. A device-pulled
# local set carries no manifest (its pskey is device-specific) and
# skips this; the manifest itself never ships (removed in the image).
# Deleting the manifest from inputs/firmware must not turn the CI set
# into a "local" one and skip the sha256 + zeroed-pskey gates: CI sets
# CHANGXING60_REQUIRE_FIRMWARE_MANIFEST=1 (workflow staging + build
# step), and then a missing manifest is a failed build.
case ${CHANGXING60_REQUIRE_FIRMWARE_MANIFEST:-0} in
    0|1) ;;
    *) echo "build-rootfs: CHANGXING60_REQUIRE_FIRMWARE_MANIFEST must be 0 or 1" >&2; exit 1 ;;
esac
if [ "${CHANGXING60_REQUIRE_FIRMWARE_MANIFEST:-0}" = 1 ] &&
   [ ! -e "$IN/firmware/SHA256SUMS" ] && [ ! -L "$IN/firmware/SHA256SUMS" ]; then
    echo "build-rootfs: $IN/firmware/SHA256SUMS is required (CHANGXING60_REQUIRE_FIRMWARE_MANIFEST=1) but missing" >&2
    echo "  Without it the firmware sha256 and zeroed-pskey gates are skipped." >&2
    exit 1
fi
if [ -e "$IN/firmware/SHA256SUMS" ] || [ -L "$IN/firmware/SHA256SUMS" ]; then
    # Present but not a regular file -- a directory, a dangling symlink
    # -- used to fail the old [ -f ] test and skip this whole gate
    # silently, shipping unverified blobs. Present means verified.
    { [ -f "$IN/firmware/SHA256SUMS" ] && [ ! -L "$IN/firmware/SHA256SUMS" ]; } || {
        echo "build-rootfs: $IN/firmware/SHA256SUMS is not a regular file" >&2; exit 1; }
    # Exactly the eight gated files, one "<64 hex>  <name>" line each
    # (two spaces, the sha256sum format). The old grep for "  $f$"
    # passed a short hash, a duplicate line, an extra entry naming a
    # path outside firmware/, and treated the dots in $f as regex.
    awk -v want="$FW_FILES" '
        BEGIN { n = split(want, a); for (i = 1; i <= n; i++) need[a[i]] = 1 }
        {
            if ($0 !~ /^[0-9a-f][0-9a-f]*  [^ ]+$/ || length($1) != 64) bad = 1
            else if (!($2 in need) || seen[$2]++) bad = 1
            else seen[$2] = 1
        }
        END { for (f in need) if (!seen[f]) bad = 1; exit bad }
    ' "$IN/firmware/SHA256SUMS" || {
        echo "build-rootfs: $IN/firmware/SHA256SUMS must list exactly the 8 firmware files, one '<sha256>  <name>' line each" >&2; exit 1; }
    # The committed pskey ships to every device, so its device_addr
    # must stay zeroed (bluetooth-start supplies the per-device BDADDR
    # at runtime); a real address here clones one identity onto all.
    # Scoped to the manifest set: a device-pulled local set carries no
    # manifest and its pskey is that device's own.
    # Leading whitespace counts too: an indented second device_addr
    # line was invisible to the anchored grep, and the ini parser
    # still reads it -- a real address after the zeroed one shipped.
    [ "$(grep -c '^[[:space:]]*device_addr[[:space:]]*=' "$IN/firmware/bt_configure_pskey.ini")" -eq 1 ] &&
    grep -qE '^[[:space:]]*device_addr[[:space:]]*=[[:space:]]*(0x0+|0)([[:space:]]*,[[:space:]]*(0x0+|0)){5}[[:space:]]*$' \
        "$IN/firmware/bt_configure_pskey.ini" || {
        echo "build-rootfs: bt_configure_pskey.ini device_addr is not all zero (exactly one all-zero device_addr line required)" >&2; exit 1; }
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$IN/firmware" && sha256sum -c SHA256SUMS >/dev/null) || {
            echo "build-rootfs: vendor firmware sha256 mismatch in $IN/firmware" >&2; exit 1; }
    elif command -v shasum >/dev/null 2>&1; then
        (cd "$IN/firmware" && shasum -a 256 -c SHA256SUMS >/dev/null) || {
            echo "build-rootfs: vendor firmware sha256 mismatch in $IN/firmware" >&2; exit 1; }
    else
        echo "build-rootfs: no sha256sum/shasum to verify $IN/firmware/SHA256SUMS" >&2; exit 1
    fi
    echo "vendor firmware: sha256 manifest verified (8 files)"
    # No extra files in the manifest set: a stray/renamed blob beside
    # the eight means the staging is not the pinned set (the copy
    # below takes exactly the eight, so an extra would otherwise be
    # silently ignored while the file it was meant to replace ships
    # stale). README.md/.gitkeep are the repo placeholders CI strips.
    python3 - "$IN/firmware" $FW_FILES <<'PYEOF' || exit 1
import os, sys
root, want = sys.argv[1], set(sys.argv[2:]) | {"SHA256SUMS", "README.md", ".gitkeep"}
for name in sorted(os.listdir(root)):
    path = os.path.join(root, name)
    if name not in want:
        sys.exit("build-rootfs: extra file in firmware inputs: %s "
                 "(want exactly the 8 gated files + SHA256SUMS)" % path)
    if os.path.islink(path) or not os.path.isfile(path):
        sys.exit("build-rootfs: firmware input is not a regular file: " + path)
PYEOF
    # wifi_board_config_aa.ini and wifi_board_config_aa.xpe.ini are
    # byte-identical on the 7552N (same sha256 in the manifest): if
    # they ever differ, one of them was copied from the wrong variant
    # (_ab/.xpe of another board) and Wi-Fi board config is wrong.
    _aa=$(awk '$2 == "wifi_board_config_aa.ini" {print $1}' "$IN/firmware/SHA256SUMS")
    _aax=$(awk '$2 == "wifi_board_config_aa.xpe.ini" {print $1}' "$IN/firmware/SHA256SUMS")
    [ -n "$_aa" ] && [ "$_aa" = "$_aax" ] || {
        echo "build-rootfs: wifi_board_config_aa.ini and wifi_board_config_aa.xpe.ini hashes differ ($_aa != $_aax); on the 7552N they are identical" >&2; exit 1; }
fi

# Staleness of the module set. install.sh refreshes $IN/out/modules from $KOUT/modules on every run,
# so a direct build after a kernel rebuild ships whatever $IN happened to hold last. That is the same
# silent-omission shape as above and it nearly happened here: on 2026-10-16 the audio modules were
# rebuilt at 17:21 while $IN/out/modules still held the 01:20 set, so a direct build would have
# produced a 110-module rootfs with no sound. Warn rather than fail -- building from a deliberately
# frozen input set is legitimate, it just should not be an accident.
if [ -d "$TOP/out/modules" ] && [ -d "$IN/out/modules" ] && [ "$TOP/out/modules" != "$IN/out/modules" ]; then
    if [ -n "$(find "$TOP/out/modules" -name '*.ko' -newer "$IN/out/modules" -print -quit 2>/dev/null)" ]; then
        echo "build-rootfs: WARNING: $TOP/out/modules has modules newer than $IN/out/modules." >&2
        echo "  This image would ship the older set. Refresh it first:" >&2
        echo "    rm -rf $IN/out/modules && cp -R $TOP/out/modules $IN/out/modules" >&2
    fi
fi

TARBALL=$FLAVOUR-$VER-armsr-armv8-rootfs.tar.gz
URL=$BASEURL/$VER/targets/armsr/armv8

cd "$TOP"
# sha256sums counts only with a valid usign signature by the release's key.
# Fetched first so a fresh download can be verified under its .part name
# and only moved into place once the checksum passes: a truncated or
# corrupted download must never sit at the cache path, where the next run
# would trust it as the cached tarball and fail (or worse, import) it.
SUMS=$(mktemp -d)
curl -fsL -o "$SUMS/sha256sums" "$URL/sha256sums" && curl -fsL -o "$SUMS/sha256sums.sig" "$URL/sha256sums.sig" ||
    { echo "cannot download $URL/sha256sums and its signature" >&2; rm -rf "$SUMS"; exit 1; }
python3 "$TOP/tools/usign-verify.py" "$TOP/openwrt/keys/usign/$USIGN_KEY" "$SUMS/sha256sums.sig" "$SUMS/sha256sums" >/dev/null ||
    { echo "$URL/sha256sums: no valid signature by $FLAVOUR's key $USIGN_KEY" >&2; rm -rf "$SUMS"; exit 1; }
# Exact field match, not a regex built from $TARBALL (its dots matched
# any character, and a duplicate entry yielded a multi-line $want).
# Both sha256sum spellings count: "<hash> *<name>" and "<hash>  <name>".
want=$(awk -v f="$TARBALL" '($2 == f || $2 == "*" f) && length($1) == 64 && $1 ~ /^[0-9a-f]+$/ { print $1 }' "$SUMS/sha256sums")
rm -rf "$SUMS"; SUMS=
[ -n "$want" ] && [ "$(printf '%s\n' "$want" | wc -l)" -eq 1 ] ||
    { echo "$TARBALL is not listed exactly once in the signed sha256sums" >&2; exit 1; }
# A cached tarball that fails the signed checksum is deleted and
# re-downloaded below, not a hard failure: kept (or merely deleted),
# a poisoned cache entry restored every run would fail every build
# the same way until a human dropped the cache entry.
if [ -f "openwrt/$TARBALL" ]; then
    have=$(shasum -a 256 "openwrt/$TARBALL" 2>/dev/null || sha256sum "openwrt/$TARBALL")
    if [ "${have%% *}" != "$want" ]; then
        echo "checksum mismatch for cached $TARBALL (cache deleted; re-downloading)" >&2
        rm -f "openwrt/$TARBALL"
    fi
fi
if [ ! -f "openwrt/$TARBALL" ]; then
    # Per-process .part name: two concurrent builds sharing one fixed
    # .part path truncate and checksum each other. Stale parts from a
    # killed run (SIGKILL leaves what the EXIT trap cannot) are
    # dropped first; a concurrent download of the same tarball is
    # already racing this cache, and its mv fails loudly.
    rm -f openwrt/"$TARBALL".part.*
    PART="openwrt/$TARBALL.part.$$"
    rm -f "$PART"
    curl -fL -o "$PART" "$URL/$TARBALL" ||
        { rm -f "$PART"; echo "download failed: $URL/$TARBALL" >&2; exit 1; }
    have=$(shasum -a 256 "$PART" 2>/dev/null || sha256sum "$PART")
    [ "${have%% *}" = "$want" ] ||
        { rm -f "$PART"; echo "checksum mismatch for downloaded $TARBALL (deleted, not cached)" >&2; exit 1; }
    mv "$PART" "openwrt/$TARBALL"
fi
# Per-process image tag: the fixed tag raced concurrent builds from
# other checkouts on the same host (the lock is per checkout), which
# could swap the base image between import and run.
BASE_IMG=changxing60-$FLAVOUR-base:$VER-$$
docker import --platform linux/arm64 "openwrt/$TARBALL" "$BASE_IMG" >/dev/null
# OpenWrt ships an unsigned regulatory.db; this kernel requires the signed database (wens key), so take Debian/Ubuntu's.
# Pinned package version, not whatever apt offers that day: an unpinned
# install silently changed the shipped regulatory rules on an Ubuntu
# point update. apt verifies the .deb sha256 against the signed repo
# metadata; the installed version is re-checked in the container. No
# in-repo digest of the two files exists to pin against, so their
# sha256s are printed every build and compared when the pins below are
# filled from a trusted run (fill both, or neither is enforced).
REGDB_VER=2026.05.30-0ubuntu1~26.04.1
REGDB_DB_SHA256=
REGDB_P7S_SHA256=
# Both pins or neither, each a full sha256: one filled pin left the
# other file unverified while looking pinned.
if [ -n "$REGDB_DB_SHA256" ] || [ -n "$REGDB_P7S_SHA256" ]; then
    for _pin in "$REGDB_DB_SHA256" "$REGDB_P7S_SHA256"; do
        case $_pin in *[!0-9a-f]*|'')
            echo "build-rootfs: REGDB sha256 pins must both be 64 lowercase hex (fill both, or neither)" >&2; exit 1 ;;
        esac
        [ "${#_pin}" -eq 64 ] || {
            echo "build-rootfs: REGDB sha256 pins must both be 64 lowercase hex (fill both, or neither)" >&2; exit 1; }
    done
fi
REGDB=$(mktemp -d)
# apt-get download + extract, not install: no maintainer script runs,
# and only the two database files leave the container. apt still
# verifies the .deb sha256 against the signed repo metadata.
docker run --rm --platform linux/arm64 -v "$REGDB":/o -e "REGDB_VER=$REGDB_VER" ubuntu:26.04 sh -c \
  'apt-get update -qq >/dev/null && cd /tmp && apt-get download -qq "wireless-regdb=$REGDB_VER" >/dev/null &&
   dpkg-deb -x wireless-regdb_*.deb /tmp/regdb &&
   cp /tmp/regdb/lib/firmware/regulatory.db /tmp/regdb/lib/firmware/regulatory.db.p7s /o/' || {
    echo "build-rootfs: cannot fetch pinned wireless-regdb $REGDB_VER from ubuntu:26.04" >&2; exit 1; }
for _pair in "regulatory.db $REGDB_DB_SHA256" "regulatory.db.p7s $REGDB_P7S_SHA256"; do
    set -- $_pair
    { [ -f "$REGDB/$1" ] && [ ! -L "$REGDB/$1" ] && [ -s "$REGDB/$1" ]; } || {
        echo "build-rootfs: regulatory database missing, empty or not a regular file: $1" >&2; exit 1; }
    _have=$(shasum -a 256 "$REGDB/$1" 2>/dev/null || sha256sum "$REGDB/$1") || {
        echo "build-rootfs: no shasum/sha256sum to verify $1" >&2; exit 1; }
    echo "regulatory $1 sha256 ${_have%% *} (wireless-regdb $REGDB_VER)"
    if [ -n "${2:-}" ] && [ "${_have%% *}" != "$2" ]; then
        echo "build-rootfs: $1 sha256 ${_have%% *} != pinned $2" >&2; exit 1
    fi
done
set --

# Checkout-resident build outputs. install.sh stages device-pulled and generated inputs into $IN
# (busybox, android-subset, firmware, modules, logdw, bt-init) but it never stages these three: they
# are produced inside the checkout by our own build scripts. Resolving them against $IN therefore
# missed them on EVERY canonical install.sh build, silently -- so every rootfs built that way shipped
# without the internal panel (out/display, the six modules from kernel/build-internal-display.sh),
# without the screen tools (tools/screen/out: changxing60-screen, keyinject, wifimac) and without the
# 6.18 out-of-tree modules (upstream/out/modules). Resolve them against $TOP instead.

# Rootfs patches (mu300-linux openwrt/patches/, kept in the tree): fw4 flowtable
# device collection (sipa into the table) and the 5.4 flowtable ordering, plus the
# SC2355 wifi-scripts fixes (no DFS radar detection, WPA2-only, no SAE/WPA3).
# 6Leokk dropped these; without them the flowtable holds only br-lan/br-wifi and
# the 5G rate caps near 200 Mbps (humanxp measured). sysntpd-ip-first and
# luci-dispatcher-tap-login are NOT applied: they point at mu300-only binaries
# (/opt/mu300/bin/mu300-ntpd) and the mu300 NFC tap-login feature, neither of
# which exists in this build.
for _p in fw4-sipa-offload fw4-old-kernel-flowtable wifi-scripts-no-dfs wifi-scripts-wpa2-only; do
    [ -s "$TOP/openwrt/patches/$_p.patch" ] || { echo "missing $TOP/openwrt/patches/$_p.patch" >&2; exit 1; }
done

# Device tools built from source in the checkout: screen status page +
# keyinject + wifimac, the modem daemon, and the Bluetooth init helper.
# Their build scripts use a host aarch64-linux-gnu-gcc when present (CI
# installs it) and fall back to the cross docker image otherwise. Build
# them here, where the optional-input mounts below pick them up, and fail
# loudly if any is missing -- the opt/optt mounts expand to nothing for an
# absent file, which is how these silently shipped missing before.
# bash, not sh: these three use pipefail and BASH_SOURCE, and sh is dash on
# the CI runner (run #30 died on screen/build.sh line 12).
bash "$TOP/tools/screen/build.sh" >/dev/null
# cxpick/cxnow: the panel's ShellCrash helpers (screen-ui). They were never
# built or installed, so the panel buttons called missing binaries. Build
# them into screen/out so the existing /in/screen-tools mount carries them.
if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
    aarch64-linux-gnu-gcc -O2 -Wall -Wextra -static -s \
        -o "$TOP/tools/screen/out/cxpick" "$TOP/tools/screen-ui/cxpick.c"
    aarch64-linux-gnu-gcc -O2 -Wall -Wextra -static -s \
        -o "$TOP/tools/screen/out/cxnow" "$TOP/tools/cxnow.c"
else
    docker run --rm -v "$TOP/tools":/src:ro -v "$TOP/tools/screen/out":/out \
        changxing60-kbuild-cross sh -euc "
        aarch64-linux-gnu-gcc -O2 -Wall -Wextra -static -s -o /out/cxpick /src/screen-ui/cxpick.c
        aarch64-linux-gnu-gcc -O2 -Wall -Wextra -static -s -o /out/cxnow /src/cxnow.c
    "
fi
bash "$TOP/tools/modem/build.sh" >/dev/null
mkdir -p "$IN/tools/bt-init"
bash "$TOP/tools/bt-init/build.sh" "$IN/tools/bt-init" >/dev/null
# modem-ioctl: freestanding static aarch64 (raw syscalls, no libc), the CP
# reset helper mobile-data calls by path. Nothing built it in CI before, so
# every image shipped without it and cp-reset could never run. Cross gcc in
# CI, the docker clang script locally; output lands in $TOP/tools where the
# container debug-tools loop copies it from.
if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
    aarch64-linux-gnu-gcc -nostdlib -static -O2 -fno-builtin -fno-stack-protector \
        -o "$TOP/tools/modem-ioctl" "$TOP/tools/modem-ioctl.c"
else
    bash "$TOP/tools/build-modem-ioctl.sh" >/dev/null
fi
for _b in "$TOP/tools/screen/out/changxing60-screen" "$TOP/tools/screen/out/keyinject" \
    "$TOP/tools/screen/out/wifimac" "$TOP/tools/screen/out/cxpick" \
    "$TOP/tools/screen/out/cxnow" "$TOP/tools/modem/changxing60-modemd" \
    "$IN/tools/bt-init/changxing60-bt-init" "$TOP/tools/modem-ioctl"; do
    [ -x "$_b" ] || { echo "build-rootfs: device tool missing after build: $_b" >&2; exit 1; }
done
for _s in changxing60-sc-pick changxing60-sc-refresh changxing60-sc-update changxing60-sc-test; do
    [ -s "$TOP/tools/screen-ui/$_s.sh" ] || { echo "build-rootfs: panel script missing: tools/screen-ui/$_s.sh" >&2; exit 1; }
done
echo "device tools: screen keyinject wifimac cxpick cxnow modemd bt-init modem-ioctl built"
# Architecture gate for the key binaries staged into the image: an x86_64
# build product (host gcc without the cross prefix, a wrong-arch download)
# is executable, non-empty and passes every existence check, then fails
# only on the device with exec format error. ELF64 little-endian magic
# plus e_machine EM_AARCH64 (b7 00 at offset 18), same check package.sh
# applies to its closure copies; no file(1) dependency on the host.
command -v od >/dev/null 2>&1 || { echo "build-rootfs: missing host tool: od" >&2; exit 1; }
arm64_elf() {
    head -c 20 "$1" | od -An -tx1 | tr -d ' \n' | grep -qE '^7f454c460201[0-9a-f]{20}(0100|0200|0300)b700$'
}
# PT_INTERP whitelist: static, musl or bionic only; a glibc dynamic
# ARM64 binary passes arm64_elf and fails exec on the musl device.
interp_ok() {
    python3 - "$1" <<'PYEOF'
import struct, sys
d = open(sys.argv[1], "rb").read()
if len(d) < 64 or d[:4] != b"\x7fELF":
    sys.exit(1)
phoff, = struct.unpack_from("<Q", d, 32)
phentsize, phnum = struct.unpack_from("<HH", d, 54)
for i in range(phnum):
    off = phoff + i * phentsize
    p_type, = struct.unpack_from("<I", d, off)
    if p_type == 3:
        p_offset, = struct.unpack_from("<Q", d, off + 8)
        p_filesz, = struct.unpack_from("<Q", d, off + 32)
        interp = d[p_offset:p_offset + p_filesz].rstrip(b"\0").decode()
        sys.exit(0 if interp in ("/lib/ld-musl-aarch64.so.1", "/system/bin/linker64") else 1)
sys.exit(0)
PYEOF
}
for _b in "$TOP/tools/screen/out/changxing60-screen" "$TOP/tools/screen/out/keyinject" \
    "$TOP/tools/screen/out/wifimac" "$TOP/tools/screen/out/cxpick" \
    "$TOP/tools/screen/out/cxnow" "$TOP/tools/modem/changxing60-modemd" \
    "$IN/tools/bt-init/changxing60-bt-init" "$TOP/tools/modem-ioctl" \
    "$IN/busybox" "$IN/android-subset/vendor/bin/modem_control"; do
    [ -f "$_b" ] || { echo "build-rootfs: key binary missing: $_b" >&2; exit 1; }
    arm64_elf "$_b" || { echo "build-rootfs: key binary is not an ARM64 ELF: $_b" >&2; exit 1; }
    interp_ok "$_b" || { echo "build-rootfs: key binary interpreter will not run on device: $_b" >&2; exit 1; }
done
echo "key binaries: ARM64 ELF verified (device tools, busybox, modem_control)"
# logdw/cltest are optional mounts, so they are not in the list
# above; when present they get the same arch/interp gate (a glibc
# cltest shipped unchecked). package.sh re-scans every rootfs ELF.
for _b in "$IN/tools/logdw/logdw" "$IN/tools/gpu/cltest"; do
    [ -e "$_b" ] || continue
    arm64_elf "$_b" || { echo "build-rootfs: key binary is not an ARM64 ELF: $_b" >&2; exit 1; }
    interp_ok "$_b" || { echo "build-rootfs: key binary interpreter will not run on device: $_b" >&2; exit 1; }
done

# ufi-tools console (kanoqwq/ufi_tools_openwrt_plugin, GPL-3.0): Web console
# on :2333 plus the Android-compat plugin runtime, fetched at a pinned
# revision like mu300 itself (the tree carries prebuilt bionic/busybox
# binaries, which do not belong in this repository). The only compiled part
# is ufi-vroot, a zero-dependency Rust binary; build it static musl on the
# host (the CI runner is arm64 with cargo preinstalled) and fail loudly if
# cargo is unavailable rather than shipping a console without its runtime.
# The backend shims the plugin calls (unisoc-modem/at, lock, sms pool,
# unisoc.traffic) live in openwrt/overlay; lock.real and its lib.sh are the
# mu300-linux adapters from this tree, staged here.
UFI_REV=7f725a2e58d9e86c6fbb98b637b8cbbdf7b66eca
UFI_DIR=$IN/ufi-tools
if [ ! -d "$UFI_DIR/plugin/.git" ]; then
    mkdir -p "$UFI_DIR"
    git clone -q https://github.com/kanoqwq/ufi_tools_openwrt_plugin "$UFI_DIR/plugin"
    git -C "$UFI_DIR/plugin" checkout -q "$UFI_REV"
elif [ "$(git -C "$UFI_DIR/plugin" rev-parse HEAD 2>/dev/null)" != "$UFI_REV" ]; then
    # Cached checkout (CI cache restore-keys can hand back an older
    # rev): fetch and move to the pin instead of failing the HEAD
    # check below. A dirty tree makes checkout refuse, which is the
    # local-modifications error below, not a silent overwrite.
    git -C "$UFI_DIR/plugin" fetch -q origin || {
        echo "build-rootfs: cannot fetch ufi-tools plugin to reach $UFI_REV" >&2; exit 1; }
    git -C "$UFI_DIR/plugin" checkout -q "$UFI_REV" || {
        echo "build-rootfs: cannot check out ufi-tools plugin $UFI_REV (dirty cached checkout?)" >&2; exit 1; }
fi
[ "$(git -C "$UFI_DIR/plugin" rev-parse HEAD)" = "$UFI_REV" ] || {
    echo "build-rootfs: ufi-tools plugin checkout is not at $UFI_REV" >&2; exit 1; }
# A cached checkout with local edits would pass the HEAD check and ship the
# edited tree; any modification is a build error, untracked included: an
# untracked file under plugin/files/ is copied into the image verbatim, so
# --untracked-files=no missed exactly the files that ship. Only the cargo
# build output (vroot/target/) is exempt.
# Capture first, rc checked: piped into grep, a failed git status
# (corrupt checkout) reported grep's rc and passed as clean.
ufi_status=$(git -C "$UFI_DIR/plugin" status --porcelain --ignored=matching) || {
    echo "build-rootfs: cannot read ufi-tools plugin status" >&2; exit 1; }
if printf '%s\n' "$ufi_status" | grep -vE '^(\?\?|!!) vroot/target/' | grep -q .; then
    echo "build-rootfs: ufi-tools plugin checkout has local modifications" >&2
    printf '%s\n' "$ufi_status" >&2; exit 1
fi
command -v cargo >/dev/null 2>&1 || {
    echo "build-rootfs: cargo not found; ufi-vroot cannot be built" >&2; exit 1; }
rustup target add aarch64-unknown-linux-musl >/dev/null 2>&1 || true
(cd "$UFI_DIR/plugin/vroot" && cargo build --release --offline --target aarch64-unknown-linux-musl >/dev/null) || {
    echo "build-rootfs: ufi-vroot cargo build failed" >&2; exit 1; }
cp "$UFI_DIR/plugin/vroot/target/aarch64-unknown-linux-musl/release/ufi-vroot" "$UFI_DIR/ufi-vroot"
chmod 755 "$UFI_DIR/ufi-vroot"
arm64_elf "$UFI_DIR/ufi-vroot" || { echo "build-rootfs: ufi-vroot is not an ARM64 ELF" >&2; exit 1; }
interp_ok "$UFI_DIR/ufi-vroot" || { echo "build-rootfs: ufi-vroot interpreter will not run on device" >&2; exit 1; }
# apply-overlay deletes openwrt/luci-app-mu300 from the work tree
# (delete-list.txt), so take lock/lib.sh from the mu300 checkout HEAD.
# That HEAD must be the pinned mu300 revision (mu300-rev.txt): lock.real
# staged from any other tree would silently be a different adapter.
# Located from this script, never from the cwd. Two layouts: CI/install.sh
# run the copy inside the mu300 tree ($TOP is that tree, the rev file is at
# the repo root one level up); the overlay source copy sits at
# changxing60/overlay/openwrt/ ($TOP is changxing60/overlay, repo root is
# two levels up). Guessing from the cwd stamped/compared the wrong thing
# whenever the build ran from anywhere else.
if [ -f "$TOP/../mu300-rev.txt" ]; then
    MU300_REV=$(cat "$TOP/../mu300-rev.txt")
elif [ -f "$TOP/../../mu300-rev.txt" ]; then
    MU300_REV=$(cat "$TOP/../../mu300-rev.txt")
else
    echo "build-rootfs: mu300-rev.txt not found next to $TOP" >&2; exit 1
fi
[ -n "$MU300_REV" ] || { echo "build-rootfs: mu300-rev.txt is empty" >&2; exit 1; }
# Exactly one full commit id, as in package.sh: a short rev or branch
# name must fail here with its own message, not as a HEAD mismatch.
case "$MU300_REV" in *[!0-9a-f]*) echo "build-rootfs: mu300-rev.txt is not 40 lowercase hex: $MU300_REV" >&2; exit 1 ;; esac
[ "${#MU300_REV}" -eq 40 ] || { echo "build-rootfs: mu300-rev.txt is not 40 lowercase hex: $MU300_REV" >&2; exit 1; }
[ "$(git -C "$TOP" rev-parse HEAD)" = "$MU300_REV" ] || {
    echo "build-rootfs: mu300 checkout is not at $MU300_REV" >&2; exit 1; }
git -C "$TOP" show HEAD:openwrt/luci-app-mu300/root/usr/libexec/unisoc-modem/lock > "$UFI_DIR/lock.real"
git -C "$TOP" show HEAD:openwrt/luci-app-mu300/root/usr/share/unisoc-modem/lib.sh > "$UFI_DIR/lib.sh"
# 7552N band tables: the adapter defaults to the F50 LTE table and a wide NR
# fallback. Spec-site reference for the Changxing 60 (7552N): LTE
# B1/B3/B5/B7/B8/B34/B39/B40/B41, NR n1/n28/n41/n78 -- a reference only,
# the modem AT read-back on hardware is the authority. Without this, B7
# locks are silently filtered out and B38 is offered though unsupported.
sed -i 's/^LTE_TABLE_F50=.*/LTE_TABLE_F50=1,3,5,7,8,34,39,40,41/' "$UFI_DIR/lock.real"
sed -i 's/^NR_SUP_FALLBACK=.*/NR_SUP_FALLBACK=1,28,41,78/' "$UFI_DIR/lock.real"
sed -i 's/nrcap=1,5,6,8,28,41,78/nrcap=1,28,41,78/' "$UFI_DIR/lock.real"
grep -q '^LTE_TABLE_F50=1,3,5,7,8,34,39,40,41$' "$UFI_DIR/lock.real" || {
    echo "build-rootfs: 7552N LTE band table patch did not apply" >&2; exit 1; }
grep -q '^NR_SUP_FALLBACK=1,28,41,78$' "$UFI_DIR/lock.real" || {
    echo "build-rootfs: 7552N NR band table patch did not apply" >&2; exit 1; }
# The nrcap= line is what lock apply intersects requested NR bands with;
# ungated, a missed sed ships n5/n6/n8 the 7552N does not have.
grep -q 'nrcap=1,28,41,78' "$UFI_DIR/lock.real" || {
    echo "build-rootfs: 7552N nrcap patch did not apply" >&2; exit 1; }
if grep -E 'nrcap=[0-9,]*\b(5|6|8)\b' "$UFI_DIR/lock.real" >/dev/null; then
    echo "build-rootfs: lock.real nrcap still lists unsupported NR bands" >&2; exit 1
fi
# lib.sh takes the radio lock through the platform dialer; ours is
# changxing60 mobile-data (radio-locked/radio-busy), not /opt/mu300.
sed -i 's|/opt/mu300/bin/mobile-data|/opt/changxing60/bin/mobile-data|' "$UFI_DIR/lib.sh"
grep -q '/opt/changxing60/bin/mobile-data' "$UFI_DIR/lib.sh" || {
    echo "build-rootfs: lib.sh mobile-data path patch did not apply" >&2; exit 1; }
chmod 755 "$UFI_DIR/lock.real"
echo "ufi-tools: plugin $UFI_REV, ufi-vroot $(stat -c%s "$UFI_DIR/ufi-vroot" 2>/dev/null || stat -f%z "$UFI_DIR/ufi-vroot") bytes"

# Overlay content hash for the rootfs marker: bind the marker to the
# overlay bytes that ship, not just rev/flavour/version, so a rootfs
# built before an overlay edit cannot package as current. Same
# algorithm as changxing60/package.sh; keep the two in sync.
OVERLAY_SHA=$(python3 - "$TOP/openwrt/overlay" "$TOP/rootfs/overlay/opt/changxing60" <<'PYEOF'
import hashlib, os, sys
h = hashlib.sha256()
for label, root in zip(("openwrt/overlay", "rootfs/overlay/opt/changxing60"), sys.argv[1:]):
    if not os.path.isdir(root):
        sys.exit("overlay tree missing: " + root)
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(dirnames + filenames):
            path = os.path.join(dirpath, name)
            rel = label + "/" + os.path.relpath(path, root)
            if os.path.islink(path):
                h.update(rel.encode() + b"\0l\0" + os.readlink(path).encode() + b"\0")
            elif os.path.isdir(path):
                h.update(rel.encode() + b"\0d\0")
            elif os.path.isfile(path):
                h.update(rel.encode() + b"\0f" + (b"x" if os.access(path, os.X_OK) else b"-") + b"\0")
                h.update(hashlib.sha256(open(path, "rb").read()).digest())
            else:
                sys.exit("overlay entry of unsupported type: " + path)
print(h.hexdigest())
PYEOF
) || { echo "build-rootfs: cannot hash overlay content under $TOP" >&2; exit 1; }
case "$OVERLAY_SHA" in *[!0-9a-f]*|'') echo "build-rootfs: bad overlay content hash: $OVERLAY_SHA" >&2; exit 1 ;; esac
[ "${#OVERLAY_SHA}" -eq 64 ] || { echo "build-rootfs: bad overlay content hash: $OVERLAY_SHA" >&2; exit 1; }
echo "overlay content sha256: $OVERLAY_SHA"

# Dedicated output subdir: the container gets write access to this alone,
# not to the whole openwrt/ tree (overlay, patches, keys, the cached base
# tarball). It writes .$OUT.part there and renames it to $OUT inside the
# container; the host then moves the finished tarball to openwrt/$OUT,
# where install.sh and CI have always picked it up.
mkdir -p "$TOP/openwrt/.out"
rm -f "$TOP/openwrt/.out/$OUT" "$TOP/openwrt/.out/.$OUT.part"
# Optional-input mounts accumulate in "$@" (quoted), never in a string
# expanded unquoted: a checkout/input path containing spaces split into
# bogus mounts. Absent optional inputs still expand to nothing, which is
# why the required ones are hard-gated above.
set --
[ -e "$IN/out/modules.builtin" ] && set -- "$@" -v "$IN/out/modules.builtin:/in/modules.builtin:ro"
[ -e "$IN/out/modules.builtin.modinfo" ] && set -- "$@" -v "$IN/out/modules.builtin.modinfo:/in/modules.builtin.modinfo:ro"
[ -e "$IN/firmware" ] && set -- "$@" -v "$IN/firmware:/in/firmware:ro"
[ -e "$IN/android-subset" ] && set -- "$@" -v "$IN/android-subset:/in/android-subset:ro"
[ -e "$IN/android-gpu-subset" ] && set -- "$@" -v "$IN/android-gpu-subset:/in/android-gpu-subset:ro"
[ -e "$IN/tools/logdw/logdw" ] && set -- "$@" -v "$IN/tools/logdw/logdw:/in/logdw:ro"
[ -e "$IN/tools/bt-init/changxing60-bt-init" ] && set -- "$@" -v "$IN/tools/bt-init/changxing60-bt-init:/in/bt-init:ro"
[ -e "$IN/tools/gpu/cltest" ] && set -- "$@" -v "$IN/tools/gpu/cltest:/in/cltest:ro"
[ -e "$IN/busybox" ] && set -- "$@" -v "$IN/busybox:/in/busybox:ro"
[ -e "$TOP/upstream/out/modules" ] && set -- "$@" -v "$TOP/upstream/out/modules:/in/mainline-modules:ro"
[ -e "$TOP/out/display" ] && set -- "$@" -v "$TOP/out/display:/in/display:ro"
[ -e "$TOP/tools/screen/out" ] && set -- "$@" -v "$TOP/tools/screen/out:/in/screen-tools:ro"
docker run --rm --platform linux/arm64 \
  -v "$TOP/rootfs/overlay/opt/changxing60":/in/opt-changxing60:ro -v "$TOP/openwrt/overlay":/in/overlay:ro \
  -v "$TOP/tools":/in/tools:ro \
  -v "$TOP/openwrt/patches/fw4-sipa-offload.patch":/in/fw4-sipa-offload.patch:ro \
  -v "$TOP/openwrt/patches/fw4-old-kernel-flowtable.patch":/in/fw4-old-kernel-flowtable.patch:ro \
  -v "$TOP/openwrt/patches/wifi-scripts-no-dfs.patch":/in/wifi-scripts-no-dfs.patch:ro \
  -v "$TOP/openwrt/patches/wifi-scripts-wpa2-only.patch":/in/wifi-scripts-wpa2-only.patch:ro \
  -v "$TOP/boot/module-order.txt":/in/module-order.txt:ro -v "$IN/out/modules":/in/modules:ro \
  "$@" -v "$TOP/openwrt/.out":/out -v "$REGDB":/in/regdb:ro \
  -v "$UFI_DIR":/in/ufi-tools:ro \
  -e "KREL=$KREL" -e "VMAGIC=$VMAGIC" -e OUT="$OUT" -e "MU300_REV=$MU300_REV" \
  -e "FW_FILES=$FW_FILES" -e "FLAVOUR=$FLAVOUR" -e "VER=$VER" -e "OVERLAY_SHA=$OVERLAY_SHA" "$BASE_IMG" /bin/sh -eu -c '
# NOTE: everything down to the closing quote is ONE single-quoted string. An apostrophe anywhere
# inside -- even in a comment, where the shell would otherwise ignore it -- ends that string early
# and the outer script stops parsing. That is not hypothetical: exactly that happened to a comment
# here, and the committed script could not run at all until it was reworded.
mkdir -p /var/lock /var/run /tmp
# Every build re-fetches these from the release CDN, and the CDN intermittently drops a single
# package -- "failed to extract ...: Connection aborted" followed by "wget: exited with error 4".
# Under set -e that one flake aborts a build which had otherwise done all of its real work, which is
# what happened on 2026-10-16: two runs lost to the network, neither to anything in this script.
# Retry, rather than making the operator re-run the whole build and hope.
apk_retry() {
    i=0
    while :; do
        i=$((i + 1))
        apk "$@" && return 0
        if [ "$i" -ge 4 ]; then
            echo "apk $* failed after $i attempts" >&2
            return 1
        fi
        echo "apk $* failed (attempt $i), retrying in 5s" >&2
        sleep 5
    done
}
apk_retry update >/dev/null
apk_retry add wpad-basic-mbedtls wifi-scripts iwinfo wireless-regdb iw bash ip-full coreutils-stty >/dev/null
# Debug toolbox, baked in so the box can be debugged in the field without a feed round-trip.
# ethtool and strace are the two that were actually missed (this rootfs had neither); the rest are
# the usual reach-for-it tools. apk still works on the device (repositories.d/distfeeds.list), but
# use "apk add <pkg>" only: "apk upgrade" would pull the armsr 6.12 kernel package at this rootfs.
# resize2fs is its own OpenWrt package (base ships e2fsck only); package.sh
# copies usr/sbin/{e2fsck,resize2fs} out of the rootfs into ext4-tools.tar.
apk_retry add ethtool strace lsof iperf3 mtr socat drill usbutils htop iftop nload openssl-util resize2fs flock >/dev/null
# btattach for bluetooth-start (BlueZ H4 attach after changxing60-bt-init), plus the full
# BlueZ stack: bluetoothd on dbus gives BLE GATT and pairing, bluetoothctl comes with
# bluez-utils. No PulseAudio/ALSA: speaker/mic/voice were stripped 2026-12-21.
apk_retry add bluez-utils bluez-daemon dbus >/dev/null
# PassWall + Argon theme, matching the OpenWrt-Builder config: nftables transparent proxy,
# Xray core only. The ImmortalWrt feed build of luci-app-passwall bakes in every INCLUDE
# default (sing-box, haproxy, smartdns, geoview, shadowsocks-rust, v2ray-plugin, simple-obfs:
# roughly 30M of extra cores), so the non-Xray payloads are purged in the slimming pass
# below, the same shape as the kmod-sound-core and attendedsysupgrade purges. Kernel side
# is already there: NFT_SOCKET, NFT_TPROXY and NFT_REJECT are builtin in the 5.4 fragment.
# The kmod-nft-* packages this pulls carry 6.12 payload, removed with /lib/modules/6.*
# below; their modules.d entries name builtin modules, so kmodloader stays satisfied.
# luci-theme-argon also provides luci-app-argon-config; 91-luci-zh-cn makes it the default
# theme at first boot, bootstrap stays installed to switch back.
apk_retry add uhttpd ucode-mod-fs ucode-mod-ubus ucode-mod-uci ucode-mod-uloop ucode-mod-socket liblucihttp-ucode ca-bundle >/dev/null
apk_retry add luci-app-passwall luci-i18n-passwall-zh-cn luci-theme-argon luci-i18n-argon-config-zh-cn >/dev/null
# NestingDNS (217heidai/NestingDNS luci branch, pinned): three-layer DNS
# AdGuard Home + MosDNS + SmartDNS orchestrated by luci-app-nestingdns.
# Binaries from the feed (same versions its own CI packages); the LuCI app
# is vendored from the pinned tarball, disabled by default (enabled=0,
# takeover=0) so first boot keeps dnsmasq until the user turns it on.
apk_retry add adguardhome mosdns smartdns curl zoneinfo-asia python3-light >/dev/null
NESTINGDNS_REV=8f219eb0d7bbaa1aac01a8e6312458b245803428
NESTINGDNS_SHA256=9cb0ff07d48c6ed7486513aa21057ba099e9d86aed3b5f995539c90e8bae3da7
curl -fsL -o /tmp/nestingdns.tar.gz "https://github.com/217heidai/NestingDNS/archive/$NESTINGDNS_REV.tar.gz" || { echo "build-rootfs: nestingdns download failed" >&2; exit 1; }
echo "$NESTINGDNS_SHA256  /tmp/nestingdns.tar.gz" | sha256sum -c - >/dev/null || { echo "build-rootfs: nestingdns sha256 mismatch" >&2; exit 1; }
tar -xzf /tmp/nestingdns.tar.gz -C /tmp "NestingDNS-$NESTINGDNS_REV/luci-app-nestingdns" || { echo "build-rootfs: nestingdns extract failed" >&2; exit 1; }
cp -r "/tmp/NestingDNS-$NESTINGDNS_REV/luci-app-nestingdns/root/." /
mkdir -p /www/luci-static/resources/view/nestingdns
cp "/tmp/NestingDNS-$NESTINGDNS_REV/luci-app-nestingdns/htdocs/luci-static/resources/view/nestingdns/nestingdns.js" /www/luci-static/resources/view/nestingdns/
chmod +x /etc/init.d/nestingdns /usr/libexec/nestingdns-update /usr/libexec/nestingdns-trace /usr/libexec/nestingdns-takeover
# zh-cn catalog: no po2lmo in the rootfs; compile the .po with the repo
# lmo.py (python3-light is installed below, so use the feed python3 here
# only if present -- otherwise ship English and let the app still work).
if command -v python3 >/dev/null; then
    curl -fsL -o /tmp/lmo.py "https://raw.githubusercontent.com/217heidai/changxing60-ImmortalWrt/main/changxing60/overlay/tools/i18n/lmo.py" && \
    python3 - "/tmp/NestingDNS-$NESTINGDNS_REV/luci-app-nestingdns/po/zh_Hans/nestingdns.po" <<PYEOF || echo "build-rootfs: nestingdns zh-cn lmo skipped" >&2
import sys, re, struct
sys.path.insert(0, "/tmp")
import lmo
po = open(sys.argv[1]).read()
entries = []
for m in re.finditer(r"msgid "((?:[^"\\]|\\.)*)"\nmsgstr "((?:[^"\\]|\\.)*)"", po):
    i, s = m.group(1), m.group(2)
    if i and s:
        e = lmo.build_entry(i.encode().decode("unicode_escape"), s.encode().decode("unicode_escape"))
        if e: entries.append(e)
blob = bytes(); idx = []
for kid, vid, vb in sorted(entries):
    idx.append((kid, vid, len(blob), len(vb)))
    blob += vb + bytes(1) * ((-len(vb)) % 4)
out = blob + bytes().join(struct.pack(">IIII", *x) for x in idx) + struct.pack(">I", len(blob))
open("/usr/lib/lua/luci/i18n/nestingdns.zh-cn.lmo", "wb").write(out)
PYEOF
fi
rm -rf /tmp/nestingdns.tar.gz "/tmp/NestingDNS-$NESTINGDNS_REV" /tmp/lmo.py
test -e /usr/share/luci/menu.d/luci-app-nestingdns.json || { echo "build-rootfs: nestingdns LuCI menu missing" >&2; exit 1; }
test -x /usr/bin/AdGuardHome && test -x /usr/bin/mosdns && test -x /usr/sbin/smartdns || { echo "build-rootfs: nestingdns binaries missing" >&2; exit 1; }
# flock ships as /usr/bin/util-linux-flock; the ALTERNATIVES symlink apk
# creates is absolute, so it dangles once the rootfs is extracted elsewhere
# (package.sh cp failed on it, run #25) and on the device layout. Force a
# relative symlink; without /usr/bin/flock procd.sh and install-lock-tools break.
ln -sf util-linux-flock /usr/bin/flock
test -x /usr/bin/flock
# No interpreter, no python3 -- that has cost time twice now (a one-off check with no way to run it).
apk_retry add python3-light >/dev/null
# Muse Gadget SDK (latest, pinned): full python3 + cryptography + dbus-fast
# from the feed, SDK + websockets vendored at build time with sha256 pins.
# Adaptation lives in 217heidai/luci-muse-gadget (pinned below):
# ble_server.py dbus-fast port + raw HCI advertising, LuCI page, init script.
# the SDK dbus-python/GLib original -- ImmortalWrt has no python3-dbus/gi.
# Pairing uses its own Bluetooth; state in /etc/musegadget (kept
# across menu-6 via keep.d + the stage-script transition fallback).
# Commands run as root by owner choice.
apk_retry add python3 python3-cryptography python3-dbus-fast >/dev/null
MUSE_SDK_REV=cfb626ae3accf8a4318f892ef7febc1e2c67dc26
MUSE_SDK_SHA256=689e8fb732be66c7aa55b8b78752468edd1f1cf24ce9ae0102ebd573fc016010
WEBSOCKETS_SHA256=f7a866fbc1e97b5c617ee4116daaa09b722101d4a3c170c787450ba409f9736f
mkdir -p /usr/lib/musegadget /etc/musegadget/commands.d
chmod 700 /etc/musegadget
curl -fsL -o /tmp/muse-sdk.tar.gz "https://github.com/meta/muse-gadget-sdk/archive/$MUSE_SDK_REV.tar.gz" || { echo "build-rootfs: muse sdk download failed" >&2; exit 1; }
echo "$MUSE_SDK_SHA256  /tmp/muse-sdk.tar.gz" | sha256sum -c - >/dev/null || { echo "build-rootfs: muse sdk sha256 mismatch" >&2; exit 1; }
tar -xzf /tmp/muse-sdk.tar.gz -C /tmp "muse-gadget-sdk-$MUSE_SDK_REV/linux/src/musegadget" || { echo "build-rootfs: muse sdk extract failed" >&2; exit 1; }
cp -r "/tmp/muse-gadget-sdk-$MUSE_SDK_REV/linux/src/musegadget" /usr/lib/musegadget/
LUCI_MUSE_REV=7f0607ba1d51e6d35511443ec796e29794ac817d
LUCI_MUSE_SHA256=c244178a37850c59b566d32a7dca6716bc771b9c770a24c9abd425bca94c1588
curl -fsL -o /tmp/luci-muse.tar.gz "https://github.com/217heidai/luci-muse-gadget/archive/$LUCI_MUSE_REV.tar.gz" || { echo "build-rootfs: luci-muse-gadget download failed" >&2; exit 1; }
echo "$LUCI_MUSE_SHA256  /tmp/luci-muse.tar.gz" | sha256sum -c - >/dev/null || { echo "build-rootfs: luci-muse-gadget sha256 mismatch" >&2; exit 1; }
tar -xzf /tmp/luci-muse.tar.gz -C /tmp "luci-muse-gadget-$LUCI_MUSE_REV/files" || { echo "build-rootfs: luci-muse-gadget extract failed" >&2; exit 1; }
cp -r "/tmp/luci-muse-gadget-$LUCI_MUSE_REV/files/." /
chmod +x /usr/libexec/rpcd/musegadget /etc/init.d/musegadget
curl -fsL -o /tmp/websockets.whl "https://files.pythonhosted.org/packages/py3/w/websockets/websockets-15.0.1-py3-none-any.whl" || { echo "build-rootfs: websockets download failed" >&2; exit 1; }
echo "$WEBSOCKETS_SHA256  /tmp/websockets.whl" | sha256sum -c - >/dev/null || { echo "build-rootfs: websockets sha256 mismatch" >&2; exit 1; }
python3 -m zipfile -e /tmp/websockets.whl /usr/lib/musegadget/
rm -rf /tmp/muse-sdk.tar.gz /tmp/websockets.whl "/tmp/muse-gadget-sdk-$MUSE_SDK_REV" /tmp/luci-muse.tar.gz "/tmp/luci-muse-gadget-$LUCI_MUSE_REV"
printf "#!/bin/sh\nexport PYTHONPATH=/usr/lib/musegadget\nexport MUSEGADGET_STATE_DIR=/etc/musegadget\nexec python3 -m musegadget \"\$@\"\n" > /usr/bin/musegadget
chmod +x /usr/bin/musegadget
# BlueZ GATT MTU: Android pairing fails at the Wi-Fi step without 256.
sed -i "s/^#ExchangeMTU = 517/ExchangeMTU = 256/" /etc/bluetooth/main.conf
grep -qx "ExchangeMTU = 256" /etc/bluetooth/main.conf || { echo "build-rootfs: ExchangeMTU not set" >&2; exit 1; }
# SDK refuses a trust store holding compromised emSign roots; strip them.
python3 /usr/lib/musegadget/strip-emsign.py /etc/ssl/certs/ca-certificates.crt || { echo "build-rootfs: strip-emsign failed" >&2; exit 1; }
# ujail drops CAP_PERFMON (38), which this 5.4 kernel does not know: jailed services (dnsmasq, ntpd) crash-loop.
# Online firmware upgrades flash whole-disk armsr images: that would overwrite the eMMC, so remove them.
# Delete one package at a time: a single apk del naming a package that is not installed (owut) or is
# still depended on (procd-seccomp, the luci collection) aborts the whole transaction, and the old
# "|| true" hid exactly that -- run #31 still shipped the attendedsysupgrade LuCI entry and
# libpreload-seccomp.so. A failed del is reported here, and the payload gate after the copy below
# is the hard gate: anything left matching fails the build.
for p in procd-ujail procd-seccomp luci-app-attendedsysupgrade attendedsysupgrade-common owut; do
    if apk info -e "$p" >/dev/null 2>&1; then
        # Plain del is refused while the luci collection depends on the
        # package; --force-broken-world removes it anyway (dependents stay,
        # the collection is a metapackage). Whatever still survives is
        # payload-purged after the copy below, same shape as PassWall.
        apk del "$p" >/dev/null 2>&1 || apk del --force-broken-world "$p" >/dev/null 2>&1 || \
            echo "build-rootfs: apk del $p failed, payload purge below must remove it" >&2
    fi
done
R=/build/root; mkdir -p $R
# copy the live filesystem of this container (the OpenWrt rootfs plus packages), without runtime mounts
for e in /*; do
    case "$e" in /proc|/sys|/dev|/build|/in|/out|/tmp) continue ;; esac
    cp -a "$e" $R/
done
mkdir -p $R/proc $R/sys $R/dev $R/tmp $R/run $R/opt
# ufi-tools console payload (GPL-3.0, fetched and built host-side above):
# files/ verbatim, ufi-vroot to /usr/bin, and the mu300 lock adapter as
# lock.real behind the overlay wrapper. Modes per the plugin Makefile.
# Plugin first, overlay after: a future plugin bump shipping its own
# unisoc-modem/at or unisoc config must not silently overwrite our shims.
cp -a /in/ufi-tools/plugin/files/. $R/
cp -a /in/opt-changxing60 $R/opt/changxing60
cp -a /in/overlay/. $R/
# ufi console polls baseDeviceInfo every REFRESH_TIME (default 1 s): each
# poll spawns ufi-api and hits rpcd, measured 2026-12-18 at ~50% of one
# core (cpu7) with the page open, 0% with ufi stopped. Floor the poll
# interval at 5 s (stored 1 s settings included); gate both seds.
sed -i "s/rate_num = 1000/rate_num = 5000/" $R/usr/share/ufi-tools/www/script/utils.js
sed -i "s/return rate_num/return Math.max(5000, rate_num)/" $R/usr/share/ufi-tools/www/script/utils.js
grep -q "rate_num = 5000" $R/usr/share/ufi-tools/www/script/utils.js || { echo "build-rootfs: ufi refresh floor patch did not apply" >&2; exit 1; }
grep -q "Math.max(5000, rate_num)" $R/usr/share/ufi-tools/www/script/utils.js || { echo "build-rootfs: ufi refresh clamp patch did not apply" >&2; exit 1; }
# UFI Wi-Fi page fixes (hardware-verified 2026-12-23, plugin pin above):
# status bands must use the frontend Android codes (1=2.4G 2=5G 4=6G)
# -- the frontend maps them to its GHz select values (2/5/6) and
# submits band in GHz, which is what the channel check below uses;
# returning 5 made the band select fall back to auto and a submit then
# rewrote channel 36 to auto. WPA3/SAE and OWE kill vendor hostapd
# (sae-mixed verified down), 6 GHz and 160 MHz do not exist on this
# radio: reject them in the backend instead of writing UCI that breaks
# the hotspot. hidden/maxassoc already write UCI and netifd turns them
# into ignore_broadcast_ssid/max_num_sta; no patch needed there. The
# frontend also forced bandwidth back to 80 on any fixed-channel pick,
# undoing the 40 MHz power default; keep the current value instead.
# q is a single quote without writing one (see the docker string note).
q=$(printf "\047")
hs=$R/usr/share/ucode/ufi_tools/hotspot.uc
sed -i "s/? ${q}5${q} : (band_raw == ${q}6g${q} ? ${q}6${q} : ${q}2${q})/? ${q}2${q} : (band_raw == ${q}6g${q} ? ${q}4${q} : ${q}1${q})/" $hs
sed -i "s/bands: \[${q}2${q}\]/bands: [${q}1${q}]/" $hs
sed -i "s/if (s == ${q}wpa3-transition${q}) return ${q}sae-mixed${q};/if (s == ${q}wpa3-transition${q}) return null;/" $hs
sed -i "s/if (s == ${q}wpa3${q}) return ${q}sae${q};/if (s == ${q}wpa3${q}) return null;/" $hs
sed -i "s/if (s == ${q}owe${q} || s == ${q}owe-transition${q}) return ${q}owe${q};/if (s == ${q}owe${q} || s == ${q}owe-transition${q}) return null;/" $hs
# Reject paths answer 400 naming the field, and nothing else: a ucode
# cursor set only stages in the in-memory copy, commit is what writes,
# so a bare return leaks no delta. The old c.revert calls did the
# opposite of protecting anyone: revert discards the whole staged
# wireless delta in /tmp/.uci, including changes another session had
# staged and not yet committed. Band any/bridged and bandwidth
# auto/320 used to be silently ignored (the form always submits both
# fields, so a silent keep looked like success); they are refused
# explicitly now, same as 6 GHz and 160 MHz, and the user picks a
# value this radio has. Channel is range-checked against the band it
# will run on: the submitted band when present, else the current UCI
# band (a stored 6g band rejects every fixed channel until band 2 or
# 5 is submitted with it). 5 GHz set is the non-DFS channels only
# (36-48, 149-165): this build is wifi-scripts-no-dfs and DFS
# channel behaviour on the vendor hostapd is unverified, so 52-144
# reject by name like 32/169/173/177. The passphrase
# anchor is its 8~63 text. Channel/bandwidth blocks are exists()-
# guarded in the plugin, so a partial update omitting them is fine.
sed -i "s/else if (b == ${q}6${q}) { c.set(${q}wireless${q}, radio, ${q}band${q}, ${q}6g${q}); changed = true; }/else if (b == ${q}6${q}) return ctx.error(${q}band: 6GHz unsupported${q}, 400); else return ctx.error(${q}band: unsupported band value ${q} + b, 400);/" $hs
sed -i "s/let ch = lc(trim(${q}${q} + body.channel));/let ch = lc(trim(${q}${q} + body.channel)); let curband = lc(c.get(${q}wireless${q}, radio, ${q}band${q}) || ${q}5g${q}); let effb = exists(body, ${q}band${q}) ? lc(${q}${q} + body.band) : (curband == ${q}2g${q} ? ${q}2${q} : (curband == ${q}6g${q} ? ${q}6${q} : ${q}5${q}));/" $hs
sed -i "s#if (ch == ${q}auto${q} || match(ch, /\^\[0-9\]+\$/)) {#if (ch != ${q}auto${q} \&\& !(match(ch, /^[0-9]+\$/) \&\& ((effb == ${q}2${q} \&\& int(ch) >= 1 \&\& int(ch) <= 14) || (effb == ${q}5${q} \&\& ch in [${q}36${q}, ${q}40${q}, ${q}44${q}, ${q}48${q}, ${q}149${q}, ${q}153${q}, ${q}157${q}, ${q}161${q}, ${q}165${q}])))) return ctx.error(${q}channel: invalid channel ${q} + ch + ${q} for band ${q} + effb, 400); if (true) {#" $hs
sed -i "s/let bw = lc(trim(${q}${q} + body.max_bandwidth));/let bw = lc(trim(${q}${q} + body.max_bandwidth)); if (bw == ${q}160${q} || bw == ${q}320${q}) return ctx.error(${q}max_bandwidth: ${q} + bw + ${q}MHz unsupported${q}, 400); if (!(bw in [${q}20${q}, ${q}40${q}, ${q}80${q}])) return ctx.error(${q}max_bandwidth: unsupported value ${q} + bw, 400);/" $hs
sed -i "s/if (bw in \[${q}20${q}, ${q}40${q}, ${q}80${q}, ${q}160${q}\])/if (bw in [${q}20${q}, ${q}40${q}, ${q}80${q}])/" $hs
sed -i "s/if (!enc) return ctx.error(\(.*\), 400);/if (!enc) return ctx.error(${q}security: ${q} + \1, 400);/" $hs
sed -i "s/return ctx.error(\(.*8~63.*\), 400);/return ctx.error(${q}passphrase: ${q} + \1, 400);/" $hs
sed -i "s/else return ctx.error(\(${q}[^${q}]*${q}\), 400);/else return ctx.error(${q}country: ${q} + \1, 400);/" $hs
sed -i "s/maxBandwidth.value = ${q}80${q}/maxBandwidth.value = maxBandwidth.value/" $R/usr/share/ufi-tools/www/script/main.js
grep -q "band_raw == ${q}6g${q} ? ${q}4${q} : ${q}1${q}" $hs || { echo "build-rootfs: ufi hotspot band code patch did not apply" >&2; exit 1; }
grep -q "bands: \[${q}1${q}\]" $hs || { echo "build-rootfs: ufi hotspot default band patch did not apply" >&2; exit 1; }
grep -q "wpa3-transition${q}) return null" $hs || { echo "build-rootfs: ufi hotspot sae reject patch did not apply" >&2; exit 1; }
grep -q "wpa3${q}) return null" $hs || { echo "build-rootfs: ufi hotspot wpa3 reject patch did not apply" >&2; exit 1; }
grep -q "owe-transition${q}) return null" $hs || { echo "build-rootfs: ufi hotspot owe reject patch did not apply" >&2; exit 1; }
grep -q "band: 6GHz unsupported" $hs || { echo "build-rootfs: ufi hotspot 6g reject patch did not apply" >&2; exit 1; }
grep -q "band: unsupported band value" $hs || { echo "build-rootfs: ufi hotspot band reject patch did not apply" >&2; exit 1; }
grep -q "channel: invalid channel" $hs || { echo "build-rootfs: ufi hotspot channel check patch did not apply" >&2; exit 1; }
grep -q "MHz unsupported" $hs || { echo "build-rootfs: ufi hotspot bandwidth reject patch did not apply" >&2; exit 1; }
grep -q "max_bandwidth: unsupported value" $hs || { echo "build-rootfs: ufi hotspot bandwidth value patch did not apply" >&2; exit 1; }
grep -q "security: ${q} +" $hs || { echo "build-rootfs: ufi hotspot security field patch did not apply" >&2; exit 1; }
grep -q "passphrase: ${q} +" $hs || { echo "build-rootfs: ufi hotspot passphrase field patch did not apply" >&2; exit 1; }
grep -q "country: ${q} +" $hs || { echo "build-rootfs: ufi hotspot country field patch did not apply" >&2; exit 1; }
grep -q "c.revert" $hs && { echo "build-rootfs: ufi hotspot must not revert staged wireless delta" >&2; exit 1; }
grep -q "maxBandwidth.value = maxBandwidth.value" $R/usr/share/ufi-tools/www/script/main.js || { echo "build-rootfs: ufi bandwidth keep patch did not apply" >&2; exit 1; }
# The country/maxBandwidth seds must hit exactly one site each: a
# plugin update adding a second else-return error or bandwidth
# reset would silently mislabel/neutralise it.
[ "$(grep -c "country: ${q} +" $hs)" = 1 ] || { echo "build-rootfs: ufi country field patch hit != 1 site" >&2; exit 1; }
[ "$(grep -c "maxBandwidth.value = maxBandwidth.value" $R/usr/share/ufi-tools/www/script/main.js)" = 1 ] || { echo "build-rootfs: ufi bandwidth keep patch hit != 1 site" >&2; exit 1; }
# Preset charge-control panel (overlay script, defaults 80% stop / 70%
# resume matching charge-cap/charge-floor): load it from index.html so
# no plugin import is needed. Gate the injection and the defaults.
sed -i "s|</body>|<script src=\"script/changxing60-charge.js\"></script><script src=\"script/changxing60-reboot.js\"></script><script src=\"script/changxing60-band.js\"></script><script src=\"script/changxing60-cell.js\"></script></body>|" $R/usr/share/ufi-tools/www/index.html
grep -q "changxing60-charge.js" $R/usr/share/ufi-tools/www/index.html || { echo "build-rootfs: charge panel injection did not apply" >&2; exit 1; }
grep -q "changxing60-reboot.js" $R/usr/share/ufi-tools/www/index.html || { echo "build-rootfs: reboot panel injection did not apply" >&2; exit 1; }
grep -q "changxing60-band.js" $R/usr/share/ufi-tools/www/index.html || { echo "build-rootfs: band autocheck injection did not apply" >&2; exit 1; }
grep -q "changxing60-cell.js" $R/usr/share/ufi-tools/www/index.html || { echo "build-rootfs: cell list injection did not apply" >&2; exit 1; }
grep -q "__cx60Cell" $R/usr/share/ufi-tools/www/script/changxing60-cell.js || { echo "build-rootfs: cell list script missing" >&2; exit 1; }
grep -q "cx60reboot_btn" $R/usr/share/ufi-tools/www/script/changxing60-reboot.js || { echo "build-rootfs: reboot panel script missing" >&2; exit 1; }
grep -q "cx60chg_floor.*value=.70" $R/usr/share/ufi-tools/www/script/changxing60-charge.js || { echo "build-rootfs: charge panel default floor missing" >&2; exit 1; }
test "$(cat $R/opt/changxing60/charge-cap)" = 800 || { echo "build-rootfs: charge-cap default not 800" >&2; exit 1; }
test "$(cat $R/opt/changxing60/charge-floor)" = 700 || { echo "build-rootfs: charge-floor default not 700" >&2; exit 1; }
# Seed files whose absence or wrong content only shows up on the device:
# panel-idle 60 is the approved auto-off default (0 means never; deleting
# the file on the device is not off, the next menu-6 update restores this
# seed), and lock-state mode 4g is the approved default network mode
# (the lock wrapper writes mode=auto on reset, so a reset survives
# upgrades; only a virgin or file-less root gets this seed back).
test "$(cat $R/etc/changxing60/panel-idle)" = 60 || { echo "build-rootfs: panel-idle seed not 60" >&2; exit 1; }
test "$(cat $R/etc/unisoc-modem/lock-state.d/mode)" = 4g || { echo "build-rootfs: lock mode seed not 4g" >&2; exit 1; }
cp /in/ufi-tools/ufi-vroot $R/usr/bin/ufi-vroot; chmod 755 $R/usr/bin/ufi-vroot
mkdir -p $R/usr/libexec/unisoc-modem $R/usr/share/unisoc-modem $R/etc/ufi-tools/uploads
cp /in/ufi-tools/lock.real $R/usr/libexec/unisoc-modem/lock.real
cp /in/ufi-tools/lib.sh $R/usr/share/unisoc-modem/lib.sh
# License texts ship with the firmware: the plugin is GPL-3.0 and its
# Makefile installs no license; take it from the plugin tree root.
mkdir -p $R/usr/share/doc/ufi-tools
for f in LICENSE LICENSE.md COPYING COPYING.md; do
    if [ -f /in/ufi-tools/plugin/$f ]; then cp /in/ufi-tools/plugin/$f $R/usr/share/doc/ufi-tools/LICENSE; break; fi
done
test -e $R/usr/share/doc/ufi-tools/LICENSE || { echo "build-rootfs: ufi-tools LICENSE not found in plugin tree" >&2; exit 1; }
chmod 755 $R/etc/init.d/ufi-tools $R/etc/uci-defaults/95-ufi-tools \
    $R/usr/libexec/ufi-tools/daemon.uc $R/usr/libexec/ufi-tools/vroot-mgr \
    $R/usr/share/ufi-tools/www/cgi-bin/ufi-api \
    $R/usr/libexec/unisoc-modem/at $R/usr/libexec/unisoc-modem/lock \
    $R/usr/libexec/unisoc-modem/lock.real
# guarded globs: a plugin bump removing one of these directories must not
# abort the build on a literal unmatched pattern under set -e
for d in $R/usr/libexec/ufi-tools/shims $R/usr/libexec/ufi-tools/bin $R/usr/libexec/ufi-tools/bionic/bin; do
    if [ -d "$d" ]; then chmod 755 "$d"/* 2>/dev/null || true; fi
done
chmod 600 $R/etc/config/ufi_tools
# The mode bit is the entire interface for anything invoked by path, and it is the one property of a
# script that nobody reads. On 2026-10-16 six of these were committed 644 while every caller reached
# them by path -- net-split (from uci-defaults, so the hotspot never got a firewall zone and no
# client could get an address), hotspot-watch and charge-fix (procd instances in changxing60-post, so
# neither ever ran), quiet-console (changxing60-hw), and /etc/init.d/changxing60-ndp from the overlay
# itself (so ndp-learn never routed the carrier prefix to the hotspot). Every one of those failures was
# silent. `cp -a` reproduces the mode faithfully, so set it here instead of trusting the tree:
# everything with a shebang under /opt/changxing60/bin, and every init script, is executable.
for f in $R/opt/changxing60/bin/*; do
    if [ -f "$f" ] && [ "$(head -c 2 "$f" 2>/dev/null)" = "#!" ]; then chmod 755 "$f"; fi
done
# guarded: under `set -e` an unmatched glob reaches chmod as a literal path and would abort the build
for d in $R/etc/init.d $R/etc/uci-defaults; do
    [ -d "$d" ] && { chmod 755 "$d"/* 2>/dev/null || true; }
done
# Apply the rootfs patches (mounted above). They modify files installed by the
# apk packages (fw4.uc, wifi hostapd.uc, sbin/fw4), so they go on after the
# filesystem and overlay are copied into $R. Each patch is verified by a marker
# grep: a patch that no longer applies fails the build instead of silently
# shipping an unpatched image.
apk_retry add patch >/dev/null
patch --batch --fuzz=0 -d $R -p1 -i /in/fw4-sipa-offload.patch
grep -q unisoc-flowtable-ports-v1 $R/usr/share/ucode/fw4.uc || { echo "fw4 patch not applied" >&2; exit 1; }
patch --batch --fuzz=0 -d $R -p1 -i /in/fw4-old-kernel-flowtable.patch
grep -q drop_old_flowtable $R/sbin/fw4 || { echo "fw4 flowtable patch not applied" >&2; exit 1; }
patch --batch --fuzz=0 -d $R -p1 -i /in/wifi-scripts-no-dfs.patch
grep -q "device_no_dfs(config);" $R/usr/share/ucode/wifi/hostapd.uc || { echo "wifi-scripts DFS patch not applied" >&2; exit 1; }
patch --batch --fuzz=0 -d $R -p1 -i /in/wifi-scripts-wpa2-only.patch
grep -q "mu300_sae_refused(k, interface.config)" $R/usr/share/ucode/wifi/hostapd.uc || { echo "wifi-scripts WPA2-only patch not applied" >&2; exit 1; }
# LuCI architecture comes from /sbin/cpuinfo, which only reads the model name
# line of /proc/cpuinfo; the vendor 5.4 kernel has none, so it showed "?".
sed -i "s/cpu_arch=\"?\"/cpu_arch=\"Unisoc Tanggula T760 (UMS9620) Cortex-A76\/A55\"/" $R/sbin/cpuinfo
grep -q "UMS9620" $R/sbin/cpuinfo || { echo "cpuinfo arch patch not applied" >&2; exit 1; }
# Flow offload rebuild: fw4 reload makes a br-only flowtable with no offload
# rule on this build (measured 2026-12-18), so flowtable-on.sh builds the
# table and rule itself. Connector pushes can drop the exec bit; restore it.
chmod 755 $R/etc/flowtable-on.sh $R/etc/hotplug.d/iface/99-flowtable $R/etc/firewall.flowtable
grep -q "flow offload @ft" $R/etc/flowtable-on.sh || { echo "flowtable-on offload rule missing" >&2; exit 1; }
# Bare fw4 reload (no iface hotplug) also resets the table; the script
# include registered in uci-defaults must point at the shipped wrapper.
grep -q "flowtable-on.sh" $R/etc/firewall.flowtable || { echo "firewall.flowtable wrapper missing" >&2; exit 1; }
grep -q "firewall.flowtable.path=./etc/firewall.flowtable." $R/etc/uci-defaults/90-changxing60 || { echo "flowtable fw4 include not registered in uci-defaults" >&2; exit 1; }
# Cron never runs on this rootfs, so the per-minute charge-fix/flowtable
# patrol must be the procd minuteloop instance in changxing60-post.
grep -q "procd_open_instance minuteloop" $R/etc/init.d/changxing60-post || { echo "minute-loop instance missing in changxing60-post" >&2; exit 1; }
# On-device debugging tools. The canonical copies live in the repo tools/ directory; these are the
# ones that run ON the box (busybox ash), as opposed to the host-side helpers that drive it over
# ssh/adb. /opt/changxing60/bin is already on PATH via /etc/profile.d/changxing60.sh, so they are reachable by
# bare name. changxing60-diag.sh is the front door: one read-only snapshot for when the WAN dies again.
# net-v6-client-test.sh is included with its hazard warning intact -- it has panicked this kernel.
for t in changxing60-diag.sh changxing60-cp-reset.sh changxing60-wedge-watch.sh changxing60-wan-keepalive.sh \
         net-down-test.sh net-scope-test.sh net-v6-client-test.sh modem-ioctl; do
    [ -e /in/tools/$t ] || { echo "debug tool missing: tools/$t" >&2; continue; }
    cp /in/tools/$t $R/opt/changxing60/bin/$t && chmod 755 $R/opt/changxing60/bin/$t
done
echo "debug tools: $(ls $R/opt/changxing60/bin | wc -l) files in /opt/changxing60/bin"
mv $R/sbin/sysupgrade $R/sbin/sysupgrade.openwrt && mv $R/usr/libexec/changxing60-sysupgrade $R/sbin/sysupgrade
# The wrapper is the only thing refusing whole-disk sysupgrade images;
# an overlay copy that lost its exec bit (GitHub API edits store 644)
# shipped it dead. Set the mode here and gate both halves.
chmod 755 $R/sbin/sysupgrade $R/sbin/sysupgrade.openwrt
{ test -f $R/sbin/sysupgrade && test ! -L $R/sbin/sysupgrade && test -x $R/sbin/sysupgrade &&
  test -x $R/sbin/sysupgrade.openwrt &&
  grep -q "sysupgrade is disabled on the changxing60" $R/sbin/sysupgrade; } 2>/dev/null || { echo "build-rootfs: sysupgrade wrapper missing, not executable, or not the changxing60 wrapper" >&2; exit 1; }
M=$R/lib/modules/$KREL; mkdir -p $M
cp /in/modules/*.ko $M/          # ubox kmodloader expects the modules flat in /lib/modules/<release>/
for f in modules.builtin modules.builtin.modinfo; do [ -e /in/$f ] && cp /in/$f $M/; done
test ! -L $R/lib && test ! -L $R/lib/firmware || { echo "build-rootfs: lib/firmware path is a symlink in image" >&2; exit 1; }
mkdir -p $R/lib/firmware
# Copy exactly the eight gated files, not the whole staging dir: the
# sha256 manifest, README and any stray file in $IN/firmware are build
# inputs, not firmware, and must not ship in /lib/firmware.
[ -n "${FW_FILES:-}" ] || { echo "build-rootfs: FW_FILES not passed into the container" >&2; exit 1; }
for f in $FW_FILES; do
    rm -f $R/lib/firmware/$f
    cp /in/firmware/$f $R/lib/firmware/$f
done
# rm first, like the eight above: cp through a symlinked
# regulatory.db in the base/overlay tree writes to its target and
# ships the link.
rm -f $R/lib/firmware/regulatory.db $R/lib/firmware/regulatory.db.p7s
cp /in/regdb/regulatory.db /in/regdb/regulatory.db.p7s $R/lib/firmware/
for f in regulatory.db regulatory.db.p7s; do
    test -f $R/lib/firmware/$f && test ! -L $R/lib/firmware/$f && test -s $R/lib/firmware/$f || { echo "build-rootfs: regulatory database missing, empty or not a regular file in image: lib/firmware/$f" >&2; exit 1; }
done
# The host side gated these eight in $IN/firmware; re-gate what actually
# landed in the image, so a mount or copy that dropped one fails here
# instead of shipping a /lib/firmware with only regulatory.db in it.
fw_included=0
for f in $FW_FILES; do
    test -f $R/lib/firmware/$f && test ! -L $R/lib/firmware/$f && test -s $R/lib/firmware/$f || { echo "build-rootfs: vendor firmware missing, empty or not a regular file in image: lib/firmware/$f" >&2; exit 1; }
    fw_included=$((fw_included + 1))
done
echo "vendor firmware included: $fw_included/8 in /lib/firmware"
if [ -d /in/android-subset ]; then
    mkdir -p $R/opt/changxing60/android && cp -a /in/android-subset/. $R/opt/changxing60/android/
    mv $R/opt/changxing60/android/dev/__properties__ $R/opt/changxing60/android/dev-properties && rmdir $R/opt/changxing60/android/dev
fi
[ -d /in/android-gpu-subset ] && cp -a /in/android-gpu-subset/. $R/opt/changxing60/android/
# Internal-panel display stack: six external modules built by kernel/build-internal-display.sh
# (sprd-drm, sprd-vpu-pd, pwm-sprd, unisoc-iommu, zte_lcdbl_vsp_vsn, trusty-ipc) that are NOT part
# of the 109-module boot set, plus the status-page binary. They load at S18 from
# /opt/changxing60/bin/display-modules, not at boot, so a broken panel cannot stop the device booting.
if [ -d /in/display ]; then
    # Copy exactly the four external modules, by name: copying the
    # whole directory let a stray or stale .ko in out/display
    # overwrite a boot-set module of the same name in $M (the six-
    # module gate below then checked the impostor), and shipped
    # anything else that happened to be in the directory.
    for ko in /in/display/*.ko; do
        [ -e "$ko" ] || continue
        b=${ko##*/}
        case " sprd-drm.ko sprd-vpu-pd.ko pwm-sprd.ko trusty-ipc.ko " in
            *" $b "*) ;;
            *) echo "build-rootfs: unexpected module in display dir: $b (only sprd-drm/sprd-vpu-pd/pwm-sprd/trusty-ipc come from there)" >&2; exit 1 ;;
        esac
        test ! -e $M/$b || { echo "build-rootfs: display module $b would overwrite the boot-set module in $M" >&2; exit 1; }
        cp "$ko" $M/
    done
fi
[ -e /in/display ] && echo "display modules: $(ls /in/display/*.ko | wc -l)"
# The six-module hard gate runs after the slimming pass below, with
# the audio gate: gating here, before slimming, could not see a
# slimming entry that removes a display module.
for b in changxing60-screen keyinject wifimac cxpick cxnow; do
    [ -e /in/screen-tools/$b ] || { echo "build-rootfs: screen tool missing from mount: $b" >&2; exit 1; }
    cp /in/screen-tools/$b $R/usr/bin/$b; chmod 755 $R/usr/bin/$b
done
# Panel ShellCrash scripts the UI execs by absolute path; hard gate, the
# conditional copy is how they silently never shipped.
for s in changxing60-sc-pick changxing60-sc-refresh changxing60-sc-update changxing60-sc-test; do
    [ -s /in/tools/screen-ui/$s.sh ] || { echo "build-rootfs: panel script missing: tools/screen-ui/$s.sh" >&2; exit 1; }
    cp /in/tools/screen-ui/$s.sh $R/usr/bin/$s; chmod 755 $R/usr/bin/$s
done
[ -e /in/cltest ] && { mkdir -p $R/opt/changxing60/android/system/bin; cp /in/cltest $R/opt/changxing60/android/system/bin/cltest; chmod 755 $R/opt/changxing60/android/system/bin/cltest; }
[ -e /in/logdw ] && { cp /in/logdw $R/opt/changxing60/bin/logdw; chmod 755 $R/opt/changxing60/bin/logdw; }
# /in/tools is already bind-mounted read-only above, so this needs no new -v. Built by tools/modem/build.sh.
[ -e /in/tools/modem/changxing60-modemd ] && { cp /in/tools/modem/changxing60-modemd $R/opt/changxing60/bin/changxing60-modemd; chmod 755 $R/opt/changxing60/bin/changxing60-modemd; }
[ -e /in/bt-init ] && { cp /in/bt-init $R/opt/changxing60/bin/changxing60-bt-init; chmod 755 $R/opt/changxing60/bin/changxing60-bt-init; }
# full static busybox for the tools OpenWrt busybox leaves out (od, timeout, mountpoint, losetup, rfkill, telnetd;
# stat for mobile-data radio_busy_fresh lock-mtime fallback)
if [ -e /in/busybox ]; then
    cp /in/busybox $R/opt/changxing60/bin/busybox; chmod 755 $R/opt/changxing60/bin/busybox
    mkdir -p $R/opt/changxing60/busybox-bin
    for a in od timeout losetup telnetd getty stat rfkill mountpoint; do
        chroot $R /bin/sh -c "command -v $a" >/dev/null 2>&1 && continue
        ln -sf ../bin/busybox $R/opt/changxing60/busybox-bin/$a
    done
fi
mkdir -p $R/etc/changxing60
# The rootfs is assembled in a container, so /etc/resolv.conf is whatever Docker bind-mounted
# there: "nameserver 10.255.255.254", the Docker resolver. That address means nothing on the
# device, and the failure hides well -- dnsmasq still answers LAN clients from its own upstreams
# (/tmp/resolv.conf.d/resolv.conf.auto), so only lookups that originate ON the router break
# (apk update, LuCI package installs, curl). OpenWrt keeps /etc/resolv.conf as a symlink that
# netifd fills in.
ln -sfn /tmp/resolv.conf $R/etc/resolv.conf
# Same Docker injection for /etc/hosts and /etc/hostname: the copy above
# took the build container entries (container id as hostname, its
# bridge IP in hosts) into the image. Reset both to the OpenWrt/device
# defaults; uci-defaults sets system.hostname to changxing60 at boot
# and 95-changxing60 appends it to the localhost line.
rm -f $R/etc/hosts $R/etc/hostname
printf "127.0.0.1 localhost\n::1 localhost ip6-localhost ip6-loopback\nff02::1 ip6-allnodes\nff02::2 ip6-allrouters\n" > $R/etc/hosts
echo changxing60 > $R/etc/hostname
grep -qx "127.0.0.1 localhost" $R/etc/hosts || { echo "build-rootfs: etc/hosts default not written" >&2; exit 1; }
grep -qx changxing60 $R/etc/hostname || { echo "build-rootfs: etc/hostname default not written" >&2; exit 1; }
# enable the services (rc.common "enable" needs ubus, which is not running in the build container).
# Globbed, not listed by hand: the hand-written list silently left a script out of rc.d, and a service
# that is installed but never enabled does not fail -- it just never runs. (changxing60-power, added
# 2026-10-15, was absent from the old list and would have been dead on arrival.)
for f in $R/etc/init.d/changxing60-*; do
    s=${f##*/}
    # Bluetooth ships but does not autostart: paused 2026-12-21 after the
    # WCN SDIO crash on bt-init, stack retained for when it reopens. No
    # rc.d link by default; enabling is manual (see the BlueZ gate below).
    [ "$s" = changxing60-bluetooth ] && continue
    # Parse START the way the shell would read it: the LAST START=
    # assignment is the value rc.common sees, so validate that line and
    # only that line. Taking the last numeric line instead let a later
    # START=abc (or START=$OTHER) ship with the earlier number linked
    # while the script itself ran with the later value. Spaces, double
    # quotes, a trailing comment or a CR are legitimate; anything else
    # yields empty and fails below.
    last=$(grep "^[[:space:]]*START=" "$f" | tail -n 1)
    # Exactly two digits: rc.d links are S<nn><name>, a 1- or 3-digit START sorts wrong.
    n=$(printf "%s\n" "$last" | sed -n "s/^[[:space:]]*START=[[:space:]]*\"\?\([0-9][0-9]\)\"\?[[:space:]]*\(#.*\)\?$/\1/p")
    case "$n" in
        ""|*[!0-9]*)
            echo "build-rootfs: $s has no two-digit START=, it would ship disabled" >&2
            exit 1 ;;
    esac
    ln -sf ../init.d/$s $R/etc/rc.d/S$n$s
done
# Enable gate: every changxing60 init script must have exactly one rc.d
# link and it must point at that init script. A bare ls S*$s passed with
# duplicate links (service started twice, or at a stale priority), a
# regular file, or a link to some other script.
for f in $R/etc/init.d/changxing60-*; do
    s=${f##*/}
    [ "$s" = changxing60-bluetooth ] && continue   # ships disabled, see above
    set -- $R/etc/rc.d/S*$s
    if [ $# -ne 1 ] || [ ! -L "$1" ] || [ "$(readlink "$1")" != "../init.d/$s" ]; then
        echo "build-rootfs: $s must have exactly one rc.d link to ../init.d/$s (found: $*)" >&2
        exit 1
    fi
done
# Shutdown hook: the glob above only makes S links, but procd runs K links
# at shutdown. changxing60-shutdown (STOP=01) must run first there: plain
# poweroff cuts only the AP rail and CP/WCN can drain ~10% overnight, so
# its stop() shuts the modem stack/WiFi/BT down before the PMIC cut.
ln -sf ../init.d/changxing60-shutdown $R/etc/rc.d/K01changxing60-shutdown
[ "$(readlink $R/etc/rc.d/K01changxing60-shutdown)" = "../init.d/changxing60-shutdown" ] || { echo "build-rootfs: K01 shutdown hook link missing" >&2; exit 1; }
grep -q "AT+SFUN=5" $R/opt/changxing60/bin/changxing60-off || { echo "build-rootfs: changxing60-off missing or lost CP shutdown" >&2; exit 1; }
for k in "timeout 5 /opt/changxing60/bin/modem-ioctl stop" "echo 1 >/sys/devices/virtual/misc/wcn/devices/shutting_down" "echo 0 >/sys/class/rtc/rtc0/wakealarm"; do grep -qF "$k" $R/opt/changxing60/bin/changxing60-off || { echo "build-rootfs: changxing60-off lost $k" >&2; exit 1; }; done
grep -q "changxing60-off hook" $R/etc/init.d/changxing60-shutdown || { echo "build-rootfs: shutdown hook does not call changxing60-off" >&2; exit 1; }
# Bare reboot must mark /tmp/cx60-rebooting or the hook runs all-off on
# reboot too; /usr/sbin precedes /sbin in PATH so the wrapper shadows
# busybox reboot. Gate on the exec line, not a comment.
chmod +x $R/usr/sbin/reboot
grep -qF "exec /sbin/reboot" $R/usr/sbin/reboot && [ -x $R/usr/sbin/reboot ] || { echo "build-rootfs: reboot wrapper missing/not executable" >&2; exit 1; }
# no kernel of its own: OpenWrt kmods (6.12) and grub are unused on this device.
# Never the vendor release: on a 6.x vendor kernel the glob would delete
# the modules copied in above.
for d in $R/lib/modules/6.*; do
    [ -e "$d" ] || [ -L "$d" ] || continue
    [ "${d##*/}" = "$KREL" ] || rm -rf "$d"
done
rm -rf $R/boot
# Slimming pass (2026-12-13 audit, tier 1): payload nothing on this hotspot references.
# Modules are removed here, downstream of the kernel job, so check-parity (which runs in the
# kernel job against the full module set) is unaffected. NFS/CIFS clients and server, kheaders
# (BPF), spare TCP congestion modules, and assorted unreferenced vendor modules: about 9M.
# spi-sprd: only the removed touch stack loaded it (module-order carries spi-sprd-adi, the PMIC
# bus, which stays); slimming it is parity-safe, unlike a fragment off.
# Batch A (2026-12-23, ~1.2M): never loaded on the hotspot (166 shipped vs 119 loaded on #118)
# and no shipped .ko depends on them (depends= scan; only sc2355_sdio_wlan -> sprd_wlan, both
# cut). Alt WLAN pair (combo driver is the loaded one), IMS bridge, SIM APDU, trusty TUI,
# sharkl3 display domain (wrong SoC), top-dvfs/pmic-smpl/net-helper/pwm_bl/i2c-sprd-hw,
# sprd autotest core/gpio/pinctrl, lzo pair (zram depends only on zsmalloc).
# GNSS three ko (2026-12-23 rename+reboot verified: hostapd/screen/WAN OK without them,
# ~83KiB). gnssmodem.bin firmware stays: WCN downloads it at start, missing it wedges WiFi.
for m in kheaders cifs nfs nfsd nfsv2 nfsv3 nfsv4 sunrpc auth_rpcgss rpcsec_gss_krb5 \
         dns_resolver lockd grace tcp_bic tcp_htcp tcp_westwood md4 virtio_crypto spidev \
         usblp ifb cpufreq_userspace leds-sc27xx-keypad sprd_npu_cooling \
         sprd_typec_displayport mipi_driver sprd_mipi zlog_test_dlkm \
         audio_mem agdsp_access mcdt_hw_r2p0 saudio \
         snd-soc-sprd-card snd-soc-sprd-codec-ump9620-power-dev snd-soc-sprd-dummy-codec snd-soc-unisoc-dp-codec \
         sprd_apipe sprd-platform-pcm-routing voice_trigger_node snd-soc-sprd-codec-ump9620 \
         snd-soc-sprd-codec-ump9620-power snd-soc-sprd-tdm snd-soc-sprd-vaudio audio_sipc \
         voice_trigger_irq snd-soc-sprd-dai snd-soc-sprd-pdm-r2p0 snd-soc-sprd-vbc-v4 \
         sprd-dmaengine-pcm audio-dsp-dump audio-pipe sprd-compr-2stage-dma \
         sprd_audcp_boot sprd_audcp_dvfs snd-soc-sprd-vbc-fe snd-soc-sprd-pa-ucp1301 \
         snd-soc-aw883xx zte_tpd lcd_state_notify sc27xx-vibra \
         leds-sc27xx-bltc mali_kbase sprd_gpu_cooling smartpa_stat asix ax88179_178a spi-sprd; do
    # Old list: some names (audio_mem et al.) are already absent from the
    # shipped module set, so rm -f; absence is not an error here.
    rm -f $M/$m.ko
done
# 2026-12-23 additions (7+17+3): gated, a typo/renamed module must fail
# the build here, not silently ship. Exact $M/<name>.ko path, so generic
# names (core/gpio/pinctrl) can only match their own file.
for m in sensorhub ion_ipc_trusty ion_cma_heap ledtrig-pattern zte_stats_info misc_sprd_uid sprd_map \
         sc2355_sdio_wlan sprd_wlan ims_bridge ims_bridge_t sprd_apdu_r3p0 trusty-tui \
         sprd_disp_pm_domain_sharkl3 sprd-top-dvfs sprd_pmic_smpl sprd_net_helper pwm_bl \
         i2c-sprd-hw core gpio pinctrl lzo lzo-rle \
         gnss_common_ctl_all gnss_dbg gnss_pmnotify_ctl; do
    [ -f $M/$m.ko ] || { echo "slim: $m.ko not found in $M (typo or kernel rename?)" >&2; exit 1; }
    rm $M/$m.ko
done
# ALSA UCM/card configs are all PC sound cards (the sprd card has no UCM profile), usb.ids only
# names devices for lsusb, and bluetooth-start uses btattach alone out of bluez-utils.
rm -rf $R/usr/share/alsa/ucm2 $R/usr/share/alsa/cards $R/usr/share/hwdata/usb.ids
for b in hcidump hcitool hciconfig bdaddr ciptool rctest bluemoon l2test rfcomm l2ping hex2hcd hciattach; do
    rm -f $R/usr/bin/$b
done
# PassWall non-Xray cores (see the apk add above): purge the payload, keep the apk db
# entries so the solver stays consistent on the device. OpenWrt-Builder enables Xray only;
# passwall scripts only reach for these binaries when a node of that type is selected.
for p in sing-box haproxy smartdns geoview shadowsocks-rust-sslocal shadowsocks-rust-ssserver \
         v2ray-plugin simple-obfs-client; do
    # A core the feed stopped installing must fail here, not purge nothing
    # and pass: apk info -e first, then the file list to a temp file (a
    # pipeline into while would swallow an apk failure, no pipefail in ash).
    apk info -e "$p" >/dev/null 2>&1 || { echo "build-rootfs: passwall core package $p not installed, purge list is stale" >&2; exit 1; }
    apk info -L "$p" > /tmp/apk-files.txt
    while read -r f; do
        case "$f" in lib/apk/*) continue ;; esac
        # A file list entry must stay under $R: an absolute or .. path,
        # or a symlinked intermediate component, would purge host files.
        case "$f" in /*|..|../*|*/..|*/../*)
            echo "build-rootfs: apk file list escapes rootfs: $f" >&2; exit 1 ;;
        esac
        _p= _rest=$f
        while case "$_rest" in */*) true ;; *) false ;; esac; do
            _p=${_p:+$_p/}${_rest%%/*}; _rest=${_rest#*/}
            if [ -L "$R/$_p" ]; then
                echo "build-rootfs: purge path crosses symlink $_p: $f" >&2; exit 1
            fi
        done
        # if-form, not [ -f ] && rm: a trailing non-file line (header, blank,
        # directory) made the pipeline return 1 and set -e killed the build
        # silently right after the debug-tools line (run #33). The -L arm
        # catches symlinks whose target was already purged.
        if [ -f "$R/$f" ] || [ -L "$R/$f" ]; then rm -f "$R/$f"; fi
    done < /tmp/apk-files.txt
done
rm -f /tmp/apk-files.txt
rm -f $R/etc/rc.d/*smartdns $R/etc/rc.d/*haproxy $R/etc/rc.d/*sing-box
# attendedsysupgrade/owut payload purge: apk del above is refused while the
# luci collection depends on these packages, so the payload was always still
# here -- the old gate deleted it with find -exec rm and then checked the
# same pattern, a tautology that hid the failed del until run #42 made the
# gate check-only. Purge explicitly here (package file lists first, then
# any name-matching leftover incl. apk db entries), gate below only checks.
for p in luci-app-attendedsysupgrade attendedsysupgrade-common owut; do
    if apk info -e "$p" >/dev/null 2>&1; then
        apk info -L "$p" > /tmp/apk-files.txt
        while read -r f; do
            case "$f" in /*|..|../*|*/..|*/../*)
                echo "build-rootfs: apk file list escapes rootfs: $f" >&2; exit 1 ;;
            esac
            _p= _rest=$f
            while case "$_rest" in */*) true ;; *) false ;; esac; do
                _p=${_p:+$_p/}${_rest%%/*}; _rest=${_rest#*/}
                if [ -L "$R/$_p" ]; then
                    echo "build-rootfs: purge path crosses symlink $_p: $f" >&2; exit 1
                fi
            done
            if [ -f "$R/$f" ] || [ -L "$R/$f" ]; then rm -f "$R/$f"; fi
        done < /tmp/apk-files.txt
    fi
done
rm -f /tmp/apk-files.txt
find $R \( -iname "*attendedsysupgrade*" -o -iname "*owut*" \) -exec rm -rf {} + 2>/dev/null || true
rm -f $R/lib/libpreload-seccomp.so
# Hard gate for the apk del block above: no attendedsysupgrade/owut payload, no seccomp preload
# and no ujail may ship, and btattach (the one bluez tool kept) must survive the slimming pass.
# Check only, never delete here: deleting first and checking after is a tautology that hid a
# failed apk del. If this fires, the apk del above is what needs fixing.
leftover=$(find $R \( -iname "*attendedsysupgrade*" -o -iname "*owut*" \)) || { echo "build-rootfs: attendedsysupgrade scan failed" >&2; exit 1; }
if [ -n "$leftover" ]; then
    echo "build-rootfs: attendedsysupgrade payload still present:" >&2
    echo "$leftover" >&2
    exit 1
fi
test ! -e $R/lib/libpreload-seccomp.so || { echo "build-rootfs: libpreload-seccomp.so still present" >&2; exit 1; }
test ! -e $R/sbin/ujail || { echo "build-rootfs: sbin/ujail still present" >&2; exit 1; }
test -x $R/usr/bin/btattach
# BlueZ stack hard gate (see the apk add above): daemon and bus must ship, PA must not.
# dbus is enabled at boot; bluetoothd is not (Bluetooth paused, see below).
# OpenWrt bluez-daemon installs bluetoothd to /usr/bin (its init script PROG=/usr/bin/bluetoothd), not libexec/sbin
test -x $R/usr/bin/bluetoothd || { echo "build-rootfs: bluetoothd missing" >&2; exit 1; }
test -x $R/usr/bin/dbus-daemon || { echo "build-rootfs: dbus-daemon missing" >&2; exit 1; }
test ! -e $R/usr/bin/pulseaudio || { echo "build-rootfs: pulseaudio still present" >&2; exit 1; }
test -e $R/etc/init.d/dbus || { echo "build-rootfs: dbus init missing" >&2; exit 1; }
test -e $R/etc/init.d/bluetoothd || { echo "build-rootfs: bluetoothd init missing" >&2; exit 1; }
# The packages may already ship rc.d links at their own START numbers;
# ln -sf at ours would then leave two links and start each daemon
# twice. Drop every existing link first, so exactly one remains.
rm -f $R/etc/rc.d/*dbus $R/etc/rc.d/*bluetoothd $R/etc/rc.d/*changxing60-bluetooth
ln -sf ../init.d/dbus $R/etc/rc.d/S15dbus
# Bluetooth stack retained, autostart off by default: paused 2026-12-21
# after the WCN SDIO crash, and the 2026-12-22 acceptance still found
# S44changxing60-bluetooth + S45bluetoothd enabled. Both init scripts
# ship; enabling is manual when Bluetooth work reopens. Gate both ways:
# scripts present, no autostart link.
test -e $R/etc/init.d/changxing60-bluetooth || { echo "build-rootfs: changxing60-bluetooth init missing" >&2; exit 1; }
if ls $R/etc/rc.d/S*bluetooth* >/dev/null 2>&1; then echo "build-rootfs: bluetooth autostart link present, must ship disabled" >&2; exit 1; fi
# Muse Gadget payload gate: the fork files/ copy above is the only source
# of the dbus-fast ble_server, LuCI page and rpcd backend; a layout change
# there must fail the build, not ship the SDK dbus-python original.
grep -q "from dbus_fast" $R/usr/lib/musegadget/musegadget/ble_server.py || { echo "build-rootfs: ble_server.py is not the dbus-fast port" >&2; exit 1; }
test -x $R/usr/libexec/rpcd/musegadget || { echo "build-rootfs: musegadget rpcd backend missing" >&2; exit 1; }
test -e $R/usr/share/luci/menu.d/luci-app-musegadget.json || { echo "build-rootfs: musegadget LuCI menu missing" >&2; exit 1; }
test -e $R/usr/share/rpcd/acl.d/luci-app-musegadget.json || { echo "build-rootfs: musegadget LuCI acl missing" >&2; exit 1; }
test -e $R/www/luci-static/resources/view/musegadget/main.js || { echo "build-rootfs: musegadget LuCI view missing" >&2; exit 1; }
grep -qx "/etc/musegadget/" $R/lib/upgrade/keep.d/musegadget || { echo "build-rootfs: keep.d/musegadget missing or wrong" >&2; exit 1; }
# Autostart ships enabled: the init script exits quietly when unpaired,
# and neither the settings manifest nor the fork preserves an rc.d link
# across menu-6, so without this the gadget goes offline after upgrade.
rm -f $R/etc/rc.d/*musegadget
ln -sf ../init.d/musegadget $R/etc/rc.d/S99musegadget
set -- $R/etc/rc.d/S*musegadget
if [ $# -ne 1 ] || [ ! -L "$1" ] || [ "$(readlink "$1")" != "../init.d/musegadget" ]; then
    echo "build-rootfs: musegadget must have exactly one rc.d link to ../init.d/musegadget (found: $*)" >&2
    exit 1
fi
# PassWall + Argon hard gate: Xray core, passwall init and the argon theme must ship,
# and the purged non-Xray cores must not.
test -x $R/usr/bin/xray || { echo "build-rootfs: xray missing" >&2; exit 1; }
test -e $R/etc/init.d/passwall || { echo "build-rootfs: passwall init missing" >&2; exit 1; }
test -d $R/www/luci-static/argon || { echo "build-rootfs: argon theme missing" >&2; exit 1; }
# Representative binary of every purged non-Xray core (8 packages above):
# sing-box, haproxy, smartdns, geoview, sslocal, ssserver, v2ray-plugin,
# obfs-local (simple-obfs-client).
for b in usr/bin/sing-box usr/sbin/haproxy usr/bin/smartdns usr/bin/geoview \
         usr/bin/sslocal usr/bin/ssserver usr/bin/v2ray-plugin usr/bin/obfs-local; do
    test ! -e $R/$b || { echo "build-rootfs: $b not purged" >&2; exit 1; }
done
# No dangling rc.d link may ship (S99sing-box survived the purge above
# until 2026-12-27: its init script was purged, the link was not).
for l in $R/etc/rc.d/*; do
    [ -e "$l" ] || { echo "build-rootfs: dangling rc.d link $l" >&2; exit 1; }
done
# Record the package set this image was built from, in the image and in the build log:
# the feed moves under us, and "which version shipped" is otherwise unanswerable after
# the fact. This is the apk db record, so it still lists the payload-purged packages
# above (non-Xray cores, attendedsysupgrade/owut) whose files were deleted while their
# db entries were kept for the solver -- presence here does not mean the payload ships.
mkdir -p $R/etc/changxing60
echo "# apk db record at build time; payload-purged packages are still listed (db entry kept, files deleted)" > $R/etc/changxing60/apk-packages.txt
# Temp file first, rc checked: apk info -v | sort reports the sort rc
# (ash has no pipefail), and test -s on the target always passed on the
# header line alone -- a failed apk shipped an empty record as success.
apk info -v > /tmp/apk-info.txt || { echo "build-rootfs: apk info -v failed" >&2; exit 1; }
test -s /tmp/apk-info.txt || { echo "build-rootfs: apk info -v produced no package list" >&2; exit 1; }
sort /tmp/apk-info.txt >> $R/etc/changxing60/apk-packages.txt
rm -f /tmp/apk-info.txt
cat $R/etc/changxing60/apk-packages.txt
# Key binaries must land in the image: the copies above are all conditional
# on their mount existing, so a missing mount shipped silently before.
# Host-built device tools, modem_control from android-subset, the static
# busybox, logdw and the debug/voice tools.
for b in opt/changxing60/bin/changxing60-modemd opt/changxing60/bin/changxing60-bt-init \
         usr/bin/changxing60-screen usr/bin/keyinject usr/bin/wifimac \
         usr/bin/cxpick usr/bin/cxnow \
         usr/bin/changxing60-sc-pick usr/bin/changxing60-sc-refresh \
         usr/bin/changxing60-sc-update usr/bin/changxing60-sc-test \
         opt/changxing60/android/vendor/bin/modem_control \
         opt/changxing60/bin/busybox opt/changxing60/bin/logdw \
         \
         opt/changxing60/bin/changxing60-diag.sh opt/changxing60/bin/changxing60-cp-reset.sh \
         opt/changxing60/bin/changxing60-wedge-watch.sh opt/changxing60/bin/changxing60-wan-keepalive.sh \
         opt/changxing60/bin/net-down-test.sh opt/changxing60/bin/net-scope-test.sh \
         opt/changxing60/bin/net-v6-client-test.sh opt/changxing60/bin/modem-ioctl \
         opt/changxing60/bin/bluetooth-start \
         opt/changxing60/bin/thermal-guard \
         opt/changxing60/bin/changxing60-smsd opt/changxing60/bin/changxing60-atd \
         opt/changxing60/bin/changxing60-at opt/changxing60/bin/android-vendor-start \
         opt/changxing60/bin/android-run opt/changxing60/bin/ndp-learn \
         opt/changxing60/bin/mobile-data opt/changxing60/bin/charge-fix \
         opt/changxing60/bin/wifi-fix opt/changxing60/bin/hotspot-watch \
         opt/changxing60/bin/changxing60-next-boot \
         opt/changxing60/bin/display-modules \
         opt/changxing60/bin/extra-modules opt/changxing60/bin/vendor-modules \
         opt/changxing60/bin/net-split opt/changxing60/bin/openwrt-wifi-config \
         opt/changxing60/bin/power-policy opt/changxing60/bin/quiet-console \
         opt/changxing60/bin/regdb-load opt/changxing60/bin/wifi-mac \
         opt/changxing60/bin/wifi-start opt/changxing60/bin/zram-start \
         opt/changxing60/bin/bootdiag opt/changxing60/bin/bootdiag-loop \
         opt/changxing60/bin/changxing60-cmt-spool \
         opt/changxing60/bin/changxing60-net-status opt/changxing60/bin/changxing60-os \
         opt/changxing60/bin/changxing60-sms opt/changxing60/bin/changxing60-sms-forward \
         opt/changxing60/bin/changxing60-usb-mode \
         opt/changxing60/bin/hotspot-start \
         opt/changxing60/bin/hotspot-stop opt/changxing60/bin/hotspot-verify \
         opt/changxing60/bin/lan-start opt/changxing60/bin/rootfs-fixups \
         opt/changxing60/bin/sms opt/changxing60/bin/ueventd-perms.sh; do
    # -x alone passes a directory (search permission) and an empty file;
    # both ship as a key binary that cannot run. Require a non-empty
    # regular file, executable, and not a symlink.
    test -f $R/$b || { echo "build-rootfs: key binary missing or not a regular file: $b" >&2; exit 1; }
    test -s $R/$b || { echo "build-rootfs: key binary is empty: $b" >&2; exit 1; }
    test -x $R/$b || { echo "build-rootfs: key binary not executable: $b" >&2; exit 1; }
    test ! -L $R/$b || { echo "build-rootfs: key binary is a symlink, not staged content: $b" >&2; exit 1; }
done
# No SSH authorized_keys may ship, from any source (overlay, base rootfs,
# apk package, ufi plugin): dropbear is password + LAN-only, and a shipped
# key grants its holder root on every device. Check only, never delete.
# Capture first and check the find rc: piped into grep, a find that could
# not walk part of the image reported the grep rc and passed as clean.
keys=$(find $R \( -name authorized_keys -o -name "*host_key*" -o -name "*.key" \)) || { echo "build-rootfs: key scan failed" >&2; exit 1; }
if [ -n "$keys" ]; then
    echo "build-rootfs: authorized_keys/host key/private .key present in image (none may ship):" >&2
    echo "$keys" >&2
    exit 1
fi
# Display module hard gate, after the slimming pass: display-modules
# loads exactly these six at S18 and only logs MISSING per module, so
# an absent /in/display (or a short set, or a slimming entry naming
# one) shipped a dark panel with every job green. Four come from
# build-internal-display.sh via /in/display; unisoc-iommu and
# zte_lcdbl_vsp_vsn come with the boot module set. Non-empty regular
# files, not symlinks (ELF/vermagic are the every-.ko gate below): the copy
# above checked the /in/display set as a whole, never these six in
# the image, and the two boot-set modules were checked by nobody.
# The list is read out of display-modules itself (single source, the
# same shape as the audio gate below): a second hand-written copy
# here drifted from the loader it was supposed to gate.
disp_mods=$(sed -n "s/^for m in \\(.*\\); do$/\\1/p" $R/opt/changxing60/bin/display-modules)
[ -n "$disp_mods" ] || { echo "build-rootfs: could not read module list from display-modules" >&2; exit 1; }
for m in $disp_mods; do
    case $m in *[!a-z0-9_-]*) echo "build-rootfs: bad display module name in display-modules: $m" >&2; exit 1 ;; esac
done
for m in $disp_mods; do
    # Existence only here: the every-.ko gate below checks ARM64
    # ET_REL and the whole vermagic string for these six too.
    test -f $M/$m.ko && test -s $M/$m.ko && test ! -L $M/$m.ko || { echo "build-rootfs: display module missing, empty or a symlink in image: lib/modules/$KREL/$m.ko" >&2; exit 1; }
done
echo "display modules included: $(echo $disp_mods | wc -w) in /lib/modules/$KREL"
# No audio gate: the ASoC/AGDSP set is not built (2026-12-21, speaker/mic/voice killed);
# the slimming pass above also drops any stale .ko a cached kernel volume still holds.
# Out-of-tree modules for the experimental mainline kernel
# (upstream/), copied BEFORE the every-.ko gate so they are gated
# too: this used to run after it, copying an unchecked set (any
# arch, mixed vermagic, symlinks) into the image. The directory is
# the release token of the one whole vermagic string they share.
MAIN_REL= MAIN_VMAGIC=
if ls /in/mainline-modules/*.ko >/dev/null 2>&1; then
    MAIN_VMAGIC=$(grep -aoh "vermagic=[ -~]*" /in/mainline-modules/*.ko | sed "s/^vermagic=//" | sort -u)
    [ -n "$MAIN_VMAGIC" ] && [ "$(printf "%s\n" "$MAIN_VMAGIC" | wc -l)" -eq 1 ] || { echo "mainline-modules: no single vermagic in /in/mainline-modules/*.ko (got: $MAIN_VMAGIC)" >&2; exit 1; }
    MAIN_REL=${MAIN_VMAGIC%% *}
    case $MAIN_REL in ""|[!0-9]*|*[!0-9A-Za-z._+-]*) echo "mainline-modules: bad vermagic release: $MAIN_REL" >&2; exit 1 ;; esac
    [ "$MAIN_REL" != "$KREL" ] || { echo "mainline-modules: release $MAIN_REL collides with the vendor module set" >&2; exit 1; }
    test ! -L $R/lib/modules/$MAIN_REL || { echo "mainline-modules: lib/modules/$MAIN_REL is a symlink in image" >&2; exit 1; }
    mkdir -p $R/lib/modules/$MAIN_REL
    for ko in /in/mainline-modules/*.ko; do
        test -f "$ko" && test ! -L "$ko" && test -s "$ko" || { echo "mainline-modules: module missing, empty or a symlink: $ko" >&2; exit 1; }
        rm -f $R/lib/modules/$MAIN_REL/${ko##*/}
        cp "$ko" $R/lib/modules/$MAIN_REL/
    done
    echo "mainline modules: $(ls /in/mainline-modules/*.ko | wc -l) in /lib/modules/$MAIN_REL"
fi
# Every shipped .ko, not just display/audio lists and not just the
# vendor set: ARM64 ET_REL ELF whose whole vermagic string equals
# its set, or insmod fails silently on device.
# Self-check busybox od first: a broken/missing od applet made every
# module report "not ET_REL", naming the wrong culprit.
[ "$(printf "\177ELF" | $R/opt/changxing60/bin/busybox od -An -tx1 | tr -d " \n")" = 7f454c46 ] || { echo "build-rootfs: busybox od self-check failed (opt/changxing60/bin/busybox od)" >&2; exit 1; }
if ls $R/lib/modules/*.ko >/dev/null 2>&1; then
    echo "build-rootfs: .ko directly under lib/modules/ (no release directory)" >&2; exit 1
fi
ko_count=0
for ko in $R/lib/modules/*/*.ko; do
    test -f "$ko" && test ! -L "$ko" && test -s "$ko" || { echo "build-rootfs: module missing, empty or a symlink: $ko" >&2; exit 1; }
    head -c 20 "$ko" | $R/opt/changxing60/bin/busybox od -An -tx1 | tr -d " \n" | grep -qE "^7f454c460201[0-9a-f]{20}0100b700$" || { echo "build-rootfs: module is not an ARM64 ET_REL ELF: $ko" >&2; exit 1; }
    rel=${ko%/*}; rel=${rel##*/}
    case $rel in
        "$KREL") want=$VMAGIC ;;
        "$MAIN_REL") want=$MAIN_VMAGIC ;;
        *) echo "build-rootfs: modules in unexpected lib/modules/$rel (not vendor $KREL or mainline $MAIN_REL): $ko" >&2; exit 1 ;;
    esac
    v=$(grep -aoh "vermagic=[ -~]*" "$ko" | sed "s/^vermagic=//" | sort -u)
    [ "$v" = "$want" ] || { echo "build-rootfs: module vermagic $v != $want: $ko" >&2; exit 1; }
    ko_count=$((ko_count + 1))
done
[ "$ko_count" -gt 0 ] || { echo "build-rootfs: no modules in image" >&2; exit 1; }
echo "modules: $ko_count ARM64 ET_REL, vermagic $VMAGIC"
# Overlay marker: proves this image actually carries the changxing60
# overlay (package.sh refuses a rootfs tarball without it, so a vanilla
# or stale rootfs cannot be packaged as a changxing60 release). Whole
# line, exactly as package.sh checks it: a prefix grep here passed a
# marker package.sh then rejected, hours later.
{ test -f $R/etc/changxing60/overlay-marker && test ! -L $R/etc/changxing60/overlay-marker &&
  grep -qx "changxing60-overlay v1" $R/etc/changxing60/overlay-marker; } 2>/dev/null || { echo "build-rootfs: overlay marker missing or wrong: etc/changxing60/overlay-marker" >&2; exit 1; }
# Bind the marker to the mu300 revision this rootfs was built from: a
# bare v1 marker let a rootfs built from another (older) mu300 tree
# package cleanly beside this kernel/boot set. package.sh requires
# exactly this line with its pinned rev.
[ -n "${MU300_REV:-}" ] || { echo "build-rootfs: MU300_REV not passed into the container" >&2; exit 1; }
# Flavour and version in the marker too: package.sh stamps flavour and
# WRT_VER into RELEASE.json, and a marker without them let an openwrt
# (or older-version) rootfs package as immortalwrt $VER.
[ -n "${FLAVOUR:-}" ] && [ -n "${VER:-}" ] || { echo "build-rootfs: FLAVOUR/VER not passed into the container" >&2; exit 1; }
# Overlay content hash in the marker too: rev/flavour/version alone
# let a rootfs built before an overlay edit (same mu300 rev) package
# as current. package.sh recomputes the hash from its mu300 tree.
[ -n "${OVERLAY_SHA:-}" ] || { echo "build-rootfs: OVERLAY_SHA not passed into the container" >&2; exit 1; }
echo "changxing60-overlay v1 $MU300_REV $FLAVOUR $VER $OVERLAY_SHA" > $R/etc/changxing60/overlay-marker
grep -qx "changxing60-overlay v1 $MU300_REV $FLAVOUR $VER $OVERLAY_SHA" $R/etc/changxing60/overlay-marker || { echo "build-rootfs: overlay marker rev stamp failed" >&2; exit 1; }
# sysupgrade.conf is the single source for private state kept across
# upgrades/menu-6; the overlay copy is the only source, and nothing
# else gated it landing in the image. Gate every entry line.
{ test -f $R/etc/sysupgrade.conf && test ! -L $R/etc/sysupgrade.conf && test -s $R/etc/sysupgrade.conf &&
  grep -qx "/etc/sysupgrade.conf" $R/etc/sysupgrade.conf &&
  grep -qx "/etc/changxing60/" $R/etc/sysupgrade.conf &&
  grep -qx "/etc/unisoc-modem/" $R/etc/sysupgrade.conf &&
  grep -qx "/etc/crontabs/" $R/etc/sysupgrade.conf &&
  grep -qx "/opt/changxing60/charge-cap" $R/etc/sysupgrade.conf &&
  grep -qx "/opt/changxing60/charge-floor" $R/etc/sysupgrade.conf &&
  grep -qx "/etc/changxing60/bdaddr" $R/etc/sysupgrade.conf &&
  grep -qx "/etc/changxing60/bluetooth.conf" $R/etc/sysupgrade.conf &&
  grep -qx "/etc/musegadget/" $R/etc/sysupgrade.conf; } 2>/dev/null || { echo "build-rootfs: etc/sysupgrade.conf missing or incomplete" >&2; exit 1; }
# ufi-tools hard gate: runtime, console, init and the backend shims must ship.
test -x $R/usr/bin/ufi-vroot || { echo "build-rootfs: ufi-vroot missing" >&2; exit 1; }
test -e $R/usr/share/ufi-tools/www/index.html || { echo "build-rootfs: ufi-tools console missing" >&2; exit 1; }
test -e $R/etc/init.d/ufi-tools || { echo "build-rootfs: ufi-tools init missing" >&2; exit 1; }
test -x $R/usr/libexec/unisoc-modem/at || { echo "build-rootfs: unisoc-modem/at shim missing" >&2; exit 1; }
test -x $R/usr/libexec/unisoc-modem/lock || { echo "build-rootfs: unisoc-modem/lock shim missing" >&2; exit 1; }
test -x $R/usr/libexec/unisoc-modem/lock.real || { echo "build-rootfs: unisoc-modem/lock.real missing" >&2; exit 1; }
test -e $R/etc/config/unisoc_modem || { echo "build-rootfs: unisoc_modem config missing" >&2; exit 1; }
test -e $R/etc/config/unisoc_apn || { echo "build-rootfs: unisoc_apn config missing" >&2; exit 1; }
test -e $R/etc/mu300/model || { echo "build-rootfs: etc/mu300/model missing" >&2; exit 1; }
# content, not just existence: the shims in the image must be ours (at via
# changxing60-atd, never a raw tty) and the 7552N band table must be in
grep -q changxing60-at $R/usr/libexec/unisoc-modem/at || { echo "build-rootfs: unisoc-modem/at is not the changxing60 shim" >&2; exit 1; }
grep -q "LTE_TABLE_F50=1,3,5,7,8,34,39,40,41" $R/usr/libexec/unisoc-modem/lock.real || { echo "build-rootfs: lock.real band table not patched" >&2; exit 1; }
grep -q /opt/changxing60/bin/mobile-data $R/usr/share/unisoc-modem/lib.sh || { echo "build-rootfs: lib.sh radio lock path not patched" >&2; exit 1; }
# SIPA wedge self-heal must ship in mobile-data watch (probe-dead plus
# AT-registered after a failed redial restarts the CP, rate-limited).
grep -q "wedge_cp_reset" $R/opt/changxing60/bin/mobile-data || { echo "build-rootfs: mobile-data lost wedge_cp_reset" >&2; exit 1; }
test -e $R/usr/share/doc/ufi-tools/LICENSE || { echo "build-rootfs: ufi-tools LICENSE missing" >&2; exit 1; }
# Dedup first, like dbus/bluetoothd above: the plugin may ship its
# own rc.d link at another START, and ln -sf at S92 would then leave
# two links and start the console twice. Exactly one, gated.
rm -f $R/etc/rc.d/*ufi-tools
ln -sf ../init.d/ufi-tools $R/etc/rc.d/S92ufi-tools
set -- $R/etc/rc.d/S*ufi-tools
if [ $# -ne 1 ] || [ ! -L "$1" ] || [ "$(readlink "$1")" != "../init.d/ufi-tools" ]; then
    echo "build-rootfs: ufi-tools must have exactly one rc.d link to ../init.d/ufi-tools (found: $*)" >&2
    exit 1
fi
# The ufi-tools console replaces the changxing60 LuCI panels (user decision
# 2026-12-13): remove panel UI -- menu, ACL and views for boot/net/sms/
# usb/voice/fwd plus their i18n -- and the rpcd ucode objects behind them:
# with the panels gone their only callers were host-side diagnostic tools
# (tools/deploy-pending.sh, tools/net/rpcd-ubus-check.sh), nothing on the
# device. AT/SMS/voice/USB tools stay, and changxing60-next-boot (the CLI
# default-boot switch the boot panel wrapped; ufi has no equivalent).
rm -f $R/usr/share/luci/menu.d/luci-app-changxing60*.json \
    $R/usr/share/rpcd/acl.d/luci-app-changxing60*.json \
    $R/usr/lib/lua/luci/i18n/changxing60.zh-cn.lmo \
    $R/usr/share/rpcd/ucode/changxing60boot.uc \
    $R/usr/share/rpcd/ucode/changxing60fwd.uc \
    $R/usr/share/rpcd/ucode/changxing60net.uc \
    $R/usr/share/rpcd/ucode/changxing60sms.uc \
    $R/usr/share/rpcd/ucode/changxing60usb.uc \
    $R/usr/share/rpcd/ucode/changxing60voice.uc
if ls $R/usr/share/rpcd/ucode/changxing60*.uc >/dev/null 2>&1; then
    echo "build-rootfs: changxing60 rpcd object still present" >&2; exit 1
fi
test -e $R/usr/share/rpcd/ucode/unisoc-traffic.uc || { echo "build-rootfs: unisoc-traffic rpcd object missing" >&2; exit 1; }
rm -rf $R/www/luci-static/resources/view/changxing60boot \
    $R/www/luci-static/resources/view/changxing60net \
    $R/www/luci-static/resources/view/changxing60sms \
    $R/www/luci-static/resources/view/changxing60usb \
    $R/www/luci-static/resources/view/changxing60voice \
    $R/www/luci-static/resources/view/changxing60fwd
if ls $R/usr/share/luci/menu.d/luci-app-changxing60*.json >/dev/null 2>&1; then
    echo "build-rootfs: changxing60 panel menu still present" >&2; exit 1
fi
if ls $R/usr/share/rpcd/acl.d/luci-app-changxing60*.json >/dev/null 2>&1; then
    echo "build-rootfs: changxing60 panel ACL still present" >&2; exit 1
fi
for v in changxing60boot changxing60net changxing60sms changxing60usb changxing60voice changxing60fwd; do
    test ! -e $R/www/luci-static/resources/view/$v || { echo "build-rootfs: changxing60 panel view still present: $v" >&2; exit 1; }
done
test ! -e $R/usr/lib/lua/luci/i18n/changxing60.zh-cn.lmo || { echo "build-rootfs: changxing60 panel i18n still present" >&2; exit 1; }
test -x $R/opt/changxing60/bin/changxing60-next-boot || { echo "build-rootfs: changxing60-next-boot missing" >&2; exit 1; }
test -e $R/usr/share/luci/menu.d/luci-app-ufi-tools.json || { echo "build-rootfs: ufi-tools LuCI entry missing" >&2; exit 1; }
# OpenClash is installed on the *device* by hand, not built here: luci-app-openclash 0.48.002, the
# mihomo core, and 34 dependency packages that were pulled from the network at install time. Nothing
# in this script puts them in. So every rebuild quietly produces a rootfs without the proxy stack, and
# reinstalling needs a working WAN -- which is the one thing that is intermittently broken on this
# device. A silent loss that expensive deserves a banner. (docs/changxing60/backlog.md section 4.)
if [ -e $R/etc/init.d/openclash ] || [ -e $R/etc/openclash ]; then
    echo "openclash: present in this rootfs"
else
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "!! WARNING: this rootfs contains NO OpenClash (PassWall + Xray are baked in)."
    echo "!! The OpenClash stack lives only on the device, so flashing this tarball drops it."
    echo "!! Reinstalling needs a working WAN. See docs/changxing60/backlog.md section 4."
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
fi
# State what optional inputs actually landed. Each one is dropped silently when its mount is absent,
# and "the file is not in the image" stays invisible until the feature is needed on the device -- which
# is exactly how the internal panel and the screen tools went missing from every install.sh build.
# DOUBLE QUOTES ONLY here. A single quote closes the outer single-quoted script that starts at the
# `sh -eu -c` above, which truncates the whole container script. This block did exactly that when first
# written (printf with a single-quoted format string): the build printed everything up to this line,
# stopped, and still exited 0, so it looked like a successful build that had simply not written the
# tarball. That is the same trap the NOTE near the top of the script describes.
echo "included: modules=$(ls $M/*.ko 2>/dev/null | wc -l) display=$(ls /in/display/*.ko 2>/dev/null | wc -l) screen-tools=$(ls /in/screen-tools 2>/dev/null | wc -l) bt-init=$([ -e /in/bt-init ] && echo yes || echo NO) busybox=$([ -e /in/busybox ] && echo yes || echo NO) android-subset=$([ -d /in/android-subset ] && echo yes || echo NO)"
# Ownership. The image is assembled as container-root, but entries copied in from the host keep the
# uid of the host user: the trees under rootfs/overlay, openwrt/overlay and android-subset are owned
# by uid 1000 on the build machine, and `cp -a` writes the ownership of a source directory onto the
# destination even when that directory already exists -- so /usr, /etc, /www, /opt/changxing60 and the
# root directory itself all came out as 1000:1000. That is not cosmetic on the device: dropbear
# refuses public-key auth outright when /etc/dropbear is not owned by root (it reports that the
# directory must be owned by the user or by root, and not writable by group or others), which is how
# it was found on 2026-10-16 -- key auth failed while password auth worked. The same 1000:1000
# signature is what silently broke the Android property area (docs/changxing60/cptl-and-boot.md
# section 4.2). The base OpenWrt tree is root:root throughout, so normalise the whole image rather
# than chase paths one by one. busybox tar has no --owner/--group here (checked: only -o, and that is
# extract-side), hence an explicit chown.
# NOTE: no apostrophes in this comment, or anywhere else inside the single-quoted script above.
# -h is required here, not cosmetic. The image contains deliberately dangling symlinks (/etc/resolv.conf,
# /etc/localtime, /etc/TZ, /etc/ppp/resolv.conf, opt/changxing60/android/system/bin/linker64 and others)
# which only resolve at runtime on the device. Plain -R dereferences them, fails with ENOENT on the first
# one, and because this script runs under set -e that aborts the build before the tarball is written --
# measured 2026-10-16: EXIT=1, no tarball, and the failure looked like a missing file rather than a
# permission problem. busybox chown offers only -R and -h (its usage line is "chown [-Rh]"), and -Rh
# changes the links themselves while leaving them dangling, which is exactly what the device needs.
chown -Rh 0:0 $R
cd $R && tar -czf "/out/.$OUT.part" . && mv "/out/.$OUT.part" "/out/$OUT"
ls -la /out/$OUT'
rm -rf "$REGDB"
# Container succeeded and renamed its .part; move the tarball to the
# openwrt/ location callers expect. A failed container run leaves any
# previous openwrt/$OUT untouched and no partial file beside it.
[ -f "$TOP/openwrt/.out/$OUT" ] || { echo "build-rootfs: container produced no $OUT" >&2; exit 1; }
mv "$TOP/openwrt/.out/$OUT" "$TOP/openwrt/$OUT"
ls -la "$TOP/openwrt/$OUT"
