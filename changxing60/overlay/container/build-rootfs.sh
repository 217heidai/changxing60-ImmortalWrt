#!/bin/sh
# Build the 7552N OpenWrt container rootfs tarball on the host (WSL/PC).
#   container/build-rootfs.sh [out.tar.gz]
# Output: changxing60-openwrt-container-rootfs.tar.gz - official OpenWrt 25.12.5 armsr rootfs
# (procd, ubus, rpcd, uhttpd, LuCI, dnsmasq, dropbear are all in the official tarball) plus our
# overlay: sing-box, changxing60-vpn, the procd service and default configs.
set -eu
TOP=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$TOP/container/changxing60-openwrt-container-rootfs.tar.gz}
BASE=$TOP/openwrt/openwrt-25.12.5-armsr-armv8-rootfs.tar.gz
OVL=$TOP/container/overlay

[ $# -le 1 ] || { echo "usage: container/build-rootfs.sh [out.tar.gz]" >&2; exit 1; }
case ${OUT##*/} in ''|.*|-*|*[!A-Za-z0-9._-]*)
    echo "OUT basename must be [A-Za-z0-9._-], not dot/dash-leading: $OUT" >&2; exit 1 ;;
esac
[ -f "$BASE" ] && [ ! -L "$BASE" ] && [ -s "$BASE" ] || { echo "official armsr rootfs tarball missing/empty/symlink: $BASE" >&2; exit 1; }
# OUT must not overwrite an input: OUT=$BASE (or the overlay sing-box,
# or a path inside the overlay) destroyed the pinned base tarball
# with the built one, and the next build then verified the output
# against the base pin and failed -- or worse, a sidecar pin was
# regenerated over it. Canonical comparison, before anything runs.
python3 - "$OUT" "$BASE" "$OVL" <<'PYEOF' || exit 1
import os, sys
out = os.path.realpath(sys.argv[1])
for raw in sys.argv[2:]:
    p = os.path.realpath(raw)
    if out == p or out.startswith(p + '/'):
        sys.exit('container OUT %s would overwrite input %s' % (out, p))
PYEOF
if [ -d "$OUT" ] || [ -L "$OUT" ] || [ -d "$OUT.part" ] || [ -L "$OUT.part" ]; then
    echo "OUT collides with a directory/symlink: $OUT" >&2; exit 1
fi
[ -x "$OVL/opt/changxing60/bin/sing-box" ] && [ ! -L "$OVL/opt/changxing60/bin/sing-box" ] || { echo "sing-box missing/symlink under $OVL (see container/README)" >&2; exit 1; }
# No symlink anywhere in the overlay: cp -a preserves it into the
# tarball (dangling or pointing at an Android host path on device),
# and the chmod below would follow it and modify its host target.
_ovl_links=$(find "$OVL" -type l -print) || { echo "cannot walk overlay $OVL" >&2; exit 1; }
[ -z "$_ovl_links" ] || { echo "symlinks in container overlay: $_ovl_links" >&2; exit 1; }
for _f in "$OVL/opt/changxing60/bin/changxing60-vpn" "$OVL/etc/init.d/changxing60-vpn" "$OVL/etc/changxing60/vpn.conf"; do
    [ -f "$_f" ] || { echo "overlay file missing: $_f" >&2; exit 1; }
done
# sha256 + ELF gates: neither input is in this repo, so no digest can be
# pinned here -- the pin comes from the caller (env, or a .sha256
# sidecar beside the file) and absence of a pin is a failure, not a
# silent pass. A swapped/wrong-arch sing-box or a corrupted base
# tarball otherwise shipped green and failed only on the phone.
check_sha() { # file pin-env-name
    _pin=$(eval "printf %s \"\${$2:-}\"")
    if [ -z "$_pin" ] && [ -f "$1.sha256" ]; then
        _pin=$(awk 'NR==1{print $1}' "$1.sha256")
    fi
    case $_pin in *[!0-9a-f]*|'')
        echo "no sha256 pin for $1: set $2=<sha256> or write $1.sha256 (sha256sum $1)" >&2; exit 1 ;;
    esac
    [ "${#_pin}" -eq 64 ] || { echo "bad sha256 pin for $1 (want 64 lowercase hex)" >&2; exit 1; }
    _have=$(sha256sum "$1" 2>/dev/null || shasum -a 256 "$1") || { echo "no sha256sum/shasum for $1" >&2; exit 1; }
    [ "${_have%% *}" = "$_pin" ] || { echo "sha256 mismatch for $1: got ${_have%% *}, pinned $_pin" >&2; exit 1; }
    echo "sha256 ok: $1"
}
check_sha "$BASE" CHANGXING60_CONTAINER_BASE_SHA256
check_sha "$OVL/opt/changxing60/bin/sing-box" CHANGXING60_SING_BOX_SHA256
# ARM64 ELF (ET_EXEC/ET_DYN), same od header check as build-rootfs.sh.
head -c 20 "$OVL/opt/changxing60/bin/sing-box" | od -An -tx1 | tr -d ' \n' |
    grep -qE '^7f454c460201[0-9a-f]{20}(0200|0300)b700$' ||
    { echo "sing-box is not an ARM64 ELF executable: $OVL/opt/changxing60/bin/sing-box" >&2; exit 1; }

# Validate the base tarball before extracting: a member escaping via
# ../ or an absolute path, or a hardlink out of the tree, would write
# onto the build host. Absolute symlink targets are normal rootfs
# content; a later member traversing one is refused by tar itself.
python3 - "$BASE" <<'PYEOF' || exit 1
import posixpath, sys, tarfile
try:
    tf = tarfile.open(sys.argv[1], 'r:gz')
except Exception as e:
    sys.exit('container base tarball is not a readable .tar.gz: %s' % e)
for m in tf:
    clean = posixpath.normpath(m.name)
    if m.name.startswith('/') or clean == '..' or clean.startswith('../'):
        sys.exit('container base tar member escapes extraction root: ' + m.name)
    if m.islnk() and (m.linkname.startswith('/') or
                      posixpath.normpath(m.linkname).startswith('../')):
        sys.exit('container base tar hardlink escapes extraction root: ' + m.name)
    if m.isdev() and not (clean == 'dev' or clean.startswith('dev/')):
        sys.exit('container base tar device member outside dev/: ' + m.name)
PYEOF
WORK=$(mktemp -d)
PART=$OUT.part.$$
trap 'rm -rf "$WORK"; rm -f "$PART"' EXIT
mkdir -p "$WORK/r"
tar -xzf "$BASE" -C "$WORK/r"
# Destination components the overlay copy and seds write through must
# not be symlinks in the base tree (cp/sed would follow them out).
for _d in etc etc/init.d etc/config etc/rc.d opt; do
    [ ! -L "$WORK/r/$_d" ] || { echo "base rootfs $_d is a symlink" >&2; exit 1; }
done

# overlay: /opt/changxing60/bin/{sing-box,changxing60-vpn}, /etc/init.d/changxing60-vpn, /etc/changxing60/vpn.conf
cp -a "$OVL/opt" "$WORK/r/"
cp -a "$OVL/etc/init.d" "$WORK/r/etc/"
mkdir -p "$WORK/r/etc/changxing60"
cp "$OVL/etc/changxing60/vpn.conf" "$WORK/r/etc/changxing60/"
chmod 755 "$WORK/r/opt/changxing60/bin/sing-box" "$WORK/r/opt/changxing60/bin/changxing60-vpn" "$WORK/r/etc/init.d/changxing60-vpn"

# enable our service the way the tarball enables the others (rc.common needs ubus, absent here)
ln -sf ../init.d/changxing60-vpn "$WORK/r/etc/rc.d/S99changxing60-vpn"

# config: LuCI/uhttpd listens on all interfaces (the hotspot subnet is the LAN);
# dnsmasq: only DNS on the hotspot subnet (Android's own DHCP already serves the AP clients),
#           so the default dhcp-facing config stays but nothing conflicts
# sed gates: a missing file or a pattern that no longer matches must
# fail here, not ship the stock config (the old || true pair, one of
# them dead, hid both).
[ -f "$WORK/r/etc/config/uhttpd" ] || { echo "etc/config/uhttpd missing in base tarball" >&2; exit 1; }
grep -q '^list listen_http' "$WORK/r/etc/config/uhttpd" || { echo "no listen_http line in etc/config/uhttpd to rewrite" >&2; exit 1; }
sed -i 's/^list listen_http.*/list listen_http 0.0.0.0:80/' "$WORK/r/etc/config/uhttpd"
grep -qx 'list listen_http 0.0.0.0:80' "$WORK/r/etc/config/uhttpd" || { echo "uhttpd listen_http rewrite did not apply" >&2; exit 1; }

# dnsmasq: procd_add_jail hard-codes a ujail sandbox in its init script. ujail drops
# CAP_PERFMON(38) which this Android 5.4 kernel does not know - the jailed dnsmasq
# crash-loops (native buildRootfs does "apk del procd-ujail"; here we strip the jail lines).
[ -f "$WORK/r/etc/init.d/dnsmasq" ] || { echo "etc/init.d/dnsmasq missing in base tarball" >&2; exit 1; }
sed -i '/procd_add_jail/d' "$WORK/r/etc/init.d/dnsmasq"
if grep -q procd_add_jail "$WORK/r/etc/init.d/dnsmasq"; then
    echo "procd_add_jail still in etc/init.d/dnsmasq after sed" >&2; exit 1
fi

# dropbear: off by default (LuCI over the hotspot is the management plane; sshd on a shared
# netns would fight Android for port 22 anyway)
rm -f "$WORK/r/etc/rc.d/"*dropbear 2>/dev/null || true

# firewall4/nftables: the stock kernel has no nftables - make sure fw4 never starts
rm -f "$WORK/r/etc/rc.d/"*firewall 2>/dev/null || true

# --- shared-netns / shared-kernel safety audit (2026-09-20, chroot shares them with Android) ---
# netifd (S20network): would try to manage interfaces/IPs in Android's netns; the armsr tarball
#   ships no etc/config/network so it would only idle, but it must never get config to act on.
# odhcpd (S35): IPv6 RA/DHCPv6 - would fight Android's own ipv6 stack on the hotspot.
# packet_steering (S25): rewrites RPS sysctls - shared-kernel tunable, Android may not expect it.
# sysntpd (S98): settimeofday would jump the shared clock - time sync is Android's job.
# gpio_switch (S94/K10): no gpio platform devices on this phone; dead weight.
# sysupgrade / owut / luci-app-attendedsysupgrade: MUST NOT exist in a container - sysupgrade
# dd-writes the whole "firmware" device (here: the phone's /dev/sda) = instant brick.
#   The native-install build (openwrt/build-rootfs.sh) already strips these; the container
#   build missed it. Remove binaries, LuCI UI, menus, ACLs, apk metadata, config and uci-defaults.
rm -f  "$WORK/r/sbin/sysupgrade" \
       "$WORK/r/usr/bin/owut" \
       "$WORK/r/usr/share/rpcd/acl.d/luci-app-attendedsysupgrade.json" \
       "$WORK/r/usr/share/luci/menu.d/luci-app-attendedsysupgrade.json" \
       "$WORK/r/etc/sysupgrade.conf" \
       "$WORK/r/etc/owut.d/pre-install.sh" \
       "$WORK/r/lib/upgrade/keep.d/owut"
rm -f  "$WORK/r/lib/apk/packages/"*owut* \
       "$WORK/r/lib/apk/packages/"*attendedsysupgrade* \
       "$WORK/r/etc/uci-defaults/"*attendedsysupgrade* \
       "$WORK/r/etc/uci-defaults/51-attendedsysupgrade-owut"
rm -rf "$WORK/r/www/luci-static/resources/view/attendedsysupgrade" "$WORK/r/etc/owut.d"

rm -f "$WORK/r/etc/rc.d/"*network \
      "$WORK/r/etc/rc.d/"*odhcpd \
      "$WORK/r/etc/rc.d/"*packet_steering \
      "$WORK/r/etc/rc.d/"*sysntpd \
      "$WORK/r/etc/rc.d/"*gpio_switch

# Residual scan: every removal above is a glob/rm -f that succeeds
# whether or not it removed anything; assert none of the dangerous
# payloads or service links survived into the tarball.
leftover=$(find "$WORK/r/etc/rc.d" \( -name '*dropbear' -o -name '*firewall' -o -name '*network' \
    -o -name '*odhcpd' -o -name '*packet_steering' -o -name '*sysntpd' -o -name '*gpio_switch' \) -print) || {
    echo "residual rc.d scan failed" >&2; exit 1; }
for f in sbin/sysupgrade usr/bin/owut etc/sysupgrade.conf; do
    [ ! -e "$WORK/r/$f" ] && [ ! -L "$WORK/r/$f" ] || leftover="$leftover $f"
done
att=$(find "$WORK/r" \( -iname '*attendedsysupgrade*' -o -iname '*owut*' \) -print) || {
    echo "residual attendedsysupgrade/owut scan failed" >&2; exit 1; }
leftover="$leftover $att"
case $leftover in *[![:space:]]*)
    echo "residual dangerous payload/service links in container rootfs:$leftover" >&2; exit 1 ;;
esac
mkdir -p "$(dirname "$OUT")"
# Per-process .part: a fixed name raced concurrent builds and a stale
# part from a killed run looked like a finished tarball.
tar -czf "$PART" -C "$WORK/r" . && mv "$PART" "$OUT"
echo "built $OUT"
du -h "$OUT"
