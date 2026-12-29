#!/bin/bash
# Build sprd_wlan_combo (SC2355 Wi-Fi) as an external module against out-linux.
# Source: realme C51/C53 AndroidT kernel_modules/kernel5.4/wcn/wlan/wlan_combo (GPL), patched for the changxing60.
set -euo pipefail
export KCFLAGS="-march=armv8.2-a+dotprod -mtune=cortex-a76"
WSRC=${WSRC:-/src/ext-wlan_combo}
# build-all.sh hands over a tree that already carries the patches (.mu300-patches); a tree prepared by hand (BUILD.md)
# gets them here, in order, and a patch that does not apply stops the build (as upstream/build.sh). A tree whose marker
# names another patch set was patched before the patches changed: building it would ship the old ones under the new
# name, so it stops (kanoqwq f0926715). build-all.sh makes such a tree again from the pristine sources.
# NOTE (changxing60): the 6Leokk version unconditionally re-applied every patch with `patch --forward || true`.
# build-all.sh already patches the tree via patched_copy, so re-applying here duplicated the added functions
# (sprd_cfg80211_dump_station / sprd_cfg80211_get_channel defined twice; run #2 failed). Use mu300's marker
# check instead: skip when the tree already carries this patch set.
cd "$WSRC"
# MODULES_REV is part of the marker sum (build-all.sh patched_copy
# hashes it too, and passes it into the container with -e). Run by
# hand without it, the sum silently differed and the marker check
# below reported a patch-set mismatch that was not one -- or wrote a
# marker no build-all run would accept. Fail with the actual cause.
# This file is invoked as a file (bash /work/build-wlan.sh), not
# embedded in build-all.sh single-quoted docker script, so the
# printf format below keeps its single quotes; patched_copy, which
# is embedded, must use double quotes for the same printf.
[ -n "${MODULES_REV:-}" ] || {
    echo "build-wlan: MODULES_REV is not set: export it (see MODULES_REV in kernel/build-all.sh) or run kernel/build-all.sh" >&2
    exit 1; }
set -- /work/patches/wlan_combo-*.patch
[ -f "$1" ] || { echo "build-wlan: no /work/patches/wlan_combo-*.patch" >&2; exit 1; }
sum=$({ printf '%s\n' "$MODULES_REV"; cat "$@"; } | sha256sum | cut -d" " -f1)
if [ -f .mu300-patches ]; then
    [ "$(cat .mu300-patches)" = "$sum" ] ||
        { echo "$WSRC carries another set of Wi-Fi patches: run kernel/build-all.sh (it starts from pristine sources)" >&2; exit 1; }
else
    for p in "$@"; do patch -p1 -s -f < "$p"; done
    echo "$sum" > .mu300-patches
fi
cd /src/zte-u30air
# A stale .ko in the source tree must not pass as this build output.
rm -f "$WSRC/sprd_wlan_combo.ko" /src/out-linux/sprd_wlan_combo.ko
make O=/src/out-linux ARCH=arm64 LLVM=1 LLVM_IAS=1 CC=clang LD=ld.lld ${CROSS_COMPILE:+CROSS_COMPILE=$CROSS_COMPILE} -j"${JOBS:-$(nproc)}" M="$WSRC" modules
[ -s "$WSRC/sprd_wlan_combo.ko" ] || { echo "build-wlan: sprd_wlan_combo.ko not produced" >&2; exit 1; }
KREL=$(sed -n 's/^#define UTS_RELEASE "\(.*\)"/\1/p' /src/out-linux/include/generated/utsrelease.h)
v=$(strings "$WSRC/sprd_wlan_combo.ko" | sed -n 's/^vermagic=//p' | sort -u)
[ -n "$KREL" ] && [ "${v%% *}" = "$KREL" ] || {
    echo "build-wlan: vermagic $v does not match kernel release $KREL" >&2; exit 1; }
llvm-strip --strip-debug -o /src/out-linux/sprd_wlan_combo.ko "$WSRC/sprd_wlan_combo.ko"
