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

  const KNOWN_NAMES = {
    "com.tencent.mm": "微信",
    "com.tencent.mobileqq": "QQ",
    "com.tencent.tim": "TIM",
    "com.tencent.wework": "企业微信",
    "org.telegram.messenger": "Telegram",
    "org.telegram.messenger.web": "Telegram",
    "com.whatsapp": "WhatsApp",
    "com.discord": "Discord",
    "com.eg.android.AlipayGphone": "支付宝",
    "com.sankuai.meituan": "美团",
    "me.ele": "饿了么",
    "com.autonavi.minimap": "高德地图",
    "com.baidu.BaiduMap": "百度地图",
    "com.google.android.apps.maps": "Google Maps",
    "com.netease.cloudmusic": "网易云音乐",
    "com.tencent.qqmusic": "QQ音乐",
    "com.spotify.music": "Spotify",
    "com.ss.android.ugc.aweme": "抖音",
    "tv.danmaku.bili": "哔哩哔哩",
    "com.alibaba.android.rimet": "钉钉",
    "com.ss.android.lark": "飞书",
    "com.android.deskclock": "时钟 / 闹钟",
    "com.xiaomi.xmsf": "小米系统推送",
    "com.google.android.gms": "Google Play 服务",
    "com.google.android.gsf": "Google 服务框架",
    "com.rifsxd.ksunext": "KernelSU Next",
    "me.weishu.kernelsu": "KernelSU",
    "com.omarea.vtools": "Scene",
    "com.topjohnwu.magisk": "Magisk",
    "com.termux": "Termux",
    "com.baidu.input": "百度输入法",
    "com.sohu.inputmethod.sogou": "搜狗输入法",
    "com.google.android.inputmethod.latin": "Gboard",
    "com.google.android.gm": "Gmail",
    "com.tencent.androidqqmail": "QQ邮箱"
  };

  const RECOMMENDED_REGEX = /(tencent\.mm|mobileqq|tencent\.tim|wework|telegram|whatsapp|discord|line\.|signal|messenger|mail|gmail|outlook|meituan|me\.ele|uber|didi|autonavi|baidumap|maps|deskclock|clock|alarm|cloudmusic|qqmusic|spotify|xmsf|gms|gsf|ksunext|kernelsu|vtools|magisk|inputmethod|rimet|lark|revolut|alipay)/i;
  const AVATAR_COLORS = ["#2563eb", "#059669", "#7c3aed", "#d97706", "#db2777", "#0891b2", "#4f46e5"];

  let currentState = null;
  let lastStatusAt = 0;
  let lastLogsAt = 0;
  let statusInFlight = false;
  let logsInFlight = false;
  let configHydrated = false;
  let whitelistSet = new Set();
  let appCatalog = [];
  let appCatalogLoaded = false;
  let currentFilter = "all";
  let toastTimer = null;

  const STATUS_TTL_MS = 5000;
  const LOGS_TTL_MS = 3000;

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

  function formatDuration(sec) {
    const s = Math.max(0, Number(sec || 0));
    if (s < 60) return `${s}秒`;
    const m = Math.floor(s / 60);
    const remS = s % 60;
    if (m < 60) return remS > 0 ? `${m}分${remS}秒` : `${m}分钟`;
    const h = Math.floor(m / 60);
    const remM = m % 60;
    return remM > 0 ? `${h}小时${remM}分` : `${h}小时`;
  }

  function hashColor(str) {
    let h = 0;
    for (let i = 0; i < str.length; i++) h = (h * 31 + str.charCodeAt(i)) >>> 0;
    return AVATAR_COLORS[h % AVATAR_COLORS.length];
  }

  function fallbackLabel(pkg) {
    if (KNOWN_NAMES[pkg]) return KNOWN_NAMES[pkg];
    const parts = pkg.split(".");
    const tail = parts[parts.length - 1] || pkg;
    return tail.charAt(0).toUpperCase() + tail.slice(1);
  }

  function createIconEl(pkg, label) {
    const iconWrap = document.createElement("div");
    iconWrap.className = "app-icon-wrap";
    const img = document.createElement("img");
    img.className = "app-icon-img";
    img.loading = "lazy";
    img.alt = "";
    img.src = `ksu://icon/${pkg}`;
    img.onerror = () => {
      img.remove();
      const fb = document.createElement("div");
      fb.className = "app-icon-fallback";
      fb.style.background = hashColor(pkg);
      fb.textContent = (label || pkg).slice(0, 1).toUpperCase();
      iconWrap.appendChild(fb);
    };
    iconWrap.appendChild(img);
    return iconWrap;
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

  // ---------------------------------------------------------------------------
  // Dashboard & Multi-Session SVG Trend Chart
  // ---------------------------------------------------------------------------
  function renderTrendChart(history) {
    const wrap = $("trendWrap");
    const chart = $("trendChart");
    if (!Array.isArray(history) || history.length < 2) {
      wrap.classList.add("hidden");
      return;
    }
    wrap.classList.remove("hidden");
    $("trendCount").textContent = `最近 ${history.length} 次`;

    const rates = history.map((h) => {
      const durH = Math.max(Number(h.dur || 60) / 3600, 1 / 60);
      return Number((Number(h.bat || 0) / durH).toFixed(2));
    });
    const maxRate = Math.max(...rates, 1.0);
    const w = 320;
    const h = 72;
    const barGap = 4;
    const barW = Math.max(8, Math.floor((w - barGap * (rates.length - 1)) / rates.length));
    const totalW = rates.length * barW + (rates.length - 1) * barGap;
    const startX = Math.max(0, Math.floor((w - totalW) / 2));

    let bars = "";
    rates.forEach((r, i) => {
      const bh = Math.max(6, Math.round((r / maxRate) * 44));
      const x = startX + i * (barW + barGap);
      const y = h - 18 - bh;
      const fill = r <= 0.6 ? "#30d158" : (r <= 1.2 ? "#3b82f6" : "#ff9f0a");
      bars += `<rect x="${x}" y="${y}" width="${barW}" height="${bh}" rx="4" fill="${fill}" opacity="0.9"></rect>`;
      bars += `<text x="${x + barW / 2}" y="${h - 4}" text-anchor="middle" fill="#9a9aa6" font-size="8.5">${r.toFixed(1)}</text>`;
    });

    chart.innerHTML = `<svg viewBox="0 0 ${w} ${h}" preserveAspectRatio="none">${bars}</svg>`;
  }

  function renderSessionReport(sess, history) {
    if (!sess || !sess.available) {
      $("sessionEmpty").classList.remove("hidden");
      $("sessionBody").classList.add("hidden");
      $("trendWrap").classList.add("hidden");
      return;
    }
    $("sessionEmpty").classList.add("hidden");
    $("sessionBody").classList.remove("hidden");

    const dur = Number(sess.durationSec || 0);
    const bat = Number(sess.batDrop || 0);
    const rate = dur >= 60 ? ((bat / (dur / 3600)).toFixed(1) + "%/h") : "";

    $("sEndTime").textContent = sess.endTime ? `结束于 ${sess.endTime}` : "最近一次";
    $("sDuration").textContent = formatDuration(dur);
    $("sBatDrop").textContent = rate ? `-${bat}% (${rate})` : `-${bat}%`;
    $("sMcast").textContent = `${formatNum(sess.mcastDropped)} 包`;
    $("sKswapd").textContent = `+${formatNum(sess.kswapdDelta)}`;
    $("sWakeDelta").textContent = `唤醒增量：IPA +${formatNum(sess.ipaDelta)} · Rx +${formatNum(sess.rxDelta)} · Alarm +${formatNum(sess.alarmDelta)}`;

    renderTrendChart(history);
  }

  function renderDashboard(data, syncForm = false) {
    currentState = data;
    const d = data.daemon || {};
    const l = data.live || {};
    const w = l.wakeups || {};

    if (data.version) $("versionPill").textContent = data.version;

    const badge = $("statusBadge");
    badge.className = "status-badge " + (d.disabled ? "disabled" : (d.running ? "running" : "stopped"));
    $("statusText").textContent = d.disabled
      ? "已触发救砖禁用"
      : (d.running ? "运行中 · 事件驱动零轮询" : "已停止");

    $("guardChip").textContent = `救砖计数 ${d.bootCount || 0}/2`;
    $("daemonPidText").textContent = `PID: ${d.running ? d.pid : "--"}`;
    $("snapshotText").textContent = `基线快照: ${d.snapshot ? "已备份" : "无"}`;
    $("govText").textContent = `调速器: ${l.governor || "walt"}`;

    $("btnToggleDaemon").textContent = d.running ? "停止并回滚" : "免重启启动";

    renderSessionReport(data.lastSession, data.history);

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

    if (syncForm || !configHydrated) {
      applyConfigToForm(data.config);
      configHydrated = true;
    }
  }

  async function refreshStatus(silent = false, force = false) {
    if (!force && Date.now() - lastStatusAt < STATUS_TTL_MS && currentState) {
      return;
    }
    if (statusInFlight) return;
    statusInFlight = true;

    const btn = $("btnRefresh");
    if (!silent) btn.classList.add("spinning");
    try {
      const data = await apiCall("status");
      lastStatusAt = Date.now();
      renderDashboard(data, force);
      if (!silent) showToast("状态已刷新");
    } catch (err) {
      if (!silent) showToast(err.message || "读取状态失败");
    } finally {
      statusInFlight = false;
      btn.classList.remove("spinning");
    }
  }

  // Ultra-fast dedicated log loader (<15ms, zero lag on Safety tab)
  async function refreshLogs(force = false) {
    if (!force && Date.now() - lastLogsAt < LOGS_TTL_MS) return;
    if (logsInFlight) return;
    logsInFlight = true;
    try {
      const data = await apiCall("logs");
      lastLogsAt = Date.now();
      $("logViewer").textContent = data.logs || "暂无运行日志。";
      if (data.crashLogs && data.crashLogs.trim().length > 0) {
        $("crashLogSection").classList.remove("hidden");
        $("crashLogViewer").textContent = data.crashLogs;
      } else {
        $("crashLogSection").classList.add("hidden");
      }
    } catch (_) {
      $("logViewer").textContent = "读取日志失败。";
    } finally {
      logsInFlight = false;
    }
  }

  // ---------------------------------------------------------------------------
  // Native Package Label Lookup & Power Culprit Top 5 Scanner
  // ---------------------------------------------------------------------------
  function queryNativePackagesInfo(pkgs) {
    const infoMap = new Map();
    if (!pkgs || pkgs.length === 0) return infoMap;

    if (typeof window.ksu !== "undefined" && typeof window.ksu.getPackagesInfo === "function") {
      const chunkSize = 40;
      for (let i = 0; i < pkgs.length; i += chunkSize) {
        const chunk = pkgs.slice(i, i + chunkSize);
        try {
          const raw = window.ksu.getPackagesInfo(JSON.stringify(chunk));
          const parsed = typeof raw === "string" ? JSON.parse(raw) : raw;
          if (Array.isArray(parsed)) {
            parsed.forEach((item) => {
              if (item && item.packageName) {
                infoMap.set(item.packageName, item.appLabel || item.label || "");
              }
            });
          }
        } catch (_) {}
      }
    }

    if (infoMap.size === 0 && typeof window.$packageManager !== "undefined" && typeof window.$packageManager.getApplicationInfo === "function") {
      pkgs.forEach((pkg) => {
        try {
          const ai = window.$packageManager.getApplicationInfo(pkg, 0);
          if (ai && typeof ai.getLabel === "function") {
            const lbl = ai.getLabel();
            if (lbl) infoMap.set(pkg, lbl);
          }
        } catch (_) {}
      });
    }
    return infoMap;
  }

  async function scanPowerCulprits() {
    const btn = $("btnScanCulprits");
    const card = $("culpritCard");
    btn.disabled = true;
    btn.textContent = "扫描中...";
    try {
      const res = await apiCall("wake_top");
      const items = res.items || [];
      if (items.length === 0) {
        card.innerHTML = `<div class="wl-empty">当前未发现异常高频定时唤醒应用，待机状态良好。</div>`;
        return;
      }

      const labelMap = queryNativePackagesInfo(items.map((x) => x.pkg));
      card.innerHTML = "";
      const frag = document.createDocumentFragment();

      items.forEach((item) => {
        const label = (labelMap.get(item.pkg) || "").trim() || fallbackLabel(item.pkg);
        const row = document.createElement("div");
        row.className = "app-row";

        const left = document.createElement("div");
        left.className = "app-left";
        left.appendChild(createIconEl(item.pkg, label));

        const meta = document.createElement("div");
        meta.className = "app-meta";
        const titleLine = document.createElement("div");
        titleLine.className = "app-title-line";

        const lblEl = document.createElement("span");
        lblEl.className = "app-label";
        lblEl.textContent = label;
        titleLine.appendChild(lblEl);

        const badge = document.createElement("span");
        badge.className = "wake-badge";
        badge.textContent = `${item.wakeups} 次唤醒`;
        titleLine.appendChild(badge);

        const sub = document.createElement("div");
        sub.className = "pkg-sub";
        sub.textContent = item.pkg;

        meta.appendChild(titleLine);
        meta.appendChild(sub);
        left.appendChild(meta);

        const actionBtn = document.createElement("button");
        if (item.whitelisted) {
          actionBtn.className = "btn btn-small btn-danger-ghost";
          actionBtn.textContent = "移出白名单";
          actionBtn.addEventListener("click", async () => {
            try {
              await apiCall(`whitelist_remove "${item.pkg}"`);
              whitelistSet.delete(item.pkg);
              actionBtn.className = "btn btn-small btn-secondary";
              actionBtn.textContent = "已允许冻结";
              actionBtn.disabled = true;
              showToast(`已将 ${label} 移出白名单，息屏将被冻结`);
            } catch (_) {
              showToast("操作失败");
            }
          });
        } else {
          actionBtn.className = "btn btn-small btn-secondary";
          actionBtn.textContent = "息屏已受控";
          actionBtn.disabled = true;
        }

        row.appendChild(left);
        row.appendChild(actionBtn);
        frag.appendChild(row);
      });

      card.appendChild(frag);
    } catch (err) {
      card.innerHTML = `<div class="wl-empty">扫描失败：${err.message || "请重试"}</div>`;
    } finally {
      btn.disabled = false;
      btn.textContent = "重新扫描";
    }
  }

  // ---------------------------------------------------------------------------
  // Whitelist Management
  // ---------------------------------------------------------------------------
  async function loadWhitelistAndApps(forceReload = false) {
    try {
      const wlRes = await apiCall("whitelist_get");
      whitelistSet = new Set(wlRes.packages || []);
      $("wlCount").textContent = whitelistSet.size;

      if (!appCatalogLoaded || forceReload) {
        let userPkgs = [];
        if (typeof window.ksu !== "undefined" && typeof window.ksu.listPackages === "function") {
          try {
            const raw = window.ksu.listPackages("user");
            const parsed = typeof raw === "string" ? JSON.parse(raw) : raw;
            if (Array.isArray(parsed)) userPkgs = parsed;
          } catch (_) {}
        }
        if (userPkgs.length === 0) {
          try {
            const appRes = await apiCall("list_user_apps");
            userPkgs = appRes.apps || [];
          } catch (_) {}
        }

        const allPkgs = Array.from(new Set([...userPkgs, ...whitelistSet]));
        const labelMap = queryNativePackagesInfo(allPkgs);

        appCatalog = allPkgs.map((pkg) => {
          const nativeLabel = (labelMap.get(pkg) || "").trim();
          return {
            pkg,
            label: nativeLabel || fallbackLabel(pkg),
            recommended: RECOMMENDED_REGEX.test(pkg)
          };
        });
        appCatalogLoaded = true;
      }

      renderAppList();
    } catch (err) {
      $("appListCard").innerHTML = `<div class="wl-empty">加载应用列表失败：${err.message || "未知错误"}</div>`;
    }
  }

  function renderAppList() {
    const container = $("appListCard");
    const kw = ($("appSearch").value || "").trim().toLowerCase();

    let items = appCatalog.filter((item) => {
      const isWl = whitelistSet.has(item.pkg);
      if (currentFilter === "whitelisted" && !isWl) return false;
      if (currentFilter === "recommended" && !item.recommended) return false;
      if (kw) {
        return item.label.toLowerCase().includes(kw) || item.pkg.toLowerCase().includes(kw);
      }
      return true;
    });

    items.sort((a, b) => {
      const wa = whitelistSet.has(a.pkg) ? 1 : 0;
      const wb = whitelistSet.has(b.pkg) ? 1 : 0;
      if (wa !== wb) return wb - wa;
      if (a.recommended !== b.recommended) return a.recommended ? -1 : 1;
      return a.label.localeCompare(b.label, "zh-CN");
    });

    container.innerHTML = "";
    if (items.length === 0) {
      container.innerHTML = `<div class="wl-empty">没有匹配的应用</div>`;
      return;
    }

    const frag = document.createDocumentFragment();
    items.forEach((item) => {
      const isWl = whitelistSet.has(item.pkg);
      const row = document.createElement("div");
      row.className = "app-row";

      const left = document.createElement("div");
      left.className = "app-left";
      left.appendChild(createIconEl(item.pkg, item.label));

      const meta = document.createElement("div");
      meta.className = "app-meta";

      const titleLine = document.createElement("div");
      titleLine.className = "app-title-line";

      const labelEl = document.createElement("span");
      labelEl.className = "app-label";
      labelEl.textContent = item.label;
      titleLine.appendChild(labelEl);

      if (item.recommended) {
        const tag = document.createElement("span");
        tag.className = "rec-tag";
        tag.textContent = "建议保留";
        titleLine.appendChild(tag);
      }

      const subEl = document.createElement("div");
      subEl.className = "pkg-sub";
      subEl.textContent = item.pkg;

      meta.appendChild(titleLine);
      meta.appendChild(subEl);

      left.appendChild(meta);

      const swLabel = document.createElement("label");
      swLabel.className = "switch";
      const cb = document.createElement("input");
      cb.type = "checkbox";
      cb.checked = isWl;
      const track = document.createElement("span");
      track.className = "track";
      swLabel.appendChild(cb);
      swLabel.appendChild(track);

      cb.addEventListener("change", async () => {
        const wantAdd = cb.checked;
        try {
          await apiCall(`${wantAdd ? "whitelist_add" : "whitelist_remove"} "${item.pkg}"`);
          if (wantAdd) whitelistSet.add(item.pkg);
          else whitelistSet.delete(item.pkg);
          $("wlCount").textContent = whitelistSet.size;
          showToast(wantAdd ? `已加白：${item.label}` : `已移出白名单：${item.label}`);
          if (currentFilter === "whitelisted" && !wantAdd) renderAppList();
        } catch (err) {
          cb.checked = !wantAdd;
          showToast("操作失败: " + err.message);
        }
      });

      row.appendChild(left);
      row.appendChild(swLabel);
      frag.appendChild(row);
    });

    container.appendChild(frag);
  }

  // ---------------------------------------------------------------------------
  // Event Wiring (Zero-Lag Tab Switching with Background Refresh)
  // ---------------------------------------------------------------------------
  document.querySelectorAll(".nav-item").forEach((btn) => {
    btn.addEventListener("click", () => {
      document.querySelectorAll(".nav-item").forEach((b) => b.classList.remove("active"));
      document.querySelectorAll(".tab-panel").forEach((p) => p.classList.remove("active"));
      btn.classList.add("active");
      const tab = btn.dataset.tab;
      $(`tab-${tab}`).classList.add("active");

      // Defer backend calls to next frame so tab transition paints instantaneously
      requestAnimationFrame(() => {
        if (tab === "whitelist") {
          loadWhitelistAndApps(false);
        } else if (tab === "dashboard") {
          refreshStatus(true, false);
        } else if (tab === "safety") {
          refreshLogs(false);
        }
      });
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

  document.querySelectorAll(".filter-pill").forEach((pill) => {
    pill.addEventListener("click", () => {
      document.querySelectorAll(".filter-pill").forEach((p) => p.classList.remove("active"));
      pill.classList.add("active");
      currentFilter = pill.dataset.filter;
      renderAppList();
    });
  });

  $("appSearch").addEventListener("input", () => renderAppList());

  $("btnRefresh").addEventListener("click", () => {
    refreshStatus(false, true);
    if ($("tab-safety").classList.contains("active")) refreshLogs(true);
    if ($("tab-whitelist").classList.contains("active")) loadWhitelistAndApps(true);
  });

  $("btnScanCulprits").addEventListener("click", () => scanPowerCulprits());

  $("btnToggleDaemon").addEventListener("click", async () => {
    const running = currentState && currentState.daemon && currentState.daemon.running;
    try {
      await apiCall(running ? "stop" : "start");
      showToast(running ? "已停止并完整回滚" : "VeloxDoze 已免重启启动");
      await refreshStatus(true, true);
    } catch (err) {
      showToast("操作失败: " + err.message);
    }
  });

  const doRollback = async () => {
    try {
      await apiCall("stop");
      showToast("已完成全量参数回滚与解冻");
      await refreshStatus(true, true);
      refreshLogs(true);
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
      await refreshStatus(true, true);
      refreshLogs(true);
    } catch (err) {
      showToast("清除失败");
    }
  });

  $("btnExportCfg").addEventListener("click", async () => {
    try {
      const res = await apiCall("export_config");
      showToast(res.ok ? "已导出到 Download/VeloxDoze_backup.json" : "导出失败");
    } catch (err) {
      showToast("导出失败: " + err.message);
    }
  });

  $("btnImportCfg").addEventListener("click", async () => {
    try {
      const res = await apiCall("import_config");
      if (res.ok) {
        showToast(res.reloaded ? "已从备份还原并热生效" : "已从备份还原配置与白名单");
        await refreshStatus(true, true);
        if (appCatalogLoaded) loadWhitelistAndApps(true);
      } else {
        showToast("未找到备份文件 Download/VeloxDoze_backup.json");
      }
    } catch (err) {
      showToast("未找到备份文件或格式错误");
    }
  });

  $("btnSaveConfig").addEventListener("click", async () => {
    const pairs = [];
    SLIDER_KEYS.forEach((k) => pairs.push(`${k}=${$(`cfg_${k}`).value}`));
    TOGGLE_KEYS.forEach((k) => pairs.push(`${k}=${$(`cfg_${k}`).checked ? 1 : 0}`));
    try {
      const res = await apiCall(`save_config ${pairs.join(" ")}`);
      showToast(res.reloaded ? "已保存并即时热生效（免重启）" : "已保存，启动引擎后生效");
      setTimeout(() => refreshStatus(true, true), 150);
    } catch (err) {
      showToast("保存失败: " + err.message);
    }
  });

  $("btnResetDefaults").addEventListener("click", async () => {
    try {
      await apiCall("reset_defaults");
      showToast("已恢复出厂安全默认参数并即时生效");
      setTimeout(() => refreshStatus(true, true), 150);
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
      await loadWhitelistAndApps(true);
    } catch (err) {
      showToast("添加失败");
    }
  });

  // Boot
  refreshStatus(true, true);
})();
