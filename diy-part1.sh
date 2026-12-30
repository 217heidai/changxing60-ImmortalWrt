#!/bin/bash
# diy-part1: before feeds update (P3TERX Actions-OpenWrt pattern, as in
# 217heidai/OpenWrt-Builder). Runs inside the ImmortalWrt tree.
set -e

# CPU optimization lives only in .config (diy-part2: -O3+crypto).
# mbedtls sha512.c: fortify memset always_inline fails with
# 'target specific option mismatch' under -march=+crypto (runs #7/#8;
# CONFIG_PKG_FORTIFY_SOURCE_0 in diy-part2 did not take effect).
# Undefine fortify for this package only.
sed -i 's/^define Package\/libmbedtls/TARGET_CFLAGS += -U_FORTIFY_SOURCE -fno-builtin-memset\n\ndefine Package\/libmbedtls/' package/libs/mbedtls/Makefile
grep -n 'U_FORTIFY_SOURCE' package/libs/mbedtls/Makefile

# zz_openwrtpackages (must precede official feeds: feeds install
# first-come-first-served for same-name packages), branch openwrt-25.12.
{ echo 'src-git zz_openwrtpackages https://github.com/217heidai/OpenWrt-Packages.git;openwrt-25.12'; cat feeds.conf.default; } > feeds.conf.default.tmp && mv feeds.conf.default.tmp feeds.conf.default
grep '^src-git zz_openwrtpackages ' feeds.conf.default
