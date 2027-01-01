#!/bin/bash
# diy-part2: after feeds install (P3TERX pattern, as in
# 217heidai/OpenWrt-Builder). Package set mirrors device /etc/apk/world
# (2026-12-29), minus vendor kernel. PassWall/NestingDNS from
# OpenWrt-Packages feed (openwrt-25.12).
# Exactly two make defconfig runs:
#   1. platform + optimization -> config.default
#   2. package add/del + kernel stub -> config.final
set -e

config_del() {
  sed -i "s/^CONFIG_$1=y$/# CONFIG_$1 is not set/" .config
  grep -q "^# CONFIG_$1 is not set$" .config || echo "# CONFIG_$1 is not set" >> .config
}

config_add() {
  sed -i "s/^# CONFIG_$1 is not set$/CONFIG_$1=y/" .config
  grep -q "^CONFIG_$1=y$" .config || echo "CONFIG_$1=y" >> .config
}

config_package_add() {
  config_add "PACKAGE_$1"
}

config_package_del() {
  config_del "PACKAGE_$1"
}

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
config_add PKG_FORTIFY_SOURCE_0

# --- Default config: platform + optimization only ---
make defconfig
cp .config config.default
echo 'config.default: platform+optimization defconfig saved'

# --- LuCI / PassWall / NestingDNS ---
config_package_add luci-app-passwall
config_package_add luci-i18n-passwall-zh-cn
config_package_add luci-app-nestingdns
config_package_add luci-theme-argon
config_package_add luci-i18n-argon-config-zh-cn
config_package_add ucode-mod-socket

# --- WiFi / network ---
config_package_add wpad-basic-mbedtls
config_package_add wifi-scripts
config_package_add iwinfo
config_package_add wireless-regdb
config_package_add iw
config_package_add ip-full
config_package_add ethtool
config_package_add curl
config_package_add zoneinfo-asia

# --- Tools ---
config_package_add bash
config_package_add coreutils-stty
config_package_add strace
config_package_add lsof
config_package_add iperf3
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

# --- Python (musegadget) ---
config_package_add python3
config_package_add python3-light
config_package_add python3-cryptography
config_package_add python3-dbus-fast

# --- PassWall INCLUDE (same as 217heidai/OpenWrt-Builder router) ---
config_package_del luci-app-passwall_Iptables_Transparent_Proxy
config_package_add luci-app-passwall_Nftables_Transparent_Proxy
config_package_del luci-app-passwall_INCLUDE_Geoview
config_package_del luci-app-passwall_INCLUDE_SmartDNS
config_package_del luci-app-passwall_INCLUDE_Haproxy
config_package_del luci-app-passwall_INCLUDE_Hysteria
config_package_del luci-app-passwall_INCLUDE_NaiveProxy
config_package_del luci-app-passwall_INCLUDE_Shadowsocks_Rust_Client
config_package_del luci-app-passwall_INCLUDE_Shadowsocks_Rust_Server
config_package_del luci-app-passwall_INCLUDE_ShadowsocksR_Libev_Client
config_package_del luci-app-passwall_INCLUDE_ShadowsocksR_Libev_Server
config_package_del luci-app-passwall_INCLUDE_Shadow_TLS
config_package_del luci-app-passwall_INCLUDE_Simple_Obfs
config_package_del luci-app-passwall_INCLUDE_SingBox
config_package_del luci-app-passwall_INCLUDE_V2ray_Geodata
config_package_del luci-app-passwall_INCLUDE_V2ray_Plugin
config_package_add luci-app-passwall_INCLUDE_Xray
config_package_del luci-app-passwall_INCLUDE_Xray_Plugin

# --- Delete: default-y but unused on changxing60 ---
config_package_del ppp
config_package_del ppp-mod-pppoe
config_package_del u-boot-qemu_armv8
config_package_del shellsync


# --- Muse Gadget (luci-muse-gadget feed) ---
config_package_add luci-app-musegadget
config_package_del knot-resolver_dnstap
config_package_del luci-app-rclone_INCLUDE_rclone-webui
config_package_del luci-app-rclone_INCLUDE_rclone-ng
config_package_del wget-ssl
config_package_del python3-unittest
config_package_del python3-pydoc
config_package_del python3-dbm

# luci collection hard-depends on bootstrap theme; point it at argon
# (same as OpenWrt-Builder) so bootstrap can actually be dropped.
sed -i 's/luci-theme-bootstrap/luci-theme-argon/g' feeds/luci/collections/luci/Makefile
config_package_del luci-theme-bootstrap

# --- Finalize: all config changes live here; CI only calls scripts ---
# AdGuardHome go.mod requires go >= 1.27.5, default host golang is 1.26
# (run #23). GO_HOST_VERSION is derived from PKG_BUILD_DEPENDS.
sed -i 's|PKG_BUILD_DEPENDS:=golang/host|PKG_BUILD_DEPENDS:=golang1.27/host|' feeds/zz_openwrtpackages/adguardhome/Makefile
grep -m1 PKG_BUILD_DEPENDS feeds/zz_openwrtpackages/adguardhome/Makefile

# Completely disable kernel/kmod/fullconenat: vendor kernel on device,
# rootfs only. package/kernel/linux failed in run #13, kmod-nft-fullcone
# (defined by fullconenat-nft itself) failed run #15.
rm -rf package/network/utils/fullconenat
rm -rf package/network/utils/fullconenat-nft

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
  SECTION:=base
  CATEGORY:=Base system
  TITLE:=kernel (disabled, vendor 5.4 on device)
endef
define Build/Prepare
endef
define Build/Configure
endef
define Build/Compile
endef
define Package/kernel/install
	$(INSTALL_DIR) $(1)/etc/changxing60-stubs
	touch $(1)/etc/changxing60-stubs/kernel
endef
$(eval $(call BuildPackage,kernel))
EOF

# Run #24: selected userspace packages depend on deleted kmod-* packages,
# so apk cannot install them into the rootfs. Generate empty kmod-* stub
# packages (no files, vendor 5.4 modules on device) for every kmod
# referenced in package metadata that no remaining Makefile defines.
# tmp/.packageinfo comes from the first defconfig above.
grep -RhoE '^define KernelPackage/[A-Za-z0-9._+-]+' package --include='Makefile' --include='*.mk' 2>/dev/null | sed 's#.*KernelPackage/#kmod-#' | sort -u > /tmp/kmod-existing.txt || true
grep -RhoE '^define Package/kmod-[A-Za-z0-9._+-]+' package --include='Makefile' --include='*.mk' 2>/dev/null | sed 's#.*Package/##' | sort -u >> /tmp/kmod-existing.txt || true
sort -u /tmp/kmod-existing.txt -o /tmp/kmod-existing.txt
grep -hoE 'kmod-[A-Za-z0-9._+-]+' tmp/.packageinfo > /tmp/kmod-wanted.txt; grep -RhoE 'kmod-[A-Za-z0-9._+-]+' package --include='Makefile' --include='*.mk' 2>/dev/null >> /tmp/kmod-wanted.txt || true; sort -u /tmp/kmod-wanted.txt -o /tmp/kmod-wanted.txt
echo kmod-nft-fullcone >> /tmp/kmod-wanted.txt
sort -u /tmp/kmod-wanted.txt -o /tmp/kmod-wanted.txt
comm -23 /tmp/kmod-wanted.txt /tmp/kmod-existing.txt > /tmp/kmod-empty.txt
echo "empty kmod stubs: $(wc -l < /tmp/kmod-empty.txt)"
while read -r k; do
  [ -n "$k" ] || continue
  cat >> package/kernel/linux/Makefile <<EOF2
define Package/$k
  SECTION:=base
  CATEGORY:=Base system
  TITLE:=$k (empty stub, vendor 5.4 on device)
endef
define Package/$k/install
	\$(INSTALL_DIR) \$(1)/etc/changxing60-stubs
	touch \$(1)/etc/changxing60-stubs/$k
endef
\$(eval \$(call BuildPackage,$k))
EOF2
done < <(printf '%s
' kmod-fs-ntfs3 kmod-fs-exfat kmod-fs-ext4 kmod-fs-vfat kmod-usb-storage kmod-usb-storage-extras kmod-usb-storage-uas kmod-bluetooth kmod-nft-core kmod-nft-fib kmod-nft-fullcone kmod-nft-nat kmod-nft-offload kmod-nf-conntrack-netlink kmod-macvlan kmod-inet-diag kmod-netlink-diag kmod-tun)

# Run #25: package/install apk add failed 'kernel=' with empty version:
# package/Makefile hardcodes kernel=$(cat $(STAGING_DIR)/kernel.version)
# into the apk world, and the stub kernel package was not selected.
# Select the empty kernel stub and write its apk version (5.4-r1).
sed -i '/^CONFIG_PACKAGE_kmod-/d' .config
sed -i '/^CONFIG_PACKAGE_fullconenat/d' .config
sed -i '/^CONFIG_PACKAGE_kernel=/d' .config
sed -i '/^# CONFIG_PACKAGE_kernel is not set/d' .config
echo 'CONFIG_PACKAGE_kernel=y' >> .config
mkdir -p staging_dir/target-aarch64_generic_musl
echo '5.4-r1' > staging_dir/target-aarch64_generic_musl/kernel.version
cat staging_dir/target-aarch64_generic_musl/kernel.version

# Run #29: dependency selection did not pull kmod stubs, and empty
# install produced no apk. Explicitly select the kmods selected
# packages depend on (vendor 5.4 has them built-in).
for k in kmod-fs-ntfs3 kmod-fs-exfat kmod-fs-ext4 kmod-fs-vfat kmod-usb-storage kmod-usb-storage-extras kmod-usb-storage-uas kmod-bluetooth kmod-nft-core kmod-nft-fib kmod-nft-fullcone kmod-nft-nat kmod-nft-offload kmod-nf-conntrack-netlink kmod-macvlan kmod-inet-diag kmod-netlink-diag kmod-tun; do
  echo "CONFIG_PACKAGE_$k=y" >> .config
done

# Run #30: stubs in package/kernel/linux are not scanned as packages
# (dependency does not exist warnings, apk no such package). Mirror them into a normal
# package dir and force a metadata rescan before defconfig.
mkdir -p package/changxing60-stubs
cat > package/changxing60-stubs/Makefile <<'EOF3'
include $(TOPDIR)/rules.mk
include $(INCLUDE_DIR)/kernel.mk
include $(INCLUDE_DIR)/package.mk
PKG_NAME:=changxing60-stubs
PKG_VERSION:=5.4
PKG_RELEASE:=1
define Package/kernel
  SECTION:=base
    CATEGORY:=Base system
	  TITLE:=kernel stub
	  endef
	  define Package/kernel/install
	  	$(INSTALL_DIR) $(1)/etc/changxing60-stubs
			touch $(1)/etc/changxing60-stubs/kernel
			endef
			$(eval $(call BuildPackage,kernel))
			EOF3
			while read -r k; do
			  n=${k#kmod-}
			  cat >> package/changxing60-stubs/Makefile <<EOF4
			  define KernelPackage/$n
			    TITLE:=$k stub
				  FILES:=
				    AUTOLOAD:=
					endef
					$(eval $(call KernelPackage,$n))
					EOF4
					done < <(printf '%s
' kmod-fs-ntfs3 kmod-fs-exfat kmod-fs-ext4 kmod-fs-vfat kmod-usb-storage kmod-usb-storage-extras kmod-usb-storage-uas kmod-bluetooth kmod-nft-core kmod-nft-fib kmod-nft-fullcone kmod-nft-nat kmod-nft-offload kmod-nf-conntrack-netlink kmod-macvlan kmod-inet-diag kmod-netlink-diag kmod-tun)
					grep -c KernelPackage package/changxing60-stubs/Makefile
					
mv package/changxing60-stubs package/utils/changxing60-stubs
rm -f tmp/.packageinfo tmp/info/.packageinfo-*

# --- Final config: package add/del + kernel stub ---
make defconfig
# CONFIG_LINUX_5_4 is not selectable on armsr/6.12, defconfig drops it.
# Write it after defconfig as a marker for packaging (vendor 5.4).
sed -i '/^CONFIG_LINUX_6/d' .config
sed -i '/^CONFIG_LINUX_5_4/d' .config
echo 'CONFIG_LINUX_5_4=y' >> .config
cp .config config.final
echo 'config.final: package add/del defconfig saved'
ls -lh config.default config.final

# --- Fast intercept: fail in seconds on config/stub regressions ---
grep -E 'TARGET_armsr|TARGET_OPTIMIZATION|PACKAGE_luci-app-passwall|KERNEL_DEBUG_INFO|USE_LTO' .config || true
grep -E '^CONFIG_TARGET_OPTIMIZATION="-O3 .*\+crypto' .config
if grep -E '^CONFIG_TARGET_OPTIMIZATION=.*-mcpu' .config; then
  echo 'ERROR: -mcpu conflicts with -march'
  exit 1
fi
grep -E '^CONFIG_PACKAGE_kernel=y' .config
grep -E '^CONFIG_LINUX_5_4=y' .config
grep -E '^CONFIG_PACKAGE_luci-app-passwall=y' .config
grep -q 'golang1.27/host' feeds/zz_openwrtpackages/adguardhome/Makefile
grep -q 'kmod-nft-fullcone' package/kernel/linux/Makefile
test -s staging_dir/target-aarch64_generic_musl/kernel.version
cat staging_dir/target-aarch64_generic_musl/kernel.version
echo "selected empty kmods: $(grep -c '^CONFIG_PACKAGE_kmod-.*=y' .config || true)"
grep -E '^CONFIG_PACKAGE_kmod-' .config | head -50 || true
if grep -E '^CONFIG_PACKAGE_fullconenat=' .config; then
  echo 'ERROR: fullconenat still selected'
  exit 1
fi
echo fast-intercept-ok

EOF3
# Repair: EOF3 above was tab-indented, so cat swallowed the rest of
# this script (runs #32/#33: stub never scanned, defconfig/intercept
# never ran). Regenerate the stub Makefile cleanly and redo the tail.
rm -rf package/changxing60-stubs package/utils/changxing60-stubs
mkdir -p package/utils/changxing60-stubs
cat > package/utils/changxing60-stubs/Makefile <<'EOF5'
include $(TOPDIR)/rules.mk
include $(INCLUDE_DIR)/kernel.mk
include $(INCLUDE_DIR)/package.mk
PKG_NAME:=changxing60-stubs
PKG_VERSION:=5.4
PKG_RELEASE:=1
define Package/kernel
  SECTION:=base
  CATEGORY:=Base system
  TITLE:=kernel stub
endef
define Package/kernel/install
	$(INSTALL_DIR) $(1)/etc/changxing60-stubs
	touch $(1)/etc/changxing60-stubs/kernel
endef
$(eval $(call BuildPackage,kernel))
EOF5
while read -r k; do
  [ -n "$k" ] || continue
  n=${k#kmod-}
  cat >> package/utils/changxing60-stubs/Makefile <<EOF6
define KernelPackage/$n
  TITLE:=$k stub
  FILES:=
  AUTOLOAD:=
endef
\$(eval \$(call KernelPackage,$n))
EOF6
done < <(printf '%s
' kmod-fs-ntfs3 kmod-fs-exfat kmod-fs-ext4 kmod-fs-vfat kmod-usb-storage kmod-usb-storage-extras kmod-usb-storage-uas kmod-bluetooth kmod-nft-core kmod-nft-fib kmod-nft-fullcone kmod-nft-nat kmod-nft-offload kmod-nf-conntrack-netlink kmod-macvlan kmod-inet-diag kmod-netlink-diag kmod-tun)
kv=$(sed -n 's/^LINUX_VERSION-\([0-9.]*\) = \(\.[0-9]*\).*/\1\2/p' target/linux/generic/kernel-* | tail -1); echo fake-kernel-config-$kv; python3 -c "p='package/utils/changxing60-stubs/Makefile';s=open(p).read();d=chr(10).join(['define Build/Prepare','endef','define Build/Configure','endef','define Build/Compile','endef','']);s=s.replace('PKG_RELEASE:=1','PKG_RELEASE:=1'+chr(10)+d,1);open(p,'w').write(s)"; mkdir -p build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-$kv; touch build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-$kv/.config; echo 00000000000000000000000000000000 > build_dir/target-aarch64_generic_musl/linux-armsr_armv8/linux-$kv/.vermagic; sed -i "s/^PKG_VERSION:=.*/PKG_VERSION:=$kv~00000000000000000000000000000000/" package/kernel/linux/Makefile package/utils/changxing60-stubs/Makefile; echo "$kv~00000000000000000000000000000000-r1" > staging_dir/target-aarch64_generic_musl/kernel.version; printf 'define Build/Prepare
endef
define Build/Configure
endef
define Build/Compile
endef
' >> package/utils/changxing60-stubs/Makefile; for k in kmod-fs-ntfs3 kmod-fs-exfat kmod-fs-ext4 kmod-fs-vfat kmod-usb-storage kmod-usb-storage-extras kmod-usb-storage-uas kmod-bluetooth kmod-nft-core kmod-nft-fib kmod-nft-fullcone kmod-nft-nat kmod-nft-offload kmod-nf-conntrack-netlink kmod-macvlan kmod-inet-diag kmod-netlink-diag kmod-tun; do printf 'define Package/%s/install
	$$(INSTALL_DIR) $$(1)/etc/changxing60-stubs
	touch $$(1)/etc/changxing60-stubs/%s
endef
' "$k" "$k" >> package/utils/changxing60-stubs/Makefile; done; grep -c KernelPackage package/utils/changxing60-stubs/Makefile; head -n 22 package/kernel/linux/Makefile > /tmp/kernel-stub.mk && mv /tmp/kernel-stub.mk package/kernel/linux/Makefile; grep -c 'define Package/kmod-' package/kernel/linux/Makefile || true
rm -f tmp/.packageinfo tmp/info/.packageinfo-*
make defconfig
sed -i '/^CONFIG_LINUX_6/d' .config
sed -i '/^CONFIG_LINUX_5_4/d' .config
echo 'CONFIG_LINUX_5_4=y' >> .config
cp .config config.final
ls -lh config.default config.final
grep -E '^CONFIG_TARGET_OPTIMIZATION="-O3 .*\+crypto' .config
grep -E '^CONFIG_PACKAGE_kernel=y' .config
grep -E '^CONFIG_PACKAGE_luci-app-passwall=y' .config
grep -q 'golang1.27/host' feeds/zz_openwrtpackages/adguardhome/Makefile
test -s staging_dir/target-aarch64_generic_musl/kernel.version
echo "selected empty kmods: $(grep -c '^CONFIG_PACKAGE_kmod-.*=y' .config || true)"
grep -E '^CONFIG_PACKAGE_kmod-' .config || true; grep -c '^Package: kmod-' tmp/.packageinfo || true; grep '^Package: kmod-usb-storage' tmp/.packageinfo || echo NO-USB-STORAGE-IN-PACKAGEINFO; grep -A3 '^Package: kmod-tun$' tmp/.packageinfo || echo NO-TUN; test "$(grep -c '^CONFIG_PACKAGE_kmod-.*=y' .config)" -ge 18
grep -q '^Package: kmod-usb-storage$' tmp/.packageinfo
grep -q '^Package: kernel$' tmp/.packageinfo
echo fast-intercept-ok

grep -E '^CONFIG_PACKAGE_luci-app-musegadget=y' .config
echo musegadget-selected-ok
