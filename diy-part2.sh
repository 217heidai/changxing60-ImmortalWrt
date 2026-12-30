#!/bin/bash
# diy-part2: after feeds install, before defconfig (P3TERX pattern, as in
# 217heidai/OpenWrt-Builder). Package set mirrors what build-rootfs.sh
# installs into the official tarball today (device /etc/apk/world,
# 2026-12-29), minus kernel/kmod (vendor 5.4) and nestingdns (own Release).
set -e

function config_del(){
    yes="CONFIG_$1=y"
    no="# CONFIG_$1 is not set"
    sed -i "s/$yes/$no/" .config
    if ! grep -q "$no" .config; then
        echo "$no" >> .config
    fi
}

function config_add(){
    yes="CONFIG_$1=y"
    no="# CONFIG_$1 is not set"
    sed -i "s/${no}/${yes}/" .config
    if ! grep -q "$yes" .config; then
        echo "$yes" >> .config
    fi
}

function config_package_del(){
    config_del "PACKAGE_$1"
}

function config_package_add(){
    config_add "PACKAGE_$1"
}

# Target: armsr/armv8 generic, rootfs tarball only
config_add TARGET_armsr
config_add TARGET_armsr_armv8
config_add TARGET_armsr_armv8_DEVICE_generic
config_add TARGET_ROOTFS_TARGZ
config_del TARGET_ROOTFS_SQUASHFS
config_del TARGET_ROOTFS_EXT4FS
config_add CCACHE
config_add DEVEL

# 添加
config_package_add luci
config_package_add luci-app-passwall
config_package_add luci-i18n-passwall-zh-cn
config_package_add luci-theme-argon
config_package_add luci-i18n-argon-config-zh-cn
config_package_add luci-i18n-base-zh-cn
config_package_add luci-i18n-firewall-zh-cn
config_package_add luci-i18n-package-manager-zh-cn
config_package_add wpad-basic-mbedtls
config_package_add wifi-scripts
config_package_add iwinfo
config_package_add wireless-regdb
config_package_add iw
config_package_add bash
config_package_add ip-full
config_package_add coreutils-stty
config_package_add ethtool
config_package_add strace

# Speed: rootfs-only build, vendor kernel on device; kernel debug info/BTF
# makes target/linux compile take hours on a 4-core runner (run #3).
config_del KERNEL_DEBUG_INFO
config_del KERNEL_DEBUG_INFO_BTF
config_del KERNEL_DEBUG_KERNEL
config_del KERNEL_DEBUG_FS
config_del USE_LTO

# Pin optimization explicitly: no -mcpu=generic (conflicts with -march,
# broke gcc libitm under -Werror in run #1). defconfig keeps this value.
sed -i '/^CONFIG_TARGET_OPTIMIZATION=/d' .config
echo 'CONFIG_TARGET_OPTIMIZATION="-O2 -pipe -march=armv8.2-a+dotprod -mtune=cortex-a76"' >> .config
config_package_add lsof
config_package_add iperf3
config_package_add mtr
config_package_add socat
config_package_add drill
config_package_add usbutils
config_package_add htop
config_package_add iftop
config_package_add nload
config_package_add openssl-util
config_package_add resize2fs
config_package_add flock
config_package_add bluez-utils
config_package_add bluez-daemon
config_package_add dbus
config_package_add uhttpd
config_package_add ucode-mod-fs
config_package_add ucode-mod-ubus
config_package_add ucode-mod-uci
config_package_add ucode-mod-uloop
config_package_add ucode-mod-socket
config_package_add liblucihttp-ucode
config_package_add ca-bundle
config_package_add curl
config_package_add zoneinfo-asia
config_package_add python3
config_package_add python3-light
config_package_add python3-cryptography
config_package_add python3-dbus-fast
config_package_add patch
config_package_add dnsmasq-full
config_package_add default-settings
config_package_add default-settings-chn
config_package_add autocore
config_package_add automount
config_package_add block-mount
config_package_add e2fsprogs
config_package_add ntfs3-mount

# mbedtls sha512.c: fortify memset always_inline target mismatch with
# -march=armv8.2-a+dotprod+crypto (run #7). Disable fortify.
config_del PKG_FORTIFY_SOURCE_1
config_del PKG_FORTIFY_SOURCE_2
config_add PKG_FORTIFY_SOURCE_0
# openwrt_packages feed packages
config_package_add luci-app-passwall
config_package_add luci-app-nestingdns


