#!/bin/bash
# diy-part2: after feeds install, before defconfig (P3TERX pattern, as in
# 217heidai/OpenWrt-Builder). Package set mirrors device /etc/apk/world
# (2026-12-29), minus vendor kernel. PassWall/NestingDNS from
# OpenWrt-Packages feed (openwrt-25.12).
set -e

config_del(){ sed -i "s/CONFIG_$1=y/# CONFIG_$1 is not set/" .config; grep -q "# CONFIG_$1 is not set" .config || echo "# CONFIG_$1 is not set" >> .config; }
config_add(){ sed -i "s/# CONFIG_$1 is not set/CONFIG_$1=y/" .config; grep -q "CONFIG_$1=y" .config || echo "CONFIG_$1=y" >> .config; }
pkg_add(){ config_add "PACKAGE_$1"; }
pkg_del(){ config_del "PACKAGE_$1"; }

# --- Target ---
config_add TARGET_armsr
config_add TARGET_armsr_armv8
config_add TARGET_armsr_armv8_DEVICE_generic
config_add TARGET_ROOTFS_TARGZ
config_del TARGET_ROOTFS_SQUASHFS
config_del TARGET_ROOTFS_EXT4FS
config_add CCACHE
config_add DEVEL

# --- Optimization ---
sed -i '/^CONFIG_TARGET_OPTIMIZATION=/d' .config
echo 'CONFIG_TARGET_OPTIMIZATION="-O2 -pipe -march=armv8.2-a+dotprod -mtune=cortex-a76"' >> .config
config_del KERNEL_DEBUG_INFO
config_del KERNEL_DEBUG_INFO_BTF
config_del KERNEL_DEBUG_KERNEL
config_del KERNEL_DEBUG_FS
config_del USE_LTO
config_del PKG_FORTIFY_SOURCE_1
config_del PKG_FORTIFY_SOURCE_2
config_add PKG_FORTIFY_SOURCE_0

# --- LuCI / PassWall / NestingDNS ---
for p in \
    luci \
    luci-app-passwall \
    luci-i18n-passwall-zh-cn \
    luci-app-nestingdns \
    luci-theme-argon \
    luci-i18n-argon-config-zh-cn \
    luci-i18n-base-zh-cn \
    luci-i18n-firewall-zh-cn \
    luci-i18n-package-manager-zh-cn \
    uhttpd \
    ucode-mod-fs \
    ucode-mod-ubus \
    ucode-mod-uci \
    ucode-mod-uloop \
    ucode-mod-socket \
    liblucihttp-ucode
do
    pkg_add $p
done

# --- WiFi / network ---
for p in \
    wpad-basic-mbedtls \
    wifi-scripts \
    iwinfo \
    wireless-regdb \
    iw \
    ip-full \
    ethtool \
    dnsmasq-full \
    ca-bundle \
    curl \
    zoneinfo-asia
do
    pkg_add $p
done

# --- Tools ---
for p in \
    bash \
    coreutils-stty \
    strace \
    lsof \
    iperf3 \
    mtr \
    socat \
    drill \
    usbutils \
    htop \
    iftop \
    nload \
    openssl-util \
    resize2fs \
    flock \
    patch
do
    pkg_add $p
done

# --- Bluetooth / system ---
for p in \
    bluez-utils \
    bluez-daemon \
    dbus \
    default-settings \
    default-settings-chn \
    autocore \
    automount \
    block-mount \
    e2fsprogs
do
    pkg_add $p
done

# --- Python (musegadget) ---
for p in \
    python3 \
    python3-light \
    python3-cryptography \
    python3-dbus-fast
do
    pkg_add $p
done

# --- Delete: armsr default NIC kmods (vendor 5.4, unused) ---
for p in \
    kmod-atlantic \
    kmod-bcmgenet \
    kmod-e1000e \
    kmod-mvneta \
    kmod-mvpp2 \
    kmod-octeontx2-net \
    kmod-vmxnet3 \
    kmod-amazon-ena \
    kmod-dwmac-imx \
    kmod-dwmac-rockchip \
    kmod-dwmac-sun8i \
    kmod-fsl-dpaa1-net \
    kmod-fsl-dpaa2-net \
    kmod-fsl-enetc-net \
    kmod-fsl-fec \
    kmod-fsl-mc-dpio \
    kmod-fsl-pcs-lynx \
    kmod-fsl-xgmac-mdio \
    kmod-renesas-net-avb \
    kmod-macsec \
    kmod-macvlan \
    kmod-acpi-mdio \
    kmod-gpio-pca953x \
    kmod-i2c-mux \
    kmod-i2c-mux-pca954x \
    kmod-phy-aquantia \
    kmod-phy-bcm7xxx \
    kmod-phy-broadcom \
    kmod-phy-marvell \
    kmod-phy-marvell-10g \
    kmod-phy-realtek \
    kmod-phy-smsc \
    kmod-sfp \
    kmod-ptp \
    kmod-pps \
    kmod-rtc-rx8025 \
    kmod-wdt-sp805 \
    kmod-net-selftests \
    kmod-fixed-phy \
    kmod-libphy \
    kmod-phylib-broadcom \
    kmod-phylink \
    kmod-mii \
    kmod-mdio-bcm-unimac \
    kmod-mdio-bus-mux \
    kmod-mdio-devres \
    kmod-mdio-gpio \
    kmod-marvell-mdio \
    kmod-of-mdio \
    kmod-pcs-xpcs \
    kmod-regmap-core \
    kmod-regmap-i2c \
    kmod-hwmon-core \
    kmod-i2c-core \
    kmod-input-core \
    kmod-input-evdev \
    kmod-hid
do
    pkg_del $p
done

# --- Delete: fs / USB storage ---
for p in \
    kmod-fs-ntfs3 \
    kmod-fs-exfat \
    kmod-fs-vfat \
    ntfs3-mount \
    kmod-usb-storage \
    kmod-usb-storage-extras \
    kmod-usb-storage-uas \
    kmod-scsi-core \
    kmod-nls-cp437 \
    kmod-nls-iso8859-1
do
    pkg_del $p
done

# --- Delete: PPP ---
for p in \
    ppp \
    ppp-mod-pppoe \
    luci-proto-ppp \
    kmod-ppp \
    kmod-pppoe \
    kmod-pppox \
    kmod-mppe \
    kmod-slhc
do
    pkg_del $p
done

# --- Delete: misc ---
for p in \
    luci-theme-bootstrap \
    haproxy \
    geoview \
    tcping \
    unzip \
    attendedsysupgrade \
    luci-i18n-attendedsysupgrade-zh-cn \
    grub2-efi-arm
do
    pkg_del $p
done
