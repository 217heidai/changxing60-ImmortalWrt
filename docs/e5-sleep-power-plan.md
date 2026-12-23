# e5-sleep 省电机制研究与畅行60可参考方案

日期：2026-12-18
对象：CharlesGool/e5-sleep-kernel（容悦 E5，UMS9621，主线 6.18）
对照：畅行60 7552N（UMS9620，厂商内核 5.4.254，ImmortalWrt 25.12.2）

## 结论先行

e5-sleep 的 9 mA / 36–39 mW 不是“热点开着更省电”，而是**关热点、熄屏、射频关后整机挂起到内存（suspend-to-RAM）**的待机功耗，约为原版不休眠待机 1 W 的 1/25。畅行60 的主要用途是开着热点转发，AP、Wi-Fi、基带都必须在线，**服务状态下不可能照搬这个数字**。

能参考的是两层：

1. **服务状态省电（优先做）**：查清空闲时谁没睡、哪个电源域没关、谁在频繁唤醒，在不挂起的前提下压待机电流。
2. **待机挂起模式（远期、单独实验）**：无客户端/定时/手动触发时关热点并挂起，电源键/RTC/基带唤醒。收益最大，但厂商 5.4 的挂起路径、看门狗、SIPA/基带、Wi-Fi SDIO 恢复全未验证，风险最高，只能在实验分支上真机 A/B，验证前不进正式包、不跑 CI 合入。

## e5-sleep 是怎么做到的

按补丁 0001–0010 拆解，缺一环就进不了深睡：

| 层 | 机制 | 不做的后果 |
|---|---|---|
| 0001 PMIC 看门狗 | 挂起时停表 | procd 被冻结无法喂狗，睡 30 秒整机复位回 Android |
| 0002 显示驱动 | 修 dpu_r6p1 未初始化 work 的 cancel | 每次挂起 WARNING |
| 0003 cpuidle | 开 CONFIG_CPU_IDLE，用厂商 DT 的 PSCI core-sleep / cluster-pd | 空闲核只 WFI，不断电 |
| 0004 GPU 电源域 | 挂起时关 Panfrost GPU 域/GPLL/DCDC | GPU 域整夜上电，AP 进不了 PMU 深睡 |
| 0005 相机电源域 | 新驱动强制关断 bootloader 留下的相机域 | 同上，AP 深睡计数恒 0 |
| 0006 USB PLL | 挂起释放 musb 强制开启的 USB3.1 PLL | 所有 PLL 未断，芯片进不了芯片级休眠（关 26 MHz 晶振、降压） |
| 0007 musb 轮询 | USB 数据关时停 200 ms 状态机空转 | 每秒醒 5 次 |
| 0008 电量计校准 | FGU relax 阈值 580→8191，唤醒间隔 2320 s→约 9 h | 每 39 分钟被电量计叫醒读开路电压 |
| 0009 插线挂起 | USB 数据关时有 VBUS 也允许挂起 | 插着线永远不睡 |
| 0010 Wi-Fi 恢复 | 修 SC2355 恢复 uevent 发错设备 | 芯片崩溃后热点“开着但搜不到” |

验证方法也值得抄：不看“挂起成功”日志，看 PMU 硬件计数器（AP_DEEP_SLEEP_CNT、PUB_DEEP_SLEEP_CNT、PAD_OUT_CHIP_SLEEP_EDG_CNT）和电量计库仑计数（sleep_cur_ma），逐项 A/B 定位是哪一环挡住深睡。剩余约 9 mA 是 Wi-Fi 芯片、基带待命、面板、功放、PMIC 未关电源的固定底电流。

## 与畅行60的差异

- 芯片同族（UMS9620 vs 9621），电源域/PMU/FGU/musb 结构大概率相通，**思路可迁移，补丁不可直贴**：我们是厂商 5.4 + 模块化驱动，他们是主线 6.18 + Panfrost。
- 我们已有的等价项：mali_kbase 不加载（GPU 无驱动占用，但电源域是否真关未知）；cpuidle 存在但为修 USB ping 抖动禁用了 cluster-pd；governor schedutil（不锁 performance，与他们一致）；ufi 轮询已降到 5 s；充电 80/70 限充已预制。
- 我们特有的挡路项：看门狗与 modem_control 耦合、WAN PDP 楔死靠 watch 重拨、cron 已死靠 minute-loop、10 个 D-state 线程（sipa/sdiohal/slog/rotation 等）使 load 虚高、sc27xx-fgu 电量异常（cap=976 一类）。

## 方案

### P0 先测量，不改代码（一键脚本，设备端跑）

一次采集、贴回判定，避免凭感觉优化：

- 电池电流/电压/温度连续采样（熄屏、热点开、无客户端、拔电），算待机 mA 基线。
- `/sys/kernel/debug/wakeup_sources`、`/proc/interrupts` 前后差：谁在唤醒、频率多少。
- cpuidle 各状态 residency：core-sleep-lit / cluster-pd 实际占比（当前 cluster-pd 被禁，看代价）。
- genpd/regulator/clock summary（debugfs 若有）：GPU、相机、MM 等电源域空闲时是否还开着。
- USB 状态：`usb_data_enabled`、musb 相关唤醒/日志频率；未插线时是否轮询。
- FGU 中断/唤醒计数；D-state 线程与唤醒源对应关系。
- 服务清单功耗嫌疑：bluetoothd、xray、voiced、screen 刷新、minute-loop、ufi 轮询。

判定标准：先找到占比最大的两项，只动它们；每项 A/B 用同一场景 4 h 拔电掉电对比（约 90% 起步、1 台手机待机、关页面），不看瞬时电流下结论。

### P1 低风险服务状态优化（userspace，可热补验证）

1. **cluster-pd 动态开关**：当前为 ping 延迟全时禁用。改为场景化：有客户端/亮屏时禁用保延迟；无客户端且熄屏时恢复 cluster-pd 省电。先 A/B 量化：恢复后待机电流降多少、首包延迟增多少，再定阈值。不要全时恢复——ping 抖动根因已定位就是它。
2. **熄屏策略**：默认熄屏超时、熄屏时关触摸、降 screen 刷新/停渲染；电源短按灭屏已实现，补自动灭屏。
3. **后台亲和与限频**：rpcd/ufi/minute-loop 等后台绑 A55 小核；熄屏无客户端时给大核加频率上限（不是锁 performance，是封顶），有流量自动放开。RPS 到 CPU7 保持不变。
4. **Wi-Fi 空闲参数**：DTIM 周期、beacon 间隔在无客户端/客户端休眠时放宽（与 humanxp 的 dtim_period=1 降延迟方向相反，按场景二选一，不能同时要）；客户端 PS-Poll/U-APSD 保持开启。
5. **无用服务按需启停**：蓝牙/PulseAudio 默认不常驻（已是 PA 不自启，核对 bluetoothd 是否可关）；xray 无代理需求时不跑。
6. **minute-loop 合并**：charge-fix + flowtable 巡检已合并每分钟一次，确认单次执行时长和唤醒代价可忽略即可，不再叠加新轮询；ufi 5 s 轮询在页面关闭时应完全停（核对）。

### P2 电源域与外设（需查厂商内核接口，逐项真机 A/B）

1. **GPU/相机/MM 电源域**：mali 不加载不等于域已断电。用 P0 的 genpd/寄存器数据确认；若 bootloader 留下上电状态且厂商内核有 genpd 或 force-shutdown 节点，参照 0005 思路开机强制关断、无设备使用时保持关。相机在畅行60无用途，是最可能白耗的一项。
2. **USB PLL/musb**：未插线或 USB 数据关时，确认 musb 是否仍强制开 PLL、是否轮询；厂商驱动若有 usb_data_enabled 类开关，空闲时关数据口（保留充电），插线/开数据时恢复。注意 USB NCM 是管理口，关之前要有 Wi-Fi/热点兜底和自动恢复路径。
3. **FGU 唤醒**：查 sc27xx-fgu 的 relax/校准唤醒频率；服务状态下它不挂起系统，影响小于 e5，但若中断频繁仍可调阈值。先量后动，电量显示异常未根治前不动校准逻辑。
4. **基带空闲**：RRC/DRX 是基带固件行为，AP 侧能做的是减少无谓拨号/探针流量（watch 探针已是失败才加密）；NR 与 LTE 待机功耗差、锁频段对功耗的影响只在覆盖好时 A/B，不为省电锁 LTE 牺牲 5G。

### P3 待机挂起模式（实验分支，远期）

目标形态：手动（电源键长按菜单/页面开关）或自动（无客户端 N 分钟）进入“待机”：关热点、熄屏、停非必要服务后 `echo mem > /sys/power/state`；电源键/RTC 定时/基带来电短信唤醒，唤醒后自动恢复热点与 WAN。

前置清单（对应 e5 的每一环，逐项验证，任一不过就停）：

- PMIC 看门狗挂起停表/唤醒恢复，且不触发 slot 回退 Android（rearm 时序）。
- 显示 DRM 挂起/恢复无 WARNING、无黑屏；触摸恢复。
- GPU/相机域挂起关断（P2 先行）。
- USB PLL 释放、VBUS 插线挂起策略、NCM 恢复枚举。
- Wi-Fi SDIO 挂起/恢复与芯片崩溃恢复 uevent（对照 0010 查厂商驱动是否同病）。
- SIPA/基带：挂起期间 PDP 会话保持还是唤醒后重拨；与现有 WAN 楔死/watch 的交互；来电/SMS 能否唤醒。
- FGU 校准唤醒间隔拉长。
- 唤醒源清单与防误醒（minute-loop、ufi、xray 定时任务在挂起时被冻结，唤醒后补跑不叠加）。

验收：睡过看门狗周期不复位；PMU 深睡计数递增（若厂商内核可读）；过夜电流实测（目标量级参考 e5 的 9 mA，不承诺）；唤醒后热点/WAN/USB/屏幕全恢复；连续 20 次挂起/唤醒无楔死。未过验收不合入 main。

## 不做的事

- 不为省电锁 performance 或抬最低频（已实测发热 90.8 °C、温控未绑 cpufreq）。
- 不在热点服务状态追求挂起级功耗，不牺牲已验证的 ping 延迟和 WAN 恢复去换待机数字。
- 不直贴 e5 主线补丁到厂商 5.4；只借机制和验证方法。
- 不先编译新包再找根因：P0 测量 → 设备端可逆 A/B → 真机验证 → 才固化进包（沿用既定调试纪律）。

## 下一步

（已被下方 2026-12-23 落地更新取代：用户改令直接 main，确定性项已落地，不再走分支+P0 采集流程。）

## 2026-12-23 落地更新（用户改令直接 main）

评估复核（结合 12-19~23 真机数据）：FGU relax 不做（校准15s一次、中断0）；musb 轮询不做（中断0）；相机/MM 域已关；cluster-pd 保持禁用（+42mA 实测且 ping 抖动）；挂起模式不做（热点在线）；DTIM/CPU封顶收益未证不做。
先落地一项：面板60秒自动熄屏（后续确定性项见下节）（panel-idle 默认文件，0=永不熄；关熄屏写 0，不要删文件——删文件下次 menu-6 升级会恢复 60 秒种子）。WiFi txpower 已撤：2026-12-23 真机 `iw dev wlan0 set txpower` 返回 Not supported (-95)，`iw dev wlan0 info` 也不报当前 txpower，12-19 的 -31mA 无读回证据、不能归因于功率改动；vendor 功率在 wifi_board_config 速率功率表，无运行时接口证据。先验证当前值与可调路径，再谈改动。

## 2026-12-23 确定性项（不用测电流）

电流 A/B 两轮噪声作废（基线漂移 106mA、配对极差 67–96mA，流量主导），不再测。只做方向确定、无功能代价的：

落地：
- 熄屏后 screen 的 select 超时 2s→10s：按键仍即时唤醒 select，超时只决定输入设备重扫节奏，熄屏整夜唤醒少 5 倍，亮屏保持 2s。
- smsd 每 5s 的签名 cat|grep|md5sum 改为单个 grep -c 数 +CMTI 行，并以 mtime 门控（日志未写不 fork grep）；30s 全量 sync 改证据门控（URC 写入/parked parts/300s 兜底），AT 唤醒 2880→安静时 288 次/天。
- 常驻轮询 fork 削减（均真机热测 PASS）：thermal-guard 热区分类缓存、ndp-learn builtin 读 /proc、bootdiag 稳态退役（900s 后停 heartbeat/cp/sync）、hotspot-watch/mobile-data/minuteloop 健康 tick builtin 解析。
- 日志刷屏治理：WCN_VER（11/min）、charger_policy dc 失败行（12/min）、sqc-v8 charger 周期行、FGU 第二 test 行降为 dbg（实测 92 行/min 中约 37/min 消除，dynamic_debug 可恢复；TAIL_ERR 不动）。
- 默认 4G（mode 种子 4g，页面可改）、WiFi 40MHz（见下）。
- 面板 60 秒自动熄屏（已落地，见上）。

评估后不做（有代价或无证据）：
- beacon 间隔 100→300ms / DTIM：AP 发射少了，但睡客户端的缓冲流量延迟到 600ms 级、发现变慢，拿延迟换未量化的收益，不做。
- WiFi 80→40MHz 频宽：射频功耗方向确定，吞吐上限砍半（2x2 802.11ac 理论 1733→866Mbps，仍高于 ~300Mbps 蜂窝实测）。2026-12-23 用户拍板降 40MHz：首装默认改 VHT40（openwrt-wifi-config），现机 UCI 靠热改一键改+读回 width=40MHz 验证，收益未量化、不声称省多少 mA。
- 默认亮度 100→50%：只影响熄屏前 60 秒且是用户可见偏好，不擅自改。
- smsd 全同步 30s→更长、thermal-guard 5s、hotspot-watch 30s、minute-loop：分别是短信兜底、安全、看门狗节奏，不为省电拉长。
- cluster-pd、FGU relax、musb、txpower、挂起：见上，均已否。
