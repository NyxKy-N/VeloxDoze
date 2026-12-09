(() => {
  const API_SCRIPT = "/data/adb/modules/velox_doze/bin/ui_api.sh";

  const SLIDER_KEYS = [
    "SWAPPINESS",
    "WATERMARK_SCALE_FACTOR",
    "VFS_CACHE_PRESSURE",
    "BG_UCLAMP_ON",
    "SBG_UCLAMP_ON",
    "BG_UCLAMP_OFF",
    "SBG_UCLAMP_OFF",
    "SCREEN_OFF_DELAY"
  ];

  const TOGGLE_KEYS = [
    "ENABLE_FREEZER",
    "ENABLE_MCAST_FILTER",
    "ENABLE_DEEP_DOZE",
    "ENABLE_WIFI_PS"
  ];

  const PRESETS = {
    balanced: {
      SWAPPINESS: 60, WATERMARK_SCALE_FACTOR: 20, VFS_CACHE_PRESSURE: 80,
      BG_UCLAMP_ON: 35, SBG_UCLAMP_ON: 45, BG_UCLAMP_OFF: 20, SBG_UCLAMP_OFF: 30,
      SCREEN_OFF_DELAY: 20, ENABLE_FREEZER: 1, ENABLE_MCAST_FILTER: 1, ENABLE_DEEP_DOZE: 1, ENABLE_WIFI_PS: 1
    },
    battery: {
      SWAPPINESS: 45, WATERMARK_SCALE_FACTOR: 15, VFS_CACHE_PRESSURE: 70,
      BG_UCLAMP_ON: 25, SBG_UCLAMP_ON: 35, BG_UCLAMP_OFF: 15, SBG_UCLAMP_OFF: 20,
      SCREEN_OFF_DELAY: 15, ENABLE_FREEZER: 1, ENABLE_MCAST_FILTER: 1, ENABLE_DEEP_DOZE: 1, ENABLE_WIFI_PS: 1
    },
    conservative: {
      SWAPPINESS: 70, WATERMARK_SCALE_FACTOR: 30, VFS_CACHE_PRESSURE: 90,
      BG_UCLAMP_ON: 50, SBG_UCLAMP_ON: 60, BG_UCLAMP_OFF: 30, SBG_UCLAMP_OFF: 40,
      SCREEN_OFF_DELAY: 30, ENABLE_FREEZER: 0, ENABLE_MCAST_FILTER: 1, ENABLE_DEEP_DOZE: 1, ENABLE_WIFI_PS: 1
    }
  };

  let currentState = null;
  let installedApps = [];
  let whitelistSet = new Set();
  let toastTimer = null;

  // ---------------------------------------------------------------------------
  // KernelSU / KernelSU Next WebUI Exec Bridge
  // ---------------------------------------------------------------------------
  let cbCounter = 0;
  function ksuExec(cmd) {
    return new Promise((resolve, reject) => {
      if (typeof window.ksu === "undefined" || typeof window.ksu.exec !== "function") {
        reject(new Error("请在 KernelSU / KernelSU Next 管理器中打开此界面"));
        return;
      }
      const cbName = `__velox_cb_${Date.now()}_${++cbCounter}`;
      window[cbName] = (errno, stdout, stderr) => {
        try { delete window[cbName]; } catch (_) {}
        if (errno === 0) {
          resolve(stdout || "");
        } else {
          reject(new Error(stderr || stdout || `Exit code ${errno}`));
        }
      };
      try {
        window.ksu.exec(cmd, "{}", cbName);
      } catch (err) {
        try { delete window[cbName]; } catch (_) {}
        reject(err);
      }
    });
  }

  async function apiCall(args) {
    const out = await ksuExec(`sh "${API_SCRIPT}" ${args}`);
    const trimmed = out.trim();
    if (!trimmed) return {};
    return JSON.parse(trimmed);
  }

  // ---------------------------------------------------------------------------
  // UI Helpers
  // ---------------------------------------------------------------------------
  const $ = (id) => document.getElementById(id);

  function showToast(msg) {
    const el = $("toast");
    el.textContent = msg;
    el.classList.add("show");
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove("show"), 2600);
  }

  function formatNum(n) {
    return Number(n || 0).toLocaleString("en-US");
  }

  function applyConfigToForm(cfg) {
    if (!cfg) return;
    SLIDER_KEYS.forEach((k) => {
      const input = $(`cfg_${k}`);
      const label = $(`val_${k}`);
      if (input && cfg[k] !== undefined) {
        input.value = cfg[k];
        if (label) label.textContent = cfg[k];
      }
    });
    TOGGLE_KEYS.forEach((k) => {
      const input = $(`cfg_${k}`);
      if (input && cfg[k] !== undefined) {
        input.checked = Number(cfg[k]) === 1;
      }
    });
  }

  function renderDashboard(data) {
    currentState = data;
    const d = data.daemon || {};
    const l = data.live || {};
    const w = l.wakeups || {};

    const badge = $("statusBadge");
    badge.className = "status-badge " + (d.disabled ? "disabled" : (d.running ? "running" : "stopped"));
    $("statusText").textContent = d.disabled
      ? "已触发救砖禁用"
      : (d.running ? "运行中 · 已保护" : "已停止");

    $("guardChip").textContent = `救砖计数 ${d.bootCount || 0}/2`;
    $("daemonPidText").textContent = `PID: ${d.running ? d.pid : "--"}`;
    $("snapshotText").textContent = `基线快照: ${d.snapshot ? "已备份" : "无"}`;
    $("govText").textContent = `调速器: ${l.governor || "walt"}`;

    const btnToggle = $("btnToggleDaemon");
    btnToggle.textContent = d.running ? "停止并回滚" : "免重启启动";

    $("mTopApp").textContent = l.topAppUclamp || "0.00 / max";
    $("mBgUclamp").textContent = `${l.bgUclamp || "--"} / ${l.sbgUclamp || "--"}`;
    $("mBgCpus").textContent = `核绑定: ${l.bgCpus || "0-3"}`;

    $("mVmSwap").textContent = `swap=${l.swappiness ?? "--"}`;
    $("mVmDetail").textContent = `wm: ${l.watermark ?? "--"} · vfs: ${l.vfsCache ?? "--"} · pc: ${l.pageCluster ?? 0}`;

    $("mDoze").textContent = l.dozeState || "UNKNOWN";
    $("mMcastFreeze").textContent = `组播过滤: ${l.mcastActive ? "开启" : "待机"} · 冻结: ${l.frozenCount || 0}`;

    const used = Number(l.zramUsedMb || 0);
    const total = Number(l.zramTotalMb || 1);
    const pct = Math.min(100, Math.round((used / total) * 100));
    $("mZramText").textContent = `${used} / ${total} MB (${pct}%)`;
    $("mZramBar").style.width = `${pct}%`;

    $("wKswapd").textContent = formatNum(l.kswapdTicks);
    $("wIpa").textContent = formatNum(w.ipa);
    $("wQcomRx").textContent = formatNum(w.qcomRx);
    $("wAlarm").textContent = formatNum(w.alarm);
    $("wReclaim").textContent = formatNum(w.reclaim);

    $("logViewer").textContent = data.logs || "暂无运行日志。";
    if (data.crashLogs && data.crashLogs.trim().length > 0) {
      $("crashLogSection").classList.remove("hidden");
      $("crashLogViewer").textContent = data.crashLogs;
    } else {
      $("crashLogSection").classList.add("hidden");
    }

    applyConfigToForm(data.config);
  }

  async function refreshStatus(silent = false) {
    const btn = $("btnRefresh");
    btn.classList.add("spinning");
    try {
      const data = await apiCall("status");
      renderDashboard(data);
      if (!silent) showToast("状态已刷新");
    } catch (err) {
      showToast(err.message || "读取状态失败");
    } finally {
      btn.classList.remove("spinning");
    }
  }

  // ---------------------------------------------------------------------------
  // Whitelist Management
  // ---------------------------------------------------------------------------
  function renderWhitelist(pkgs) {
    whitelistSet = new Set(pkgs || []);
    $("wlCount").textContent = whitelistSet.size;
    const container = $("wlList");
    container.innerHTML = "";

    if (whitelistSet.size === 0) {
      container.innerHTML = `<div class="wl-item"><span class="hint">暂无自定义白名单应用</span></div>`;
      return;
    }

    Array.from(whitelistSet).forEach((pkg) => {
      const row = document.createElement("div");
      row.className = "wl-item";
      row.innerHTML = `
        <span class="pkg-name"></span>
        <button class="btn btn-small btn-danger-ghost">移除</button>
      `;
      row.querySelector(".pkg-name").textContent = pkg;
      row.querySelector("button").addEventListener("click", async () => {
        try {
          await apiCall(`whitelist_remove "${pkg}"`);
          showToast(`已移除 ${pkg}`);
          loadWhitelist();
        } catch (err) {
          showToast("移除失败: " + err.message);
        }
      });
      container.appendChild(row);
    });
  }

  async function loadWhitelist() {
    try {
      const res = await apiCall("whitelist_get");
      renderWhitelist(res.packages || []);
    } catch (err) {
      showToast("加载白名单失败");
    }
  }

  function renderAppPicker(keyword = "") {
    const list = $("appPickerList");
    list.innerHTML = "";
    const kw = keyword.trim().toLowerCase();
    const filtered = installedApps
      .filter((p) => !kw || p.toLowerCase().includes(kw))
      .slice(0, 60);

    if (filtered.length === 0) {
      list.innerHTML = `<div class="picker-item"><span class="hint">未匹配到应用</span></div>`;
      return;
    }

    filtered.forEach((pkg) => {
      const added = whitelistSet.has(pkg);
      const row = document.createElement("div");
      row.className = "picker-item";
      row.innerHTML = `
        <span class="pkg-name"></span>
        <button class="btn btn-small ${added ? "btn-secondary" : "btn-primary"}" ${added ? "disabled" : ""}>
          ${added ? "已在白名单" : "加入"}
        </button>
      `;
      row.querySelector(".pkg-name").textContent = pkg;
      if (!added) {
        row.querySelector("button").addEventListener("click", async () => {
          try {
            await apiCall(`whitelist_add "${pkg}"`);
            showToast(`已加入白名单: ${pkg}`);
            await loadWhitelist();
            renderAppPicker($("appSearch").value);
          } catch (err) {
            showToast("添加失败");
          }
        });
      }
      list.appendChild(row);
    });
  }

  // ---------------------------------------------------------------------------
  // Event Wiring
  // ---------------------------------------------------------------------------
  document.querySelectorAll(".nav-item").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll(".nav-item").forEach((b) => b.classList.remove("active"));
      document.querySelectorAll(".tab-panel").forEach((p) => p.classList.remove("active"));
      btn.classList.add("active");
      const tab = btn.dataset.tab;
      $(`tab-${tab}`).classList.add("active");
      if (tab === "whitelist") loadWhitelist();
      if (tab === "dashboard" || tab === "safety") refreshStatus(true);
    });
  });

  SLIDER_KEYS.forEach((k) => {
    const input = $(`cfg_${k}`);
    const label = $(`val_${k}`);
    if (input && label) {
      input.addEventListener("input", () => {
        label.textContent = input.value;
        document.querySelectorAll(".preset-chip").forEach((c) => c.classList.remove("active"));
      });
    }
  });

  document.querySelectorAll(".preset-chip").forEach((chip) => {
    chip.addEventListener("click", () => {
      const preset = PRESETS[chip.dataset.preset];
      if (!preset) return;
      document.querySelectorAll(".preset-chip").forEach((c) => c.classList.remove("active"));
      chip.classList.add("active");
      applyConfigToForm(preset);
      showToast(`已载入「${chip.textContent}」预设，点击下方保存生效`);
    });
  });

  $("btnRefresh").addEventListener("click", () => refreshStatus(false));

  $("btnToggleDaemon").addEventListener("click", async () => {
    const running = currentState && currentState.daemon && currentState.daemon.running;
    try {
      await apiCall(running ? "stop" : "start");
      showToast(running ? "已停止并完整回滚" : "VeloxDoze 已免重启启动");
      await refreshStatus(true);
    } catch (err) {
      showToast("操作失败: " + err.message);
    }
  });

  const doRollback = async () => {
    try {
      await apiCall("stop");
      showToast("已完成全量参数回滚与解冻");
      await refreshStatus(true);
    } catch (err) {
      showToast("回滚失败: " + err.message);
    }
  };
  $("btnQuickRollback").addEventListener("click", doRollback);
  $("btnFullRollback").addEventListener("click", doRollback);

  $("btnClearDisable").addEventListener("click", async () => {
    try {
      await apiCall("clear_disable");
      showToast("已清除禁用标记与重启计数");
      await refreshStatus(true);
    } catch (err) {
      showToast("清除失败");
    }
  });

  $("btnSaveConfig").addEventListener("click", async () => {
    const pairs = [];
    SLIDER_KEYS.forEach((k) => {
      pairs.push(`${k}=${$(`cfg_${k}`).value}`);
    });
    TOGGLE_KEYS.forEach((k) => {
      pairs.push(`${k}=${$(`cfg_${k}`).checked ? 1 : 0}`);
    });
    try {
      const res = await apiCall(`save_config ${pairs.join(" ")}`);
      showToast(res.reloaded ? "已保存并热生效（免重启）" : "已保存，启动引擎后生效");
      setTimeout(() => refreshStatus(true), 400);
    } catch (err) {
      showToast("保存失败: " + err.message);
    }
  });

  $("btnResetDefaults").addEventListener("click", async () => {
    try {
      await apiCall("reset_defaults");
      showToast("已恢复出厂安全默认参数并热生效");
      setTimeout(() => refreshStatus(true), 400);
    } catch (err) {
      showToast("重置失败");
    }
  });

  $("btnAddWl").addEventListener("click", async () => {
    const pkg = $("wlInput").value.trim().replace(/[^a-zA-Z0-9._-]/g, "");
    if (!pkg) {
      showToast("请输入合法的应用包名");
      return;
    }
    try {
      await apiCall(`whitelist_add "${pkg}"`);
      $("wlInput").value = "";
      showToast(`已加入白名单: ${pkg}`);
      loadWhitelist();
    } catch (err) {
      showToast("添加失败");
    }
  });

  $("btnLoadApps").addEventListener("click", async () => {
    const wrap = $("appPickerWrap");
    if (!wrap.classList.contains("hidden") && installedApps.length > 0) {
      wrap.classList.add("hidden");
      return;
    }
    try {
      showToast("正在扫描第三方应用...");
      const res = await apiCall("list_user_apps");
      installedApps = res.apps || [];
      wrap.classList.remove("hidden");
      renderAppPicker($("appSearch").value);
    } catch (err) {
      showToast("扫描应用失败");
    }
  });

  $("appSearch").addEventListener("input", (e) => renderAppPicker(e.target.value));

  // Boot
  refreshStatus(true);
})();
