#!/bin/sh
# Animated "Updating" page for the offline update: load the display stack
# (not in the boot module set, so the panel otherwise keeps the bootloader
# logo for minutes and looks hung) and exec the painter. Best-effort only:
# any failure leaves the update running blind, exactly as before.
# Load order mirrors rootfs display-modules; trusty-ipc is already in the
# boot set. Runs in the background from part-update.sh.
for m in unisoc-iommu zte_lcdbl_vsp_vsn sprd-vpu-pd pwm-sprd trusty-ipc sprd-drm; do
    grep -q "^$(echo "$m" | tr - _) " /proc/modules 2>/dev/null && continue
    [ -f "/linux-modules/$m.ko" ] || { echo "part-screen: missing $m.ko"; exit 1; }
    insmod "/linux-modules/$m.ko" || { echo "part-screen: insmod $m failed"; exit 1; }
done
# Deferred probe: the sprd card can appear seconds after insmod returns.
for n in 1 2 3 4 5 6 7 8 9 10; do
    for c in /sys/class/drm/card[0-9]*; do
        case $(readlink "$c/device/driver" 2>/dev/null) in
            *sprd*) exec /bin/part-screen ;;
        esac
    done
    sleep 1
done
echo "part-screen: no sprd DRM card after 10s"
exit 1
