# changxing60 内核分支（ZTE 7552N 官方源）

本分支（`zte-7552n-kernel`）只维护畅行60（ZTE 7552N，UMS9620）基于**中兴官方 GPL 内核源**的编译相关文件。打包在 `main` 分支，rootfs 在 `ImmortalWrt-25.12` 分支，所有 workflow 都在 `main`。

## 官方源

- 内核源：[217heidai/ZTE-7552N-Kernel](https://github.com/217heidai/ZTE-7552N-Kernel)（中兴官方 GPLv2 发布，Linux 5.4.254）
- 官方源自带 7552N 屏幕 / panel 驱动，是本分支唯一的内核来源
- 原 mu300 vendor 方案（`kernel/`、`mu300-rev.txt`）与官方源无关，已清理删除，不再使用

## 内容

- `kernel-zte/`：官方源内核的构建脚本与说明
  - `build.sh`：官方源编译脚本
  - `README.md`：官方源版本、来源与编译细节
- `README.md`：本说明

## 编译用途

本分支供 `main` 分支的 workflow checkout 后使用：按 `kernel-zte/` 的脚本拉取并编译官方源内核，产物与 ImmortalWrt rootfs 集成打包为畅行60 固件。编译细节、配置与注意事项见 [`kernel-zte/README.md`](kernel-zte/README.md)。

## 注意

- 只认官方源，不要再引入 mu300 vendor 内核或其 pin 文件
- 编译产物真机验证前不算解决
