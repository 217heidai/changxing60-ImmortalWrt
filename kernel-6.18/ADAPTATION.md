# changxing60 6.18 适配清单

基线：mu300 upstream 6.18.67（UMS9620，F50/MU300 已通 modem/WiFi/BT/eMMC/USB/thermal/cpufreq）。
畅行60 = ZTE 7552N，同 SoC，差异如下，逐项状态：

| 项 | upstream 状态 | 畅行60 需求 | 状态 |
|---|---|---|---|
| 屏幕 480x854 + 背光 | config 无 DRM/FB/PANEL | vendor 显示驱动移植或 simplefb | 未做，最大缺口 |
| 按键/菜单键 | INPUT_EVDEV/KEYBOARD 已开 | DT 按键节点核对 | 待核 DTB |
| 充电/电池 | CHARGER_BQ256XX + POLICY 已开 | 7552N 充电参数/计量核对 | 待真机 |
| DTB | vendor DTB 不变 | 7552N DTB 与 F50 差异 diff | 待做 |
| screen daemon | 无 | /dev/fb 或 DRM 接口适配 | 依赖屏幕 |
| modem/WiFi/BT | 已通 | 同 SoC 直接用 | 待真机验 |
| 待机/功耗 | thermal/cpufreq 已通 | WDF/standby 地板复测 | 待真机 |

结论：#3 编的是 upstream 原版，只验证可编；上机前必须先补屏幕与 DTB diff。
