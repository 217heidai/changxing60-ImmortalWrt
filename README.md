# changxing60-ImmortalWrt

中兴畅行60（ZTE 7552N / P720S20，Unisoc UMS9620 / T760）的 ImmortalWrt 固件，
定位是 **WiFi 热点**：保留屏幕、调试工具和热点必需功能，砍掉相机、通话音频、
触摸、震动、状态灯等无关功能。

本仓库只保存 7552N 的差异层（overlay），不 fork、不内置
[dikeckaan/mu300-linux](https://github.com/dikeckaan/mu300-linux)：构建时按
`mu300-rev.txt` 锁定的版本拉取 mu300，叠加 overlay 后走 mu300 的正常构建。
跟随上游是改版本号，不是做 merge。

## 当前状态

- **系统**：ImmortalWrt 25.12.2（默认），armsr/armv8 rootfs + 7552N overlay；
  OpenWrt 25.12.6 仍可用 `MU300_FLAVOUR=openwrt` 构建。
- **内核**：厂商 5.4.254（生产内核，屏幕/短信/基带/WiFi 依赖它）。
  主线 6.18 实验线已于 2026-12-21 放弃，不在本仓库构建范围内。
- **安装方式**：与原厂 Android 并存于 A/B 空闲槽，不重新分区、不写 `boot_a`、
  不改 GPT。用 [kanoqwq/openwrt-tools](https://github.com/kanoqwq/openwrt-tools)
  的 `changxing60` profile 安装（`adapter=e5`、`profile=changxing60`、
  `kernel=e5-boot-v2`、`layout=e5root-ext4`；这些 e5 命名是安装器契约，必须保留）。
- **管理地址**：`192.168.9.1`（USB NCM / 管理口），热点网段 `192.168.8.0/24`，
  默认 `root` / `root`，首次登录后请改密码。UFI 控制台在 `:2333`，默认密码也请改。
- **更新**：菜单 6 离线更新，保留设置（复用 OpenWrt 官方备份清单），但
  **没有回滚**：替换 rootfs 时断电会损坏旧系统，恢复靠菜单 3 重装。更新时保持供电。

## 功能

- **热点**：5GHz WiFi（默认 VHT40、信道 36），SSID 按工厂 MAC 后缀生成；
  蜂窝默认锁 4G（UFI 页面可改 5G），频段按运营商自动勾选、只勾选不自动锁定。
- **屏幕 UX**（480×854 竖屏、深色、中文）：主屏（热点二维码、速率/时长/流量四宫格、
  安卓式顶栏）、无互联网、网络关闭、电源菜单、更新中、更新失败六屏；
  60 秒自动熄屏，熄屏后零周期唤醒。
- **关闭网络 / 深度待机**：电源菜单第一项。关闭 = 关 WiFi（WCN 断电）+
  关移动射频（`AT+SFUN=5`）+ CPU 最低频 + 立即熄屏；随后自动进入 mem 深度待机
  （RTC 每小时心跳，按键唤醒亮屏、插线保持唤醒保 ssh）。
  实测（熄屏、拔 USB）：联网约 259mA → 关闭网络约 56–62mA → 深度待机约 26mA。
  开启后 WiFi + 蜂窝约 7–16 秒恢复；关闭状态下重启会自动恢复联网（reconcile）。
- **UFI 控制台**（:2333）：充电控制（起充/停充阈值）、短信收发、流量历史
  （只算蜂窝）、基站列表、频段/网络选择、WiFi 设置。WiFi 页只保留有真实消费者的项，
  厂商 hostapd 不支持的 WPA3/OWE/6GHz/160MHz 会被拒绝。
- **蓝牙**：WCN 走 SDIO，`sprdbt_tty` 必须是 tty-sdio 构建（CI 有门禁拦截
  mu300 的 tty-pcie 版，那是此前蓝牙从未起来的根因）。`bluetooth-start` 拉起
  `/dev/ttyBT0`、上传 PSKey/RF 配置、`btattach` H4 接入 BlueZ 得到 `hci0`。
  2026-12-25 真机验证：扫描、配对均通，WiFi/WAN 不受影响。蓝牙只在配对时用，
  **不自启动**（出厂禁用，需要时手动或经 LuCI 配对流程拉起）。
- **Muse Gadget**：内置 Muse Gadget SDK（构建时按 commit 锁定拉取），
  适配层在 [217heidai/luci-muse-gadget](https://github.com/217heidai/luci-muse-gadget)
  （dbus-fast 移植的 BLE 配对服务 + raw HCI 扩展广播，BlueZ 扩展广播在本机
  5.4 内核/Marlin3 上注册成功但不发空中），本仓库构建时按 pin 引用、不存副本。
  LuCI「服务 → Muse Gadget」页可看状态、填 token、配对/解绑、启停、自启开关、看日志；
  配对广播名为 `MuseGadget<MAC后缀>`（无连字符）。状态存 `/etc/musegadget/`，
  菜单 6 更新经 keep.d 保留配对。2026-12-25 已用本机蓝牙配对成功并上线
  （`device.health` 验证通），服务经网络自启、与蓝牙无关。
  注意：服务以 root 运行、SDK 内置 `system.run`/`file.*` 全开（机主明确选择的最大权限），
  token 由机主自行生成，不要把 token 贴到不可信的地方。
- **其它**：PassWall（Xray）、LuCI、短信守护、关机掉电修复（照搬安卓高级关机，
  过夜约掉 1%）、日志降噪、守护进程去 fork/AT 唤醒削减。
- **已知限制**：WAN 数据面偶发楔死（注册/PDP 正常但流量不通），守护会自愈重启 CP；
  蓝牙配对完成后自动关闭（2026-12-25 查明此前未关、已修复）；#125 包之后的
  蓝牙/Muse 修复已在 main、尚未编译进 Release 包（现机为热替换文件验证）。

## 截图

![changxing60 UX：主屏、无互联网、网络关闭、电源菜单、更新中、更新失败](docs/screenshots/changxing60-ux.png)

![UFI-TOOLS 控制台：充电控制与设备监控](docs/screenshots/changxing60-ufi.png)

![LuCI 状态](docs/screenshots/luci-status.png)

## 本地构建

```
git clone https://github.com/217heidai/changxing60-ImmortalWrt.git
cd changxing60-ImmortalWrt
sh scripts/fetch-mu300.sh        # 按 mu300-rev.txt 锁定版本拉取 mu300-linux
sh changxing60/apply-overlay.sh  # 把 7552N overlay 叠到 mu300/
cd mu300
MU300_FLAVOUR=immortalwrt openwrt/build-rootfs.sh ../out/changxing60-immortalwrt-25.12.2-rootfs.tar.gz
```

内核用 `kernel/build-linux.sh` 构建（5.4.254 + changxing60 fragment 与补丁）。
openwrt-tools 安装包由 `changxing60/package.sh` 组装，CI 负责完整流水线。

CI：`.github/workflows/build-changxing60-immortalwrt.yml`（手动触发，`publish`
默认 true）。拉取锁定版 mu300 → 叠 overlay → 构建内核 → rootfs → 安装包，
`publish=true` 时发布为日期 tag 的 Release。需要仓库内先有原厂 dump
（`dumps/changxing60-stock/boot_a.img` + `misc-head.bin`，gitignored，见 workflow 头部说明）。

## 目录结构

```
mu300-rev.txt                  锁定的 mu300-linux commit（改它跟随上游）
changxing60/                   overlay（全部 7552N 专属内容）
  overlay/                     构建时复制进 mu300 树的文件
  patches/                     小型 unified diff（git apply 应用）
  delete-list.txt              构建时删除的 mu300 专属文件
  apply-overlay.sh             overlay 应用脚本
  package.sh                   openwrt-tools 安装包组装
  README.md                    overlay 布局、替换清单、同步流程
scripts/fetch-mu300.sh         按锁定版本拉取 mu300-linux
.github/workflows/             CI（内核 -> rootfs -> 安装包 -> Release）
docs/                          7552N 文档与截图
```

## 跟随 mu300 上游

把 `mu300-rev.txt` 改成更新的 mu300-linux commit，重跑 `fetch-mu300.sh` +
`apply-overlay.sh` 再构建。补丁打不上时构建会停下并指出上游改了哪个文件；
完整流程和全替换文件清单见 `changxing60/README.md`（全替换文件需要人工 diff 上游新版）。

## 致谢

- [dikeckaan/mu300-linux](https://github.com/dikeckaan/mu300-linux) — 基础：
  安装器、厂商 5.4 内核、5G 基带、WiFi、电池。
- [6Leokk/changxing60-linux](https://github.com/6Leokk/changxing60-linux) — 7552N
  移植：MIPI 屏幕、UFS、短信、LuCI 面板。
- [humanxp/changxing60-openwrt-tools](https://github.com/humanxp/changxing60-openwrt-tools) —
  工具层：build-boot-for-target、屏幕 UI 基础、fw4 flowtable/RPS 调优。
- [kanoqwq/openwrt-tools](https://github.com/kanoqwq/openwrt-tools) — 安装器。
- [meta/muse-gadget-sdk](https://github.com/meta/muse-gadget-sdk) — Muse Gadget SDK；
  OpenWrt 适配源自 burndown/luci-muse-gadget，现维护在
  [217heidai/luci-muse-gadget](https://github.com/217heidai/luci-muse-gadget)。

## 许可

与上游项目一致：内核 GPL-2.0，脚本 MIT。许可文件见各上游仓库。
