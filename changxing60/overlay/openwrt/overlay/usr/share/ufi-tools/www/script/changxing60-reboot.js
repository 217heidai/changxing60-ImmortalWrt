(async () => {
        // 畅行60高级关机: 功能列表里加「高级关机」按钮, 点击弹出重启/彻底关机选项。需开启高级功能。
        // 回OpenWrt: 必须先 changxing60-next-boot linux 恢复默认并武装 slot B, 再重启。
        //   只 reboot 不行: 从安卓试启动进来时 default-boot 仍是 android, init 会恢复 slot A。
        // 回Android: changxing60-next-boot android 切下次启动, 成功才重启, 失败不重启。
        // 重导入时清掉旧版折叠面板和本版旧节点, 防重复。
        document.querySelectorAll("#CX60_REBOOT_DISPLAY,#cx60reboot_btn,#cx60RebootModal").forEach((n) => n.remove());
        // 预置脚本在页面尾部加载, 功能列表可能还没渲染, 等它出现再挂按钮。
        let box = null;
        for (let i = 0; i < 50 && !box; i++) {
            box = document.querySelector('.functions-container .actions-buttons')
                || document.querySelector('.functions-container');
            if (!box) await new Promise((r) => setTimeout(r, 200));
        }
        if (!box || document.getElementById("cx60reboot_btn")) return;
        // 移除UFI自带「重启设备/关闭电源」: 普通poweroff会误入charger模式/基带常电, 只留高级关机。
        const removeNativePower = () => {
            box.querySelectorAll("button, .btn, a").forEach((n) => {
                const t = (n.textContent || "").replace(/\s+/g, "");
                if (t === "重启设备" || t === "关闭电源") n.remove();
            });
        };
        removeNativePower();
        // 功能列表可能异步重渲染, 盯住容器, 自带按钮一回来就再移除。
        new MutationObserver(removeNativePower).observe(box, { childList: true, subtree: true });
        box.insertAdjacentHTML("beforeend", `<button id="cx60reboot_btn" class="btn">高级关机</button>`);
        document.body.insertAdjacentHTML("beforeend", `
<div class="modal" id="cx60RebootModal" style="display: none">
    <div class="title">高级关机</div>
    <div class="content" style="padding: 15px; width: 66vw; max-width: 400px;">
        <div style="color:#bd93f9;margin:4px 2px 12px;font-size:13px;">重启期间热点断开约1分钟。回 Android 后, 在安卓 Magisk 模块页拨关「畅行60 重启进 OpenWrt」切回。</div>
        <div style="display:flex;gap:10px;margin:0 2px 6px;">
            <button id="cx60reboot_openwrt" style="flex:1;padding:10px 5px;">重启回 OpenWrt</button>
            <button id="cx60reboot_android" style="flex:1;padding:10px 5px;">重启回 Android</button>
        </div>
        <div style="display:flex;gap:10px;margin:0 2px 6px;">
            <button id="cx60reboot_off" style="flex:1;padding:10px 5px;">彻底关机(关基带/WiFi/蓝牙)</button>
        </div>
        <div id="cx60reboot_status" style="color:#f8f8f2;margin:8px 2px 0;font-size:13px;"></div>
    </div>
    <div class="btn" style="text-align: right;">
        <button type="button" id="cx60reboot_close">关闭</button>
    </div>
</div>
`);

        const getElement = (id) => document.getElementById(id);
        const set = (id, v) => { const n = getElement(id); if (n) n.textContent = v; };

        getElement("cx60reboot_btn").onclick = () => showModal('#cx60RebootModal');
        getElement("cx60reboot_close").onclick = () => closeModal('#cx60RebootModal');

        const go = async (target) => {
            const name = target === "android" ? "Android" : "OpenWrt";
            if (!confirm("确定重启回" + name + "? 热点将断开约1分钟。")) return;
            getElement("cx60reboot_openwrt").disabled = true;
            getElement("cx60reboot_android").disabled = true;
            set("cx60reboot_status", "正在重启回" + name + "...");
            // 延迟1秒后台重启, 让shell先返回、提示先显示; 切槽失败则不重启。
            const boot = target === "android" ? "android" : "linux";
            const cmd = "if /opt/changxing60/bin/changxing60-next-boot " + boot + "; then sync; (sleep 1; touch /tmp/cx60-rebooting; reboot) >/dev/null 2>&1 & echo ok; else echo fail; fi";
            try {
                const res = await runShellWithRoot(cmd);
                const out = res && res.content ? res.content : "";
                if (out.includes("ok")) {
                    createToast("正在重启回" + name);
                } else {
                    set("cx60reboot_status", "失败, 未重启: " + (out.trim() || "shell无返回(高级功能/权限)"));
                    createToast("重启失败, 未执行", "red");
                    getElement("cx60reboot_openwrt").disabled = false;
                    getElement("cx60reboot_android").disabled = false;
                }
            } catch (e) {
                set("cx60reboot_status", "出错, 未重启: " + (e && e.message ? e.message : e));
                getElement("cx60reboot_openwrt").disabled = false;
                getElement("cx60reboot_android").disabled = false;
            }
        };

        getElement("cx60reboot_openwrt").onclick = () => go("openwrt");
        getElement("cx60reboot_android").onclick = () => go("android");
        // 彻底关机: 普通 poweroff 只切 AP 电源, 基带/WCN 可能常电一晚掉10%;
        // changxing60-off 先关协议栈/WiFi/蓝牙再断电。后台延迟执行让提示先显示。
        getElement("cx60reboot_off").onclick = async () => {
            if (!confirm("确定彻底关机? 热点将断开, 需按电源键开机。")) return;
            ["cx60reboot_openwrt","cx60reboot_android","cx60reboot_off"].forEach((id)=>{getElement(id).disabled=true;});
            set("cx60reboot_status", "请拔掉充电线: 检测到VBUS离线后自动彻底关机(最长等3分钟)...");
            try {
                await runShellWithRoot("(sleep 1; /opt/changxing60/bin/changxing60-off) >/dev/null 2>&1 & echo ok");
                createToast("正在彻底关机");
            } catch (e) {
                set("cx60reboot_status", "出错, 未关机: " + (e && e.message ? e.message : e));
                ["cx60reboot_openwrt","cx60reboot_android","cx60reboot_off"].forEach((id)=>{getElement(id).disabled=false;});
            }
        };
    })();
