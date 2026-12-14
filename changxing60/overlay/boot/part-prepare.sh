# vendored 2026-12-12 from 217heidai/e5-linux boot/part-prepare.sh (e5 HEAD b26162f when labelled); re-sync from upstream, do not edit locally.
# Local divergence 2026-12-14 (review 13): power-loss resume below -- upstream re-sync must carry it or the fix is lost.
# Local divergence 2026-12-14 (review 22): format gate right after field validation -- same re-sync rule.
# Local divergence 2026-12-14 (review 17): misc PARTNAME/same-disk check + bs=512 marker zeroing -- same re-sync rule.
# Destructive first stage, activated by a device-bound boot command line.
# Userdata is never read/mounted. The stock recovery owns formatting/encryption.
part_prepare() {
    local request token cid node start previous target need bc extra dev disk u root_start mark actual rc part_rejected cur_size e5node prepared magic miscnode
    request=$(boot_arg e5.part_prepare)
    [ -n "$request" ] || return 0
    . /etc/part-progress.sh
    part_progress_start
    echo '1/3 verifying destructive partition plan' > /run/part-status
    # Nothing is written until the plan has passed every check.  A request that
    # fails one is not a failure of this boot: the device must go on and boot
    # what it would have booted without the request at all (Android), instead of
    # parking in the initramfs.  part_reject only marks the failure and stops the
    # progress heartbeat -- a `return` inside it would return from the helper, not
    # from here -- and the gate after the checks is what leaves this function.
    # Only a failure after the first destructive write returns 1, which boot/init
    # turns into part_fail and a wait for inspection.
    part_reject() {
        [ -n "${part_rejected:-}" ] && return 0
        part_rejected=1
        part_stop
        log "stage=part-prepare rejected-request"
        return 0
    }
    # Colon-delimited literals only; never source/eval a request.
    IFS=: read -r token cid node start previous target need bc extra <<EOF
$request
EOF
    [ -z "$extra" ] && [ "${#token}" = 32 ] && [ "${#cid}" = 32 ] && [ "${#bc}" = 64 ] || part_reject
    case "$token$cid$bc" in *[!0-9a-f]*) part_reject ;; esac
    case "$node" in mmcblk[0-9]*p[0-9]*|sd[a-z]*[0-9]*) ;; *) part_reject ;; esac
    case "$node" in *[!a-z0-9]*) part_reject ;; esac
    for actual in "$start" "$previous" "$target" "$need"; do
        case "$actual" in ''|0*|*[!0-9]*) part_reject ;; esac
        [ "${#actual}" -le 12 ] || part_reject
    done
    # Format gate: leave now, before any field is used as a device name or in
    # arithmetic. Continuing past a reject fed malformed fields to $((...)) and
    # /sys paths; an arithmetic expansion error can exit this shell -- PID 1 --
    # instead of falling through to the normal (Android) boot path. return 0:
    # a rejected request is not a failure of this boot (see part_reject above).
    [ -z "$part_rejected" ] || return 0
    actual=$(e5_storage_parent "$node") || part_reject
    dev=/dev/$node disk=/dev/$actual
    [ -b "$dev" ] && [ -b "$disk" ] && [ -b "$misc" ] || part_reject
    [ "$(e5_storage_identity "$actual")" = "$cid" ] || part_reject
    grep -qx PARTNAME=userdata /sys/class/block/$node/uevent || part_reject
    # $misc comes from init's anchor, but the BCB/BC writes below must not trust
    # it blindly: it has to be the misc partition on the same disk as userdata.
    miscnode=${misc##*/}
    grep -qx PARTNAME=misc /sys/class/block/$miscnode/uevent 2>/dev/null || part_reject
    [ "$(e5_storage_parent "$miscnode" 2>/dev/null)" = "$actual" ] || part_reject
    [ "$(cat /sys/class/block/$node/start)" = "$start" ] || part_reject
    cur_size=$(cat /sys/class/block/$node/size)
    [ -z "$(ls -A /sys/class/block/$node/holders)" ] || part_reject
    awk -v n="$(cat /sys/class/block/$node/dev)" '$3 == n {yes=1} END {exit !yes}' /proc/self/mountinfo && part_reject
    case "$target$need$previous" in
        *[!0-9]*) part_reject ;;
        *) [ "$target" -ge 4194304 ] && [ "$need" -ge 4194304 ] &&
               [ "$((target + need))" -le "$previous" ] || part_reject ;;
    esac
    # Power-loss recovery. The carve and the recovery-wipe trigger are not one
    # atomic step: a cut after the carve (before or after the marker write,
    # before the BCB commit) used to leave userdata shrunk, e5root reserved,
    # the wipe never triggered, and every later boot rejecting the request on
    # geometry -- Android then faced a filesystem larger than its partition
    # with no path forward. That state is recognisable exactly: userdata is
    # already $target, e5root sits at start+target with size $need, it holds
    # no ext4 yet (an installed rootfs must never be re-wiped, marker or not),
    # and the transaction marker, when the cut came after it was written,
    # carries this request's token. A marker for another token is somebody
    # else's transaction: reject. Recognised -> resume at the BCB commit,
    # skipping the carve. Anything else must be the fresh geometry.
    root_start=$((start + target))
    e5node=$(e5_storage_part e5root "$actual" 2>/dev/null)
    prepared=
    if [ "$cur_size" = "$target" ] && [ -n "$e5node" ] && [ -b "/dev/$e5node" ] &&
       [ "$(cat /sys/class/block/$e5node/start 2>/dev/null)" = "$root_start" ] &&
       [ "$(cat /sys/class/block/$e5node/size 2>/dev/null)" = "$need" ]; then
        magic=$(dd if="/dev/$e5node" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' ')
        mark=$(dd if="/dev/$e5node" bs=512 count=1 2>/dev/null | head -1)
        if [ "$magic" != 53ef ]; then
            case "$mark" in
                "E5-PART-PREPARED-V2 $token") prepared=1 ;;
                'E5-PART-PREPARED-V2 '*) part_reject ;;
                *) prepared=1 ;;   # cut between carve and marker write
            esac
        fi
    fi
    if [ -z "$prepared" ]; then
        [ "$cur_size" = "$previous" ] || part_reject
        [ -z "$e5node" ] || part_reject
    fi
    [ -z "$part_rejected" ] || return 0
    # From here on the disk is modified, so the safety timer must not reboot
    # into a half-prepared layout, and a failure below is a real failure.
    touch /run/stay
    # Prepare the stock recovery message before changing geometry.  BCB occupies
    # bytes 0..2047 (AOSP bootloader_message: command 32 + status 32 + recovery
    # 768 + stage 32 + reserved 1184); the A/B boot control at 2048 is preserved
    # separately.  The vendor flashing tool's erase-userdata writes the same
    # block, zeroed in full -- 0x800 bytes with "boot-recovery" at 0 and
    # "recovery\n--wipe_data\n" at 0x40.
    dd if=/dev/zero of=/run/part-bcb bs=2048 count=1 2>/dev/null || return 1
    printf 'boot-recovery' | dd of=/run/part-bcb conv=notrunc 2>/dev/null || return 1
    printf 'recovery\n--wipe_data\n--reason=e5-part-prepare\n' |
        dd of=/run/part-bcb bs=1 seek=64 conv=notrunc 2>/dev/null || return 1
    printf '%b' "$(echo "$bc" | sed 's/../\\x&/g')" > /run/part-android-bc
    [ "$(wc -c < /run/part-android-bc)" = 32 ] || return 1
    if [ -n "$prepared" ]; then
        log "stage=part-prepare resuming-after-power-loss"
        echo '2/3 partition already prepared; resuming' > /run/part-status
    else
        echo '2/3 rebuilding userdata and reserving OpenWrt partition' > /run/part-status
        /usr/bin/ucode /usr/share/e5-gpt carve-userdata "$disk" "$target" "$need" "$previous" > /run/part-carve.log 2>&1 || return 1
        actual=$(/usr/bin/ucode /usr/share/e5-gpt list "$disk") || return 1
        [ "$(echo "$actual" | awk '$4 == "e5root" {print $2, $3}')" = "$root_start $((root_start + need - 1))" ] || return 1
        # A durable transaction marker belongs to the new root, not erased /data.
        # A second boot recognises it (with the geometry) and resumes at the BCB
        # commit instead of repeating the carve or rejecting the request.
        printf 'E5-PART-PREPARED-V2 %s\n' "$token" > /run/part-prepared
        # bs=512: root_start is in 512-byte sectors and need not be 4 KiB
        # aligned; bs=4096 seek=root_start/8 truncated and zeroed into the
        # userdata tail before e5root instead of e5root's first 4 KiB.
        dd if=/dev/zero of="$disk" bs=512 seek="$root_start" count=8 conv=notrunc,fsync || return 1
        dd if=/run/part-prepared of="$disk" bs=512 seek="$root_start" conv=notrunc,fsync || return 1
    fi
    echo '3/3 rebooting to stock recovery to format Android data' > /run/part-status
    dd if=/run/part-bcb of="$misc" bs=1 count=2048 conv=notrunc,fsync || return 1
    dd if=/run/part-android-bc of="$misc" bs=1 seek=2048 count=32 conv=notrunc,fsync || return 1
    dd if="$misc" of=/run/part-bcb-check bs=1 count=2048 2>/dev/null
    dd if="$misc" of=/run/part-bc-check bs=1 skip=2048 count=32 2>/dev/null
    cmp -s /run/part-bcb /run/part-bcb-check && cmp -s /run/part-android-bc /run/part-bc-check || return 1
    sync; persist
    sleep 3
    reboot -f
    return 1
}
