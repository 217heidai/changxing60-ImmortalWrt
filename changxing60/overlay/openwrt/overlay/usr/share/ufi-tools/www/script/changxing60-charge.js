    (() => {
        // 畅行60充电控制 v6: 按 minikano 电池监控的写法, 首页内嵌折叠面板
        // (.functions-container 后插入 + collapseGen 开关), 不再用弹窗。
        // 电池监控 + 上下限滑杆; 写 charge-cap/charge-floor(千分比),
        // 固件 charge-fix 每分钟停/恢复充电。需开启高级功能。
        document.querySelectorAll("#cx60_charge_plugin,#cx60_charge_btn,#cx60chg4_plugin,#cx60chg4_btn,#CX60_CHARGE_DISPLAY").forEach((n) => n.remove());
        const container = document.querySelector('.functions-container');
        if (!container) return;
        const card = (id, k) => `
                                <div style="background: var(--dark-card-bg); padding: 10px; border-radius: 8px;">
                                    <div style="font-size: 12px; color: #bd93f9;">${k}</div>
                                    <div id="${id}" style="font-size: 16px; color: #f8f8f2;">--</div>
                                </div>`;
        container.insertAdjacentHTML("afterend", `
<div id="CX60_CHARGE_DISPLAY" style="width: 100%; margin-top: 10px;">
    <div class="title" style="margin: 6px 0; color: #fff; display: flex; align-items: center; gap: 15px;">
        <strong style="color:#fff;">充电控制</strong>
        <div style="display: inline-block;" id="collapse_cx60charge_btn"></div>
    </div>
    <div class="collapse" id="collapse_cx60charge" data-name="close" style="height: 0px; overflow: hidden;">
        <div class="collapse_box" style="background: var(--dark-card-bg);padding: 10px;border-radius: 10px;">
            <ul class="deviceList" style="margin:0;padding:0;list-style:none;">
                <li style="padding:2px; margin-bottom: 2px; border-radius: 10px; background: transparent;">
                    <div style="display: grid; grid-template-columns: 1fr 1fr; gap: 10px;">
                        <div style="position: relative; display: flex; flex-direction: column; align-items: center;">
                            <div style="position: relative; width: 160px; height: 160px;">
                                <svg width="160" height="160" viewBox="0 0 160 160">
                                    <circle cx="80" cy="80" r="70" fill="none" stroke="#44475a" stroke-width="8" />
                                    <circle id="cx60chg_ring" cx="80" cy="80" r="70" fill="none" stroke="#50fa7b"
                                            stroke-width="8" stroke-dasharray="439.6" stroke-dashoffset="0"
                                            stroke-linecap="round" transform="rotate(-90 80 80)" />
                                    <text id="cx60chg_percent" x="83" y="65" text-anchor="middle"
                                          dominant-baseline="middle" font-size="32" fill="#f8f8f2" font-weight="bold">--%</text>
                                    <text id="cx60chg_status" x="80" y="100" text-anchor="middle"
                                          dominant-baseline="middle" font-size="16" fill="#6272a4">状态</text>
                                </svg>
                            </div>
                            <div style="margin-top: 10px; display: flex; gap: 10px;">
                                <div style="text-align: center; background: var(--dark-card-bg); padding: 8px; border-radius: 8px;">
                                    <div style="font-size: 12px; color: #bd93f9;">电池温度</div>
                                    <div id="cx60chg_btemp" style="font-size: 18px; font-weight: bold; color: #50fa7b;">--</div>
                                </div>
                                <div style="text-align: center; background: var(--dark-card-bg); padding: 8px; border-radius: 8px;">
                                    <div style="font-size: 12px; color: #bd93f9;">CPU温度</div>
                                    <div id="cx60chg_ctemp" style="font-size: 18px; font-weight: bold; color: #50fa7b;">--</div>
                                </div>
                            </div>
                        </div>
                        <div>
                            <div style="display: grid; grid-template-columns: 1fr 1fr; gap: 10px;">
                                ${card("cx60chg_voltage", '电压<span style="color: #5cdbd3;"> V</span>')}
                                ${card("cx60chg_current", '电流<span style="color: #5cdbd3;"> mA</span>')}
                                ${card("cx60chg_power", '功率<span style="color: #5cdbd3;"> W</span>')}
                                ${card("cx60chg_tech", '技术<span style="color: #5cdbd3;"> Li</span>')}
                                <div style="grid-column: 1 / -1; background: var(--dark-card-bg); padding: 26px 10px; border-radius: 8px;">
                                    <div style="display: flex; justify-content: space-between; margin-bottom: 8px;">
                                        <div style="font-size: 14px; color: #bd93f9;">电池容量</div>
                                        <div id="cx60chg_capacity" style="font-size: 14px; color: #f8f8f2;">0/0 <span style="color: #5cdbd3;">mAh</span></div>
                                    </div>
                                    <div style="height: 12px; background: #44475a; border-radius: 6px; overflow: hidden;">
                                        <div id="cx60chg_capacity_bar" style="height: 100%; width: 0%; background: linear-gradient(90deg, #ff5555, #ffb86c, #50fa7b); border-radius: 6px;"></div>
                                    </div>
                                </div>
                            </div>
                        </div>
                    </div>
                    <div id="cx60chg_limit" style="color:#f8f8f2;margin:14px 2px 4px;">读取中...</div>
                    <div style="color:#f8f8f2;margin:8px 2px;display:flex;justify-content:space-between;align-items:center;gap:10px;">
                        <span style="min-width:6em;">停止充电(%)</span>
                        <input id="cx60chg_val" style="flex:1;" type="range" min="0" max="100" step="1" value="80">
                        <span id="cx60chg_label" style="min-width:4em;text-align:right;">80 %</span>
                    </div>
                    <div style="color:#f8f8f2;margin:8px 2px;display:flex;justify-content:space-between;align-items:center;gap:10px;">
                        <span style="min-width:6em;">恢复充电(%)</span>
                        <input id="cx60chg_floor" style="flex:1;" type="range" min="0" max="100" step="1" value="70">
                        <span id="cx60chg_floor_label" style="min-width:4em;text-align:right;">70 %</span>
                    </div>
                    <div style="color:#bd93f9;margin:4px 2px 10px;font-size:13px;">到上限自动停充(靠外电直供), 掉到下限自动恢复充电。长期插电建议 70%~80%。</div>
                    <div style="display:flex;gap:10px;margin:0 2px 6px;">
                        <button id="cx60chg_apply" style="flex:1;">应用限充</button>
                        <button id="cx60chg_full">恢复满充</button>
                        <button id="cx60chg_refresh">刷新</button>
                    </div>
                </li>
            </ul>
        </div>
    </div>
</div>
`);

        const CAP_FILE = "/opt/changxing60/charge-cap";
        const FLOOR_FILE = "/opt/changxing60/charge-floor";
        const getElement = (id) => document.getElementById(id);
        const set = (id, v) => { const n = getElement(id); if (n) n.textContent = v; };
        const shell = async (cmd) => {
            // 不只看 success: 末尾命令退出码非0(如for循环最后一轮测试为假)
            // 会让 success=false, 但 content 其实已读到(minikano 版同样只取 content)。
            const res = await runShellWithRoot(cmd);
            if (res && res.content) return res.content;
            return res && res.success ? "" : null;
        };

        const refresh = async () => {
            try {
                const B = "/sys/class/power_supply/battery";
                const out = await shell([
                    `echo cap=$(cat ${CAP_FILE} 2>/dev/null)`,
                    `echo floor=$(cat ${FLOOR_FILE} 2>/dev/null)`,
                    `echo soc=$(cat ${B}/capacity 2>/dev/null)`,
                    `echo status=$(cat ${B}/status 2>/dev/null)`,
                    `echo curr=$(cat ${B}/current_now 2>/dev/null)`,
                    `echo volt=$(cat ${B}/voltage_now 2>/dev/null)`,
                    `echo temp=$(cat ${B}/temp 2>/dev/null)`,
                    `echo full=$(cat ${B}/charge_full 2>/dev/null)`,
                    `echo design=$(cat ${B}/charge_full_design 2>/dev/null)`,
                    `echo tech=$(cat ${B}/technology 2>/dev/null)`,
                    `echo chg=$(cat /sys/class/power_supply/bq2560x_charger/status 2>/dev/null)`,
                    `for z in /sys/class/thermal/thermal_zone*; do [ "$(cat $z/type 2>/dev/null)" = apcpu0-thmzone ] && echo cpu=$(cat $z/temp 2>/dev/null); done`,
                    `echo end=1`
                ].join("; "));
                if (out === null) { set("cx60chg_limit", "读取失败: shell无返回(高级功能/权限)"); set("cx60chg_status", "读取失败"); return; }
                const kv = {};
                out.split("\n").forEach((l) => { const i = l.indexOf("="); if (i > 0) kv[l.slice(0, i).trim()] = l.slice(i + 1).trim(); });
                if (!kv.soc) { set("cx60chg_limit", "读取失败: 返回异常 " + out.slice(0, 120)); set("cx60chg_status", "读取失败"); return; }
                const cap = parseInt(kv.cap, 10);
                let floor = parseInt(kv.floor, 10);
                if (isNaN(floor) || floor >= cap) floor = isNaN(cap) ? NaN : cap - 40;
                const soc = Math.min(100, Math.max(0, parseInt(kv.soc, 10) || 0));
                const volt = kv.volt / 1000000, curr = kv.curr / 1000;
                // 电池 status 常为 Unknown(驱动怪癖), 以电流符号为准: 正=充电, 负=放电, 近零=未充电
                const st = curr > 20 ? "充电中"
                    : soc >= 100 && curr >= -20 ? "已充满"
                    : curr < -20 ? "放电中"
                    : { Charging: "充电中", Full: "已充满", Discharging: "放电中", "Not charging": "未充电" }[kv.status] || "未充电";
                set("cx60chg_percent", soc + "%");
                set("cx60chg_status", st);
                getElement("cx60chg_ring").style.strokeDashoffset = 439.6 * (1 - soc / 100);
                set("cx60chg_btemp", kv.temp ? (kv.temp / 10).toFixed(1) + "°C" : "未知");
                set("cx60chg_ctemp", kv.cpu ? (kv.cpu / 1000).toFixed(1) + "°C" : "未知");
                set("cx60chg_voltage", isNaN(volt) ? "--" : volt.toFixed(3));
                set("cx60chg_current", isNaN(curr) ? "--" : Math.round(curr));
                set("cx60chg_power", isNaN(volt * curr) ? "--" : (volt * curr / 1000).toFixed(2));
                set("cx60chg_tech", kv.tech || "未知");
                if (kv.full && kv.design) {
                    getElement("cx60chg_capacity").innerHTML =
                        `${Math.round(kv.full / 1000)}/${Math.round(kv.design / 1000)} <span style="color: #5cdbd3;">mAh</span>`;
                    getElement("cx60chg_capacity_bar").style.width = (kv.full / kv.design * 100) + "%";
                }
                set("cx60chg_limit", "当前限充: " + (isNaN(cap) ? "未设置(满充)" : cap / 10 + "% 停充, " + floor / 10 + "% 恢复充电"));
                if (!isNaN(cap) && document.activeElement?.type !== "range") {
                    const v = Math.min(100, Math.max(0, Math.round(cap / 10)));
                    getElement("cx60chg_val").value = v;
                    set("cx60chg_label", v + " %");
                    const f = Math.min(100, Math.max(0, Math.round(floor / 10)));
                    getElement("cx60chg_floor").value = f;
                    set("cx60chg_floor_label", f + " %");
                }
            } catch (e) {
                set("cx60chg_limit", "读取出错: " + (e && e.message ? e.message : e));
            }
        };

        const apply = async (cap, floor) => {
            if (cap && (cap < 500 || cap > 1000)) return createToast("上限请设 50%~100%", "red");
            if (cap && (floor < 100 || floor > 990)) return createToast("下限请设 10%~99%", "red");
            if (cap && floor >= cap) return createToast("下限必须低于上限", "red");
            const cmd = cap
                ? `echo ${cap} > ${CAP_FILE} && echo ${floor} > ${FLOOR_FILE} && /opt/changxing60/bin/charge-fix; echo rc=$?`
                : `rm -f ${CAP_FILE} ${FLOOR_FILE} && /opt/changxing60/bin/charge-fix; echo rc=$?`;
            const out = await shell(cmd);
            if (out === null) return createToast("失败: 请先开启高级功能", "red");
            createToast(cap ? "已设置 " + floor / 10 + "%~" + cap / 10 + "%" : "已恢复满充");
            refresh();
        };

        getElement("cx60chg_val").oninput = (e) => set("cx60chg_label", e.target.value + " %");
        getElement("cx60chg_floor").oninput = (e) => set("cx60chg_floor_label", e.target.value + " %");
        getElement("cx60chg_apply").onclick = () => apply(
            parseInt(getElement("cx60chg_val").value, 10) * 10,
            parseInt(getElement("cx60chg_floor").value, 10) * 10);
        getElement("cx60chg_full").onclick = () => apply(0, 0);
        getElement("cx60chg_refresh").onclick = refresh;

        let timer = null;
        const startMonitoring = () => {
            if (timer) return;
            refresh();
            timer = setInterval(refresh, 5000);
        };
        const stopMonitoring = () => {
            clearInterval(timer);
            timer = null;
        };

        collapseGen("#collapse_cx60charge_btn", "#collapse_cx60charge", "#collapse_cx60charge", (newVal) => {
            if (newVal === 'close') {
                stopMonitoring();
            } else {
                startMonitoring();
            }
        });

        if (localStorage.getItem("#collapse_cx60charge") == 'open') {
            startMonitoring();
        }
    })();
