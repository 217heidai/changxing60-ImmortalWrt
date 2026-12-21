(() => {
    // 畅行60: 按当前 SIM 运营商自动勾选适合频段(只勾选, 不自动锁频)。
    // 原页面默认勾选与运营商无关(LTE 全勾/NR 全不勾), 直接点锁频会锁掉 5G。
    const CARRIERS = {
        // IMSI 前5位(MCC+MNC) -> [名称, LTE, NR]; 只勾页面上存在的行
        "46000": ["移动", [3, 8, 34, 38, 39, 40, 41], [28, 41, 78]],
        "46002": ["移动", [3, 8, 34, 38, 39, 40, 41], [28, 41, 78]],
        "46004": ["移动", [3, 8, 34, 38, 39, 40, 41], [28, 41, 78]],
        "46007": ["移动", [3, 8, 34, 38, 39, 40, 41], [28, 41, 78]],
        "46008": ["移动", [3, 8, 34, 38, 39, 40, 41], [28, 41, 78]],
        "46001": ["联通", [1, 3, 8], [1, 8, 78]],
        "46006": ["联通", [1, 3, 8], [1, 8, 78]],
        "46009": ["联通", [1, 3, 8], [1, 8, 78]],
        "46003": ["电信", [1, 3, 5, 8], [1, 8, 78]],
        "46005": ["电信", [1, 3, 5, 8], [1, 8, 78]],
        "46011": ["电信", [1, 3, 5, 8], [1, 8, 78]],
        "46015": ["广电", [3], [28, 41, 78]],
    };
    let tries = 0;
    const timer = setInterval(() => {
        if (++tries > 60) return clearInterval(timer);
        const form = document.querySelector("#bandsForm");
        const imsi = String((window.UFI_DATA || {}).imsi || "");
        if (!form || !/^460\d{2}/.test(imsi)) return;
        if (!form.querySelector('input[data-type="5G"]')) return; // NR 行还没渲染
        clearInterval(timer);
        const info = CARRIERS[imsi.slice(0, 5)];
        if (!info) return;
        // 等原 initBandForm 回填完锁定态再改, 免得被它覆盖
        setTimeout(() => {
            const LABELS = { "4G-8": "移动/联通", "4G-40": "三家(室内)" };
            form.querySelectorAll('input[type="checkbox"][data-band]').forEach((box) => {
                const t = LABELS[box.dataset.type + "-" + box.dataset.band];
                const cell = box.closest("tr")?.lastElementChild;
                if (t && cell) cell.textContent = t;
            });
            // 已有 NR 勾选 = 用户锁过频段, 不动
            if (form.querySelector('input[data-type="5G"]:checked')) return;
            const want = { "4G": new Set(info[1]), "5G": new Set(info[2]) };
            form.querySelectorAll('input[type="checkbox"][data-band]').forEach((box) => {
                box.checked = want[box.dataset.type]?.has(Number(box.dataset.band)) || false;
            });
            if (typeof checkBandSelect === "function") checkBandSelect();
            const btn = document.querySelector("#lockBandBtn");
            if (btn && !document.querySelector("#cx60_band_note")) {
                const note = document.createElement("div");
                note.id = "cx60_band_note";
                note.style.cssText = "color:#8be9fd;font-size:13px;margin-top:6px;";
                note.textContent = `已按当前运营商(${info[0]})自动勾选适合频段, 只是勾选、未锁定; 确认无误再点锁频段。`;
                btn.before(note);
            }
        }, 2500);
    }, 1000);
})();
