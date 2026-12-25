#!/bin/sh
storage_update_id() {
    if [ "$(cat /sys/class/block/$1/device/type 2>/dev/null)" = SD ]; then
        cat /sys/class/block/$1/device/cid
    else
        e5_storage_identity "$1"
    fi
}
# Prepare only: the mounted root is never overwritten from the running system.
set -eu
. "${1:?upload directory}/storage.sh"
stage=${1:?upload directory}
case "${E5_NV_POLICY:-preserve}" in preserve|original) ;; *) exit 2 ;; esac
case "$stage" in /.e5-upload-*) token=${stage#/.e5-upload-} ;; *) exit 1 ;; esac
case "$token" in ''|*[!0-9a-f]*) exit 1 ;; esac
[ "${#token}" = 32 ] && [ ! -L "$stage" ]
if [ ! -f /etc/e5/part-root ] && [ ! -f /etc/e5/sd-root ]; then
    E5_IMAGE_SIZE=${E5_IMAGE_SIZE:?} E5_NV_ARCHIVE="$stage/nv.tar" sh "$stage/device-install-image.sh" "$stage/openwrt.ext4.gz"
    exit
fi
exec 9>/run/e5-part-update.lock
flock -n 9 || { echo 'another partition update is running' >&2; exit 1; }
[ ! -e /.e5-update/request ] || { echo 'an update is already pending' >&2; exit 1; }
[ ! -L /.e5-update ] || { echo 'unsafe update staging directory' >&2; exit 1; }
kind=part
[ ! -f /etc/e5/sd-root ] || kind=sd
dev=$(cat "/run/e5linux/$kind-root-dev")
node=${dev##*/}; disk=$(e5_storage_root_disk "$node")
[ -b "$dev" ]
if [ "$kind" = part ]; then
    grep -qx PARTNAME=e5root "/sys/class/block/$node/uevent"
else
    [ "$(cat /sys/class/block/$disk/device/type)" = SD ]
fi
[ "$(awk '$2=="/" {print $1}' /proc/mounts | tail -1)" = "$dev" ]
source_profile=${E5_UPDATE_SOURCE_PROFILE:-${E5_UPDATE_PROFILE:?}}
case "$source_profile:${E5_UPDATE_PROFILE:?}" in *[!a-z0-9:-]*|:*|*:) exit 1 ;; esac
[ "$(cat /etc/e5/device-profile)" = "$source_profile" ]
bytes=$(( $(cat "/sys/class/block/$node/size") * 512 ))
[ "${E5_IMAGE_SIZE:?}" -le "$bytes" ]
case "${E5_IMAGE_SHA256:?}" in *[!0-9a-f]*|'') exit 1 ;; esac
[ "${#E5_IMAGE_SHA256}" = 64 ]
gzip -t "$stage/openwrt.ext4.gz"
# Persistent staging lives on the selected root; Android userdata is untouched.
mkdir -p /.e5-update
chmod 700 /.e5-update
cp "$stage/openwrt.ext4.gz" "$stage/ext4-tools.tar" /.e5-update/
if [ "${E5_NV_POLICY:-preserve}" = original ]; then
    [ -s "$stage/nv.tar" ]
    cp "$stage/nv.tar" /.e5-update/nv-original.tar
    (cd /.e5-update && sha256sum nv-original.tar > nv-original.sha256)
fi
view=$(mktemp -d /tmp/e5-update-view.XXXXXX)
trap 'umount "$view" 2>/dev/null || :; rmdir "$view" 2>/dev/null || :' EXIT
mount --bind / "$view"
# Plain bind excludes the vendor chroot's live proc/sys/dev bind mounts.
cd "$view"
firmware=
for name in lib/firmware/wcnmodem.bin lib/firmware/gnssmodem.bin lib/firmware/wifi_board_config*.ini \
    lib/firmware/bt_configure_pskey.ini lib/firmware/bt_configure_rf.ini; do
    # opt/changxing60/android (52MiB vendor subset) is baked into every image;
    # preserving it would only bloat the RAM payload.
    [ ! -e "$name" ] || firmware="$firmware $name"
done
[ -s lib/firmware/wcnmodem.bin ] && [ -x opt/changxing60/android/vendor/bin/modem_control ]
tar -cf /.e5-update/firmware.tar $firmware
# Settings manifest = OpenWrt's official backup list: /etc/sysupgrade.conf
# (user + changxing60 private state) union /lib/upgrade/keep.d/* (each
# package's declared conffiles, e.g. etc/config, etc/shadow, etc/passwall).
# No hardcoded copy to drift: a package that ships keep.d is preserved
# automatically. The private paths are repeated here only as a transition
# fallback -- this script runs on the OLD root, whose sysupgrade.conf may
# predate them; dedup below collapses the overlap on newer roots.
# Older initramfs updaters do not protect every integrated screen app/version
# file after restoring /etc. Exclude image-owned files at the source as well,
# so updating from an old boot cannot overwrite the incoming image's eSIM UI.
# BEGIN image-owned-settings-filter
exclude=$(mktemp "${TMPDIR:-/tmp}/e5-settings-exclude.XXXXXX")
settings_list=$(mktemp "${TMPDIR:-/tmp}/e5-settings-list.XXXXXX")
settings_raw=$(mktemp "${TMPDIR:-/tmp}/e5-settings-raw.XXXXXX")
settings_dirs=$(mktemp "${TMPDIR:-/tmp}/e5-settings-dirs.XXXXXX")
trap 'rm -f "$exclude" "$settings_list" "$settings_raw" "$settings_dirs" "$settings_list.raw" "$settings_raw.raw" "$exclude.raw"; umount "$view" 2>/dev/null || :; rmdir "$view" 2>/dev/null || :' EXIT
# Image-owned files must not ride settings.tar over the incoming image:
# e5 version stamps, infoscreen plugins, and the changxing60 build
# stamps inside the otherwise-preserved /etc/changxing60/.
printf '%s\n' etc/e5-infoscreen/plugins/phone etc/e5-infoscreen/plugins/esim \
    etc/e5/image-version etc/e5/image-form etc/e5/build-time etc/e5/release.json \
    etc/e5/build.json etc/e5/feature-port.json etc/e5/device-profile \
    etc/changxing60/overlay-marker etc/changxing60/apk-packages.txt \
    etc/changxing60/vendor-candidates > "$exclude.raw"
# tar -X gets exact + /* variants: BusyBox tar subtree exclusion is
# unverified, cover both semantics.
while IFS= read -r ex; do printf '%s\n%s/*\n' "$ex" "$ex"; done < "$exclude.raw" > "$exclude"
rm -f "$exclude.raw"
# Raw manifest to a file first (no pipeline): ash has no pipefail, and a
# silently truncated list is exactly the lost-settings failure mode.
# awk 1 per file so a missing trailing newline cannot glue two entries.
{
    [ ! -f etc/sysupgrade.conf ] || awk 1 etc/sysupgrade.conf
    for keep in lib/upgrade/keep.d/*; do
        [ ! -f "$keep" ] || awk 1 "$keep"
    done
    # Official third source: apk changed conffiles. conffiles_static
    # lines are "<path> <sha256>"; keep only files whose hash moved.
    for static in lib/apk/packages/*.conffiles_static; do
        [ -f "$static" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            hash=${line##* }; name=${line% *}; rel=${name#/}
            case "$rel" in ''|/*|..|../*|*/..|*/../*) continue ;; esac
            [ -f "$rel" ] && [ ! -L "$rel" ] || continue
            cur=$(sha256sum "$rel"); cur=${cur%% *}
            [ "$cur" = "$hash" ] || echo "$name"
        done < "$static"
    done
    # luci-add-conffiles dynamically adds nixio certs; mirror it.
    echo /etc/nixio/
    printf '%s\n' /etc/changxing60/ /etc/unisoc-modem/ /etc/crontabs/ \
        /opt/changxing60/charge-cap /opt/changxing60/charge-floor \
        /etc/musegadget/
    if [ "${E5_NV_POLICY:-preserve}" = original ] || [ ! -d opt/e5/nv ]; then
        echo /etc/e5-nv
    fi
} > "$settings_raw.raw"
sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    -e 's#^/##' -e 's#/\*$##' -e 's#/$##' "$settings_raw.raw" > "$settings_raw"
sort -u "$settings_raw" > "$settings_list.raw"
rm -f "$settings_raw" "$settings_raw.raw"
while IFS= read -r name; do
    case "$name" in ''|/*|..|../*|*/..|*/../*|*\**) continue ;; esac
    [ -e "$name" ] || [ -L "$name" ] || continue
    skip=
    while IFS= read -r ex; do
        case "$ex" in */'*') continue ;; esac
        case "$name" in "$ex"|"$ex"/*) skip=1; break ;; esac
    done < "$exclude"
    [ -z "$skip" ] || continue
    echo "$name"
done < "$settings_list.raw" > "$settings_raw"
# Drop entries covered by a kept parent directory. Line-based dir list
# (space paths survive); symlinked dirs do not cover children, tar
# stores only the link itself for them.
: > "$settings_list"; : > "$settings_dirs"
while IFS= read -r name; do
    covered=
    while IFS= read -r dir; do
        case "$name" in "$dir"|"$dir"/*) covered=1; break ;; esac
    done < "$settings_dirs"
    [ -z "$covered" ] || continue
    echo "$name" >> "$settings_list"
    if [ -d "$name" ] && [ ! -L "$name" ]; then echo "$name" >> "$settings_dirs"; fi
done < "$settings_raw"
rm -f "$settings_list.raw" "$settings_raw" "$settings_dirs"
[ -s "$settings_list" ] || { echo 'settings manifest is empty; refusing to stage update' >&2; exit 1; }
tar -cf /.e5-update/settings.tar -X "$exclude" -T "$settings_list"
echo "settings.tar: $(du -k /.e5-update/settings.tar | awk '{print $1}') KiB, $(wc -l < "$settings_list") manifest entries"
rm -f "$exclude" "$settings_list"
# END image-owned-settings-filter
cd /
umount "$view"; rmdir "$view"; trap - EXIT
cd /.e5-update
tar -tf settings.tar >/dev/null; tar -tf firmware.tar >/dev/null; tar -tf ext4-tools.tar >/dev/null
sha256sum openwrt.ext4.gz firmware.tar settings.tar ext4-tools.tar > SHA256SUMS
sha256sum -c SHA256SUMS
payload=$(du -k openwrt.ext4.gz firmware.tar settings.tar ext4-tools.tar | awk '{s+=$1} END {print s}')
nv_kib=0
if [ -f "$stage/nv.tar" ]; then nv_kib=$(du -k "$stage/nv.tar" | awk '{print $1}'); fi
# The desktop snapshot and running browser/services disappear on reboot. Do
# not compare their current MemAvailable with the *offline* payload budget.
# Early initramfs still checks its actual MemAvailable before any root write.
total_kib=$(awk '/MemTotal:/ {print $2}' /proc/meminfo)
required_kib=$((payload + nv_kib + 262144))
[ "$total_kib" -gt "$required_kib" ] || {
    echo "not enough physical memory for offline update: need ${required_kib} KiB, total ${total_kib} KiB; request not armed" >&2; exit 1;
}
cid=$(storage_update_id "$disk")
{
    echo VERSION=1; echo KIND="$kind"; echo CID="$cid"; echo ROOT_BYTES="$bytes"
    echo RAW_BYTES="$E5_IMAGE_SIZE"; echo RAW_SHA256="$E5_IMAGE_SHA256"
    echo PROFILE="$E5_UPDATE_PROFILE"
    if [ "$source_profile" != "$E5_UPDATE_PROFILE" ]; then echo SOURCE_PROFILE="$source_profile"; fi
    if [ "${E5_NV_POLICY:-preserve}" = original ]; then echo NV_POLICY=original; fi
} > request.ready
sync
echo '== staged offline root update (no partition changes); settings and firmware saved'
