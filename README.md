# changxing60 内核分支（mu300-linux）

本分支只维护畅行60（ZTE 7552N，UMS9620）的内核编译相关文件。打包在 main 分支，rootfs 在 ImmortalWrt-25.12 分支，所有 workflow 都在 main。

## 内容

- `kernel/`：内核构建脚本与配置
  - `build-linux.sh`：主构建脚本（vendor 5.4，clang12 + LLD，ThinLTO）
  - `build-display.sh` / `build-internal-display.sh` / `build-wlan.sh` / `build-dummyphy.sh`：外部模块构建
  - `device.config`：7552N 基线配置
  - `changxing60-linux.fragment`：163 项配置增量（PREEMPT、nftables、SIPA/WCN/显示等）
  - `Dockerfile.cross`：x86_64 交叉编译环境（ubuntu:20.04 + clang-12）
  - `patches/`：内核补丁
  - `ext-*/`、`changxing60-dp-enable/`：外部模块源码
- `mu300-rev.txt`：dikeckaan/mu300-linux 的 pin 版本

## 编译

在 main 分支的 Actions 手动触发 `Build changxing60 kernel (vendor 5.4)`，workflow 会 checkout 本分支、按 `mu300-rev.txt` 拉取 mu300 并从其 `kernel/build-all.sh` 解析内核仓库/版本/补丁，产物含 Image、System.map 和全部 .ko 模块。

## 优化说明

- KCFLAGS：`-O3 -march=armv8.2-a+dotprod -mtune=cortex-a76`（UMS9620 为 4×Cortex-A76 + 4×Cortex-A55）
- 内核通用代码禁 FP（-mgeneral-regs-only），march/dotprod 对内核无效，只有 mtune 调度收益；march 收益在用户态
- 已裁剪无用项：BT BCM/QCA、额外 TCP 拥塞算法、USB host 网卡、kheaders

## 注意

- mu300 保留 pin，升级时先验证 overlay 补丁能干净 apply
- 编译产物真机验证前不算解决
