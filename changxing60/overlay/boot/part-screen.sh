#!/bin/sh
# Animated "Updating" page for the offline update: load the display stack
# (not in the boot module set, so the panel otherwise keeps the bootloader
# logo for minutes and looks hung) and exec the painter. Best-effort only:
# any failure leaves the update running blind, exactly as before.
# Load order mirrors rootfs display-modules; trusty-ipc is not embedded
# here, it must already be up from the boot module set. Runs in the
# background from part-update.sh.
# timeout(1) is in the static busybox (same guard as display-modules): a
# hung module init must not sit on a CPU/lock slowing the root write.
command -v timeout >/dev/null 2>&1 && TO="timeout 15" || TO=
for m in unisoc-iommu zte_lcdbl_vsp_vsn sprd-vpu-pd pwm-sprd trusty-ipc sprd-drm; do
    grep -q "^$(echo "$m" | tr - _) " /proc/modules 2>/dev/null && continue
    if [ ! -f "/linux-modules/$m.ko" ]; then
        if [ "$m" = trusty-ipc ]; then
            # Not embedded on purpose (boot set owns it): say so plainly
            # instead of a generic missing file, and still try sprd-drm --
            # its insmod failure, if the TIPC symbols really are absent,
            # is logged below and the update just runs blind.
            echo "part-screen: trusty-ipc not loaded and not embedded (boot set should have loaded it); panel page may fail, update continues blind"
            continue
        fi
        echo "part-screen: missing $m.ko, update continues blind"
        exit 1
    fi
    echo "part-screen: insmod $m"; $TO insmod "/linux-modules/$m.ko" || { echo "part-screen: insmod $m failed, update continues blind"; exit 1; }
done
# Deferred probe: the sprd card can appear seconds after insmod returns.
for n in $(seq 1 30); do
    for c in /sys/class/drm/card[0-9]*; do
        case $(readlink "$c/device/driver" 2>/dev/null) in
            *sprd*) exec /bin/part-screen ;;
        esac
    done
    sleep 1
done
echo "part-screen: no sprd DRM card after 30s, update continues blind"
exit 1
