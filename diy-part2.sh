#!/bin/bash
# diy-part2: after feeds install, before defconfig (P3TERX pattern, as in
# 217heidai/OpenWrt-Builder). Package set mirrors device /etc/apk/world
# (2026-12-29), minus vendor kernel. PassWall/NestingDNS from
# OpenWrt-Packages feed (openwrt-25.12).
set -e

config_del(){ sed -i "s/CONFIG_$1=y/# CONFIG_$1 is not set/" .config; grep -q "# CONFIG_$1 is not set" .config || echo "# CONFIG_$1 is not set" >> .config; }
config_add(){ sed -i "s/# CONFIG_$1 is not set/CONFIG_$1=y/" .config; grep -q "CONFIG_$1=y" .config || echo "CONFIG_$1=y" >> .config; }
config_package_add(){ config_add "PACKAGE_$1"; }
config_package_del(){ config_del "PACKAGE_$1"; }

# --- Target ---
config_add TARGET_armsr
config_add TARGET_armsr_armv8
config_add TARGET_armsr_armv8_DEVICE_generic
config_add TARGET_ROOTFS_TARGZ
config_del TARGET_ROOTFS_SQUASHFS
config_del TARGET_ROOTFS_EXT4FS
config_add CCACHE
config_add DEVEL
# vendor kernel is 5.4 (rootfs only, no 6.12 kernel/kmod)
config_add LINUX_5_4

# --- Optimization ---
sed -i '/^CONFIG_TARGET_OPTIMIZATION=/d' .config
echo 'CONFIG_TARGET_OPTIMIZATION="-O3 -pipe -march=armv8.2-a+dotprod -mtune=cortex-a76"' >> .config
config_del KERNEL_DEBUG_INFO
config_del KERNEL_DEBUG_INFO_BTF
config_del KERNEL_DEBUG_KERNEL
config_del KERNEL_DEBUG_FS
config_del USE_LTO
config_del PKG_FORTIFY_SOURCE_1
config_del PKG_FORTIFY_SOURCE_2
config_add PKG_FORTIFY_SOURCE_0

# --- LuCI / PassWall / NestingDNS ---
config_package_add luci 
config_package_add luci-app-passwall 
config_package_add luci-i18n-passwall-zh-cn 
config_package_add luci-app-nestingdns 
config_package_add luci-theme-argon 
config_package_add luci-i18n-argon-config-zh-cn 
config_package_add luci-i18n-base-zh-cn 
config_package_add luci-i18n-firewall-zh-cn 
config_package_add luci-i18n-package-manager-zh-cn 
config_package_add uhttpd 
config_package_add ucode-mod-fs 
config_package_add ucode-mod-ubus 
config_package_add ucode-mod-uci 
config_package_add ucode-mod-uloop 
config_package_add ucode-mod-socket 
config_package_add liblucihttp-ucode

# --- WiFi / network ---
config_package_add wpad-basic-mbedtls 
config_package_add wifi-scripts 
config_package_add iwinfo 
config_package_add wireless-regdb 
config_package_add iw 
config_package_add ip-full 
config_package_add ethtool 
config_package_add dnsmasq-full 
config_package_add ca-bundle 
config_package_add curl 
config_package_add zoneinfo-asia

# --- Tools ---
config_package_add bash 
config_package_add coreutils-stty 
config_package_add strace 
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
config_package_add patch

# --- Bluetooth / system ---
config_package_add bluez-utils 
config_package_add bluez-daemon 
config_package_add dbus 
config_package_add default-settings 
config_package_add default-settings-chn 
config_package_add autocore 
config_package_add automount 
config_package_add block-mount 
config_package_add e2fsprogs

# --- Python (musegadget) ---
config_package_add python3 
config_package_add python3-light 
config_package_add python3-cryptography 
config_package_add python3-dbus-fast

# --- Delete: armsr default NIC kmods (vendor 5.4, unused) ---
config_package_del kmod-atlantic 
config_package_del kmod-bcmgenet 
config_package_del kmod-e1000e 
config_package_del kmod-mvneta 
config_package_del kmod-mvpp2 
config_package_del kmod-octeontx2-net 
config_package_del kmod-vmxnet3 
config_package_del kmod-amazon-ena 
config_package_del kmod-dwmac-imx 
config_package_del kmod-dwmac-rockchip 
config_package_del kmod-dwmac-sun8i 
config_package_del kmod-fsl-dpaa1-net 
config_package_del kmod-fsl-dpaa2-net 
config_package_del kmod-fsl-enetc-net 
config_package_del kmod-fsl-fec 
config_package_del kmod-fsl-mc-dpio 
config_package_del kmod-fsl-pcs-lynx 
config_package_del kmod-fsl-xgmac-mdio 
config_package_del kmod-renesas-net-avb 
config_package_del kmod-macsec 
config_package_del kmod-macvlan 
config_package_del kmod-acpi-mdio 
config_package_del kmod-gpio-pca953x 
config_package_del kmod-i2c-mux 
config_package_del kmod-i2c-mux-pca954x 
config_package_del kmod-phy-aquantia 
config_package_del kmod-phy-bcm7xxx 
config_package_del kmod-phy-broadcom 
config_package_del kmod-phy-marvell 
config_package_del kmod-phy-marvell-10g 
config_package_del kmod-phy-realtek 
config_package_del kmod-phy-smsc 
config_package_del kmod-sfp 
config_package_del kmod-ptp 
config_package_del kmod-pps 
config_package_del kmod-rtc-rx8025 
config_package_del kmod-wdt-sp805 
config_package_del kmod-net-selftests 
config_package_del kmod-fixed-phy 
config_package_del kmod-libphy 
config_package_del kmod-phylib-broadcom 
config_package_del kmod-phylink 
config_package_del kmod-mii 
config_package_del kmod-mdio-bcm-unimac 
config_package_del kmod-mdio-bus-mux 
config_package_del kmod-mdio-devres 
config_package_del kmod-mdio-gpio 
config_package_del kmod-marvell-mdio 
config_package_del kmod-of-mdio 
config_package_del kmod-pcs-xpcs 
config_package_del kmod-regmap-core 
config_package_del kmod-regmap-i2c 
config_package_del kmod-hwmon-core 
config_package_del kmod-i2c-core 
config_package_del kmod-input-core 
config_package_del kmod-input-evdev 
config_package_del kmod-hid

# --- Delete: fs / USB storage ---
config_package_del kmod-fs-ntfs3 
config_package_del kmod-fs-exfat 
config_package_del kmod-fs-vfat 
config_package_del ntfs3-mount 
config_package_del kmod-usb-storage 
config_package_del kmod-usb-storage-extras 
config_package_del kmod-usb-storage-uas 
config_package_del kmod-scsi-core 
config_package_del kmod-nls-cp437 
config_package_del kmod-nls-iso8859-1

# --- Delete: PPP ---
config_package_del ppp 
config_package_del ppp-mod-pppoe 
config_package_del luci-proto-ppp 
config_package_del kmod-ppp 
config_package_del kmod-pppoe 
config_package_del kmod-pppox 
config_package_del kmod-mppe 
config_package_del kmod-slhc

# --- Delete: misc ---
config_package_del luci-theme-bootstrap 
config_package_del haproxy 
config_package_del geoview 
config_package_del tcping 
config_package_del unzip 
config_package_del attendedsysupgrade 
config_package_del luci-i18n-attendedsysupgrade-zh-cn 
config_package_del grub2-efi-arm

# Completely disable kernel/kmod: vendor kernel on device, rootfs only.
config_package_del kernel
sed -i '/^CONFIG_PACKAGE_kmod-/d' .config

# --- Finalize config (all config changes live here; CI only calls scripts) ---
# +crypto required by mbedtls AESCE (run #3 parallel failure)
sed -i 's/armv8.2-a+dotprod /armv8.2-a+dotprod+crypto /; s/armv8.2-a+dotprod"/armv8.2-a+dotprod+crypto"/' .config
make defconfig
grep -E 'TARGET_armsr|TARGET_OPTIMIZATION|PACKAGE_luci-app-passwall|KERNEL_DEBUG_INFO|USE_LTO' .config || true
if grep -E '^CONFIG_TARGET_OPTIMIZATION=.*-mcpu' .config; then
  echo 'ERROR: -mcpu in TARGET_OPTIMIZATION conflicts with -march (run #1 libitm failure)'
  exit 1
fi
grep -E '^CONFIG_TARGET_OPTIMIZATION=.*\+crypto' .config
# Completely disable kernel/kmod/fullconenat: vendor kernel on device,
# rootfs only. package/kernel/linux failed in run #13, kmod-nft-fullcone
# (defined by fullconenat-nft itself) failed run #15.
rm -rf package/kernel package/network/utils/fullconenat package/network/utils/fullconenat-nft
sed -i '/^CONFIG_PACKAGE_kernel=/d; /^CONFIG_PACKAGE_kmod-/d; /^CONFIG_PACKAGE_fullconenat/d' .config
echo '# CONFIG_PACKAGE_kernel is not set' >> .config
make defconfig
if grep -E '^CONFIG_PACKAGE_(kernel|kmod-|fullconenat)' .config; then echo 'ERROR: kernel/kmod/fullconenat still selected'; exit 1; fi
sed -i '/^CONFIG_LINUX_6/d; /^CONFIG_LINUX_5_4/d' .config; echo 'CONFIG_LINUX_5_4=y' >> .config
grep -E '^CONFIG_TARGET_OPTIMIZATION="-O3 ' .config || { echo 'ERROR: TARGET_OPTIMIZATION is not -O3'; grep TARGET_OPTIMIZATION .config; exit 1; }



