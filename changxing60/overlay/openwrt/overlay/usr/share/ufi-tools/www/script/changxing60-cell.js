(() => {
    // 畅行60: UFI 基站列表接展锐邻区。
    // 原后端 /api/neighborCellInfo 没接展锐命令(高通 QENG 在展锐回 ERROR), 恒空。
    // 这里经页面已有的 runShellWithRoot 读 changxing60-net-status --json 的 neighbours
    // (LTE: AT+SPENGMD=0,6,6; NR: AT+SPQ5GNCELLEX), 填进 #cellForm 表格。
    // 邻区实测基带不报(槽全空/NR命令ERROR), 故服务小区(serving.lte/nr)恒置首行显示,
    // 有邻区时接在后面; 服务行频段后标"(服务)"以区别。
    // 原前端定时刷新会把表刷回"暂无邻区基站", 用 MutationObserver 盯住再填回;
    // AT 轮次 15 秒缓存+单飞, 不跟其它 AT 客户端抢通道。
    if (window.__cx60Cell) return;
    window.__cx60Cell = 1;
    let cache = { t: 0, cells: [], rat: "" };
    let inflight = null;

    const fetchCells = async () => {
        if (Date.now() - cache.t < 15000) return cache;
        if (inflight) return inflight;
        inflight = (async () => {
            try {
                const res = await runShellWithRoot(
                    "/opt/changxing60/bin/changxing60-net-status --json 2>/dev/null");
                const out = res && res.content ? res.content : "";
                const line = out.split("\n").find((l) => l.trim().startsWith("{"));
                const j = line ? JSON.parse(line) : null;
                const nb = (j && j.neighbours) || {};
                const sv = (j && j.serving) || {};
                const cells = [];
                if (sv.nr) cells.push({ ...sv.nr, _rat: "NR", _serving: 1 });
                if (sv.lte) cells.push({ ...sv.lte, _rat: "LTE", _serving: 1 });
                // 邻区接在服务小区后面(NR 优先, 与原前端一致), 与服务小区同 pci+频点的不重复
                const nbCells = (Array.isArray(nb.nr) && nb.nr.length)
                    ? nb.nr.map((c) => ({ ...c, _rat: "NR" }))
                    : (Array.isArray(nb.lte) ? nb.lte.map((c) => ({ ...c, _rat: "LTE" })) : []);
                for (const c of nbCells) {
                    const f = c.earfcn !== undefined ? c.earfcn : c.arfcn;
                    if (!cells.some((x) => x._rat === c._rat && x.pci === c.pci &&
                        (x.earfcn !== undefined ? x.earfcn : x.arfcn) === f)) cells.push(c);
                }
                cache = { t: Date.now(), cells, rat: "" };
            } catch (e) {
                cache = { t: Date.now(), cells: [], rat: "" };
            } finally {
                inflight = null;
            }
            return cache;
        })();
        return inflight;
    };

    const fmt = (v) => (v === null || v === undefined ? "-" : v);

    const curTable = (list) => [...document.querySelectorAll("table")].find((t) =>
        t !== list && t.rows.length > 1 && /频段/.test(t.textContent) && /PCI/.test(t.textContent));

    // 服务行信号值直接照抄"当前基站"表: 两表数据源/采样时刻/取整不同,
    // 各算各的会出现 RSRQ -6 对 -7 这种差一; 频点+PCI 对上才抄, 防抄错行。
    const syncValues = () => {
        const tbody = document.querySelector("#cellForm tbody");
        if (!tbody) return;
        const cur = curTable(tbody.closest("table"));
        const src = cur && cur.rows[1];
        if (!src || src.cells.length !== 6) return;
        for (const row of tbody.querySelectorAll("tr[data-cx60-serving]")) {
            if (row.cells.length !== 6) continue;
            if (src.cells[1].textContent.trim() !== row.cells[1].textContent.trim() ||
                src.cells[2].textContent.trim() !== row.cells[2].textContent.trim()) continue;
            for (let i = 3; i < 6; i++)
                if (row.cells[i].innerHTML !== src.cells[i].innerHTML)
                    row.cells[i].innerHTML = src.cells[i].innerHTML;
        }
    };

    // 列宽与"当前基站"表对齐: 两表都是自动布局, 首列"B3 (服务)"更宽会把后面列全顶偏。
    // 量当前基站表首行各列实际宽度, 以固定布局+colgroup 照抄给基站列表表。
    const alignCols = () => {
        const tbody = document.querySelector("#cellForm tbody");
        const list = tbody && tbody.closest("table");
        if (!list) return;
        const cur = curTable(list);
        let widths = cur ? [...cur.rows[0].cells].map((c) => c.getBoundingClientRect().width) : [];
        if (widths.length !== 6 || widths.some((w) => !w)) widths = [15, 15, 15, 20, 20, 15].map((p) => p + "%");
        else widths = widths.map((w) => w + "px");
        const sig = widths.join(",");
        if (list.dataset.cx60Cols === sig) return;
        list.dataset.cx60Cols = sig;
        list.style.tableLayout = "fixed";
        list.style.width = widths[0].endsWith("px")
            ? widths.reduce((s, w) => s + parseFloat(w), 0) + "px" : "100%";
        let cg = list.querySelector("colgroup[data-cx60]");
        if (!cg) {
            cg = document.createElement("colgroup");
            cg.dataset.cx60 = "1";
            list.insertBefore(cg, list.firstChild);
        }
        cg.innerHTML = widths.map((w) => `<col style="width:${w}">`).join("");
    };
    let rendering = false;
    const render = async () => {
        const tbody = document.querySelector("#cellForm tbody");
        if (!tbody || rendering) return;
        // 表里已有原前端填的真实行(非空提示)就不动
        if (tbody.querySelector("tr[data-cx60]") && Date.now() - cache.t < 20000) return;
        if (tbody.rows.length > 1) return;
        rendering = true;
        try {
            const { cells } = await fetchCells();
            if (!cells.length) return; // 服务小区也没有(未驻网), 保留原空提示
            const bar = (v, ...args) => {
                if (v === null || v === undefined) return "-";
                const n = Math.round(Number(v)); // 小数会撑爆信号条换行, 与当前基站表一致取整
                return typeof kano_parseSignalBar === "function" ? kano_parseSignalBar(n, ...args) : n;
            };
            tbody.innerHTML = cells.map((c) => {
                const freq = c.earfcn !== undefined ? c.earfcn : c.arfcn;
                return `<tr data-cx60="1"${c._serving ? ' data-cx60-serving="1"' : ""} onclick="onSelectCellRow(${c.pci},${freq},'${c._rat}')">` +
                    `<td style="white-space:nowrap">${c._rat === "NR" ? "N" : "B"}${fmt(c.band)}${c._serving ? " (服务)" : ""}</td>` +
                    `<td>${fmt(freq)}</td><td>${fmt(c.pci)}</td>` +
                    `<td>${bar(c.rsrp)}</td><td>${bar(c.sinr, -10, 30, 13, 0)}</td><td>${bar(c.rsrq, -20, -3, -9, -12)}</td></tr>`;
            }).join("");
            syncValues();
        } finally {
            rendering = false;
        }
    };

    // 等表格出现后盯住它: 原前端一刷回空提示就重新填
    const boot = setInterval(() => {
        const tbody = document.querySelector("#cellForm tbody");
        if (!tbody) return;
        clearInterval(boot);
        new MutationObserver(() => { render(); }).observe(tbody, { childList: true });
        alignCols();
        render();
        setInterval(render, 20000); // 邻区变化时更新(缓存15秒, 不频繁打AT)
        setInterval(() => { alignCols(); syncValues(); }, 2000); // 重对齐列宽+服务行值跟当前基站表走
        window.addEventListener("resize", alignCols);
    }, 1000);
})();
