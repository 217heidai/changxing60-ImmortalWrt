# mu300-linux-6.18

尝试编译 mainline Linux 6.18 内核（UMS9620 / changxing60）。

- 源：dikeckaan/mu300-linux `upstream/`（pin 见根目录 mu300-rev.txt），
  mainline 6.18.67，vendor DTB 不变，wrap-image 处理 LK 加载地址。
- 构建：main 分支 workflow `build-kernel-6.18.yml` 手动触发，
  checkout 本分支，docker 跑 upstream/build.sh + build-modules.sh，
  产物 Image + modules + System.map。
- 状态：实验分支，未真机验证；5.4 定版在 mu300-linux 分支，不受影响。
