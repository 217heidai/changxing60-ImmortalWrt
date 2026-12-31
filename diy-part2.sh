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

# --- Optimization ---
sed -i '/^CONFIG_TARGET_OPTIMIZATION=/d' .config
echo 'CONFIG_TARGET_OPTIMIZATION="-O3 -pipe -march=armv8.2-a+dotprod+crypto -mtune=cortex-a76"' >> .config
config_del KERNEL_DEBUG_INFO
config_del KERNEL_DEBUG_INFO_BTF
config_del KERNEL_DEBUG_KERNEL
config_del KERNEL_DEBUG_FS
config_del USE_LTO
config_del PKG_FORTIFY_SOURCE_1
config_del PKG_FORTIFY_SOURCE_2
config_add PKG_FORTIFY_SOURCE_0; make defconfig; cp .config config.default; echo 'config.default: platform+optimization defconfig saved'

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

# --- Delete: fs / USB storage ---
config_package_del ntfs3-mount 

# --- Delete: PPP ---
config_package_del ppp 
config_package_del ppp-mod-pppoe 
config_package_del luci-proto-ppp 

# --- Delete: misc ---
config_package_del luci-theme-bootstrap 
config_package_del haproxy 
config_package_del geoview 
config_package_del tcping 
config_package_del unzip 
config_package_del attendedsysupgrade 
config_package_del luci-i18n-attendedsysupgrade-zh-cn 
config_package_del grub2-efi-arm


# --- Finalize config (all config changes live here; CI only calls scripts) ---
# AdGuardHome go.mod requires go >= 1.27.5, default host golang is 1.26
# (run #23). GO_HOST_VERSION is derived from PKG_BUILD_DEPENDS.
sed -i 's|PKG_BUILD_DEPENDS:=golang/host|PKG_BUILD_DEPENDS:=golang1.27/host|' feeds/zz_openwrtpackages/adguardhome/Makefile
grep -m1 PKG_BUILD_DEPENDS feeds/zz_openwrtpackages/adguardhome/Makefile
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
rm -rf package/network/utils/fullconenat package/network/utils/fullconenat-nft
# package/Makefile hardcodes 'package-y += kernel/linux' (run #20: deleting
# the dir breaks package/compile), so stub it out: no kernel build, no
# kmod definitions. Other package/kernel/* (mac80211 etc.) go away.
find package/kernel -mindepth 1 -maxdepth 1 ! -name linux -exec rm -rf {} +
cat > package/kernel/linux/Makefile <<'EOF'
include $(TOPDIR)/rules.mk
PKG_NAME:=kernel
PKG_VERSION:=5.4
PKG_RELEASE:=1
PKG_BUILD_DIR:=$(BUILD_DIR)/kernel-stub
include $(INCLUDE_DIR)/package.mk
define Package/kernel
  SECTION:=kernel
  CATEGORY:=Kernel
  TITLE:=kernel (disabled, vendor 5.4 on device)
endef
define Build/Prepare
endef
define Build/Configure
endef
define Build/Compile
endef
define Package/kernel/install
endef
$(eval $(call BuildPackage,kernel))
EOF
sed -i '/^CONFIG_PACKAGE_kernel=/d; /^CONFIG_PACKAGE_kmod-/d; /^CONFIG_PACKAGE_fullconenat/d' .config
echo '# CONFIG_PACKAGE_kernel is not set' >> .config
make defconfig
if grep -E '^CONFIG_PACKAGE_(kernel|kmod-|fullconenat)' .config; then echo 'ERROR: kernel/kmod/fullconenat still selected'; exit 1; fi
sed -i '/^CONFIG_LINUX_6/d; /^CONFIG_LINUX_5_4/d' .config; echo 'CONFIG_LINUX_5_4=y' >> .config
grep -E '^CONFIG_TARGET_OPTIMIZATION="-O3 ' .config || { echo 'ERROR: TARGET_OPTIMIZATION is not -O3'; grep TARGET_OPTIMIZATION .config; exit 1; }




# Run #24: package/compile passed, package/install failed immediately.
# Selected userspace packages depend on deleted kmod-* packages, so apk
# cannot install them into the rootfs. Generate empty kmod-* stub
# packages (no files, vendor 5.4 modules on device) for every kmod
# referenced in package metadata that no remaining Makefile defines.
grep -RhoE '^define KernelPackage/[A-Za-z0-9._+-]+' package --include='Makefile' --include='*.mk' 2>/dev/null | sed 's#.*KernelPackage/#kmod-#' | sort -u > /tmp/kmod-existing.txt || true
grep -RhoE '^define Package/kmod-[A-Za-z0-9._+-]+' package --include='Makefile' --include='*.mk' 2>/dev/null | sed 's#.*Package/##' | sort -u >> /tmp/kmod-existing.txt || true
sort -u /tmp/kmod-existing.txt -o /tmp/kmod-existing.txt
grep -hoE 'kmod-[A-Za-z0-9._+-]+' tmp/.packageinfo | sort -u > /tmp/kmod-wanted.txt
echo kmod-nft-fullcone >> /tmp/kmod-wanted.txt
sort -u /tmp/kmod-wanted.txt -o /tmp/kmod-wanted.txt
comm -23 /tmp/kmod-wanted.txt /tmp/kmod-existing.txt > /tmp/kmod-empty.txt
echo "empty kmod stubs: $(wc -l < /tmp/kmod-empty.txt)"
while read -r k; do
  [ -n "$k" ] || continue
  cat >> package/kernel/linux/Makefile <<EOF2
define Package/$k
  SECTION:=kernel
  CATEGORY:=Kernel modules
  TITLE:=$k (empty stub, vendor 5.4 on device)
endef
define Package/$k/install
endef
\$(eval \$(call BuildPackage,$k))
EOF2
done < /tmp/kmod-empty.txt
make defconfig
echo "selected empty kmods: $(grep -c '^CONFIG_PACKAGE_kmod-.*=y' .config || true)"
grep -E '^CONFIG_PACKAGE_kmod-' .config | head -50 || true
if grep -E '^CONFIG_PACKAGE_(kernel|fullconenat)=' .config; then echo 'ERROR: kernel/fullconenat still selected'; exit 1; fi
sed -i '/^CONFIG_LINUX_6/d; /^CONFIG_LINUX_5_4/d' .config; echo 'CONFIG_LINUX_5_4=y' >> .config

# Run #25: package/install apk add failed 'kernel=' with empty version:
# package/Makefile hardcodes kernel=$(cat $(STAGING_DIR)/kernel.version)
# into the apk world, and the stub kernel package was not selected.
# Select the empty kernel stub and write its apk version (5.4-r1).
sed -i '/^CONFIG_PACKAGE_kernel=/d; /^# CONFIG_PACKAGE_kernel is not set/d' .config
echo 'CONFIG_PACKAGE_kernel=y' >> .config
make defconfig
grep -E '^CONFIG_PACKAGE_kernel=y' .config
mkdir -p staging_dir/target-aarch64_generic_musl
echo '5.4-r1' > staging_dir/target-aarch64_generic_musl/kernel.version
cat staging_dir/target-aarch64_generic_musl/kernel.version
sed -i '/^CONFIG_LINUX_6/d; /^CONFIG_LINUX_5_4/d' .config; echo 'CONFIG_LINUX_5_4=y' >> .config

# Fast intercept (moved from CI): fail in seconds on config/stub
# regressions instead of after hours of compiling.
grep -E '^CONFIG_TARGET_OPTIMIZATION="-O3 .*\+crypto' .config
if grep -E '^CONFIG_TARGET_OPTIMIZATION=.*-mcpu' .config; then echo 'ERROR: -mcpu conflicts with -march'; exit 1; fi
grep -E '^CONFIG_PACKAGE_kernel=y' .config
grep -E '^CONFIG_LINUX_5_4=y' .config
grep -E '^CONFIG_PACKAGE_luci-app-passwall=y' .config
grep -q 'golang1.27/host' feeds/zz_openwrtpackages/adguardhome/Makefile
grep -q 'kmod-nft-fullcone' package/kernel/linux/Makefile
test -s staging_dir/target-aarch64_generic_musl/kernel.version
cat staging_dir/target-aarch64_generic_musl/kernel.version
echo fast-intercept-ok
# Package add/del + finalize defconfig result:
cp .config config.final
echo 'config.final: package add/del defconfig saved'
ls -lh config.default config.final
