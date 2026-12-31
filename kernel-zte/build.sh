#!/bin/bash
set -e
git clone --depth 1 https://github.com/217heidai/ZTE-7552N-Kernel.git zte-src
cd zte-src/bsp/kernel5.4/kernel5.4
make ARCH=arm64 sprd_qogirn6pro_defconfig
make ARCH=arm64 -j"$(nproc)" Image modules
