#!/bin/bash
# diy-part1: before feeds update (P3TERX Actions-OpenWrt pattern, as in
# 217heidai/OpenWrt-Builder). Runs inside the ImmortalWrt tree.
set -e

# UMS9620 tuning: 4xCortex-A76 + 4xCortex-A55, ISA armv8.2-a+dotprod.
# march = common subset (A55-safe), mtune = A76. Same place OpenWrt-Builder
# puts its x86-64-v2 sed.
sed -i 's,Os,O2 -march=armv8.2-a+dotprod -mtune=cortex-a76,g' include/target.mk
grep -m1 'march=armv8.2' include/target.mk
