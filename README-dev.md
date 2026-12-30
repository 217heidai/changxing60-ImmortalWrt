# dev 分支：kernel + rootfs 打包研究

目标：把 mu300-linux 内核产物（Image + .ko）和 ImmortalWrt-25.12 rootfs 产物整到一起，产出可刷机包。

## 现状
- main：打包（overlay、boot 脚本、part-update）
- mu300-linux：内核 CI，产物 Image/System.map/.ko
- ImmortalWrt-25.12：rootfs CI，产物 rootfs.tar.gz + config.default/final

## 打包方案（待验证）
1. main workflow 下载 kernel artifact + rootfs artifact
2. rootfs 解包，删 lib/modules/6.12，放入 vendor .ko 到 lib/modules/5.4
3. overlay 覆盖，生成 sysupgrade 包
4. 菜单6升级验证

## 待定
- .ko 路径/版本校验
- Image 写入分区方式
- 回滚
