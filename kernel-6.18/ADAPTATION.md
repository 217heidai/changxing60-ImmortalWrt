# 畅行60（ZTE 7552N / UMS9620）Linux 6.18 适配清单

基线：dikeckaan/mu300-linux（pin 见 `../mu300-rev.txt`）upstream 6.18 构建，
`build-6.18.sh` docker 原样运行。以下为畅行60 相对 mu300 的差异项，
逐项核对/移植，状态：[ ] 待确认 [x] 已确认。

## 屏幕 480x854 / 背光

- [ ] 内置 MIPI 面板 854x480（竖屏使用 480x854）：panel 驱动、DSI 时序、
      初始化序列与 mu300 是否一致，mode 854x480 能否点亮
- [ ] DRM/KMS：`/dev/dri/card*` 出现，connector/encoder/CRTC 枚举正常
- [ ] 背光：PWM/背光驱动节点（`/sys/class/backlight/*`），亮度可调、
      熄屏后能恢复；vendor 上背光只由 screen 程序驱动，停服务保留最后一帧+背光
- [ ] 熄屏/亮屏：panel-idle（`/etc/changxing60/panel-idle`）语义保留
- [ ] 显示模块加载顺序：vendor 需 display-modules 先 insmod 再起 screen
      （S18，36.5s 出画面）；6.18 是否内置/模块化，是否还需此编排

## 按键

- [ ] 电源键：input 设备上报 KEY_POWER，短按切换屏幕开关（screen daemon 监听）
- [ ] uinput：`CONFIG_INPUT_UINPUT=y` 内置，`/dev/input/uinput` 节点可建
      （keyinject 合成电源键依赖它）
- [ ] 其他按键（音量/WPS/reset 如有）：GPIO key 的 DT 描述与键码
- [ ] 长按电源关机/重启行为与 vendor 一致，不误触发

## 充电 / 电池

- [ ] 充电芯片驱动：插电识别、充电电流档位、充满截止
- [ ] 电量计：`/sys/class/power_supply/*` capacity/voltage/current/status
      上报正常，screen 状态页与 LuCI 读取不报错
- [ ] USB 供电与数据口角色（host/device/OTG）切换
- [ ] 低电关机阈值、充电时开机（offline charging）行为
- [ ] 温控：充电/SoC 温度传感器读数，热节流不误杀

## DTB 差异

- [ ] 以 mu300 DTB 为基线逐节点 diff vendor 5.4 DTB：panel/backlight、
      gpio-keys、charger/fuel-gauge、USB、音频、传感器
- [ ] 内存/保留区（modem、WCN、显示帧缓冲）地址与 vendor 一致
- [ ] pinctrl/GPIO 编号、时钟、regulator 电压档逐项核对
- [ ] DTB 产物命名与 boot.img 打包（main 分支）约定一致，dtbo 是否需要
- [ ] 内核 cmdline：console、rootfs、显示相关参数与 vendor 对齐

## screen daemon 接口

- [ ] `/usr/bin/changxing60-screen`：扫描 `/dev/dri/card*`，mode set 失败
      退出非零由 procd respawn（3600s 内 5 次）
- [ ] `/opt/changxing60/bin/display-modules`：模块加载编排（6.18 后评估去留）
- [ ] init：`/etc/init.d/changxing60-screen` START=18，早于 at/netifd，
      画面不依赖 WAN/WiFi 状态
- [ ] 状态数据来源：WAN/WiFi/电量/信号，6.18 下接口路径不变或同步改 daemon
- [ ] 日志：`/tmp/changxing60-display-modules.log`、logger tag `changxing60-screen`

## 编译注意

- upstream docker 镜像按 arm64 宿主设计（原生 gcc 带 `-mlittle-endian`），
  x86 宿主会报 `gcc: error: unrecognized command-line option '-mlittle-endian'`；
  CI 用 arm64 runner，且清 `CROSS_COMPILE`/`KCFLAGS` 等环境防串扰，
  docker 构建/运行与 upstream `build.sh` 原样一致。
