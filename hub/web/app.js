"use strict";

const byId = (id) => document.getElementById(id);
const state = {
  refreshTimer: null,
  loading: false,
  dashboard: null,
};

function setHidden(element, hidden) {
  element.hidden = hidden;
}

function showLogin(message = "") {
  setHidden(byId("app-view"), true);
  setHidden(byId("login-view"), false);
  byId("login-error").textContent = message;
  byId("password").value = "";
  window.setTimeout(() => byId("password").focus(), 30);
}

function showApp() {
  setHidden(byId("login-view"), true);
  setHidden(byId("app-view"), false);
  byId("login-error").textContent = "";
}

async function request(path, options = {}) {
  const response = await fetch(path, {
    credentials: "same-origin",
    cache: "no-store",
    ...options,
    headers: {
      Accept: "application/json",
      "X-Requested-With": "btcpuzzle-hub",
      ...(options.body ? { "Content-Type": "application/json" } : {}),
      ...(options.headers || {}),
    },
  });
  let body = null;
  const contentType = response.headers.get("content-type") || "";
  if (contentType.includes("application/json")) {
    body = await response.json().catch(() => null);
  }
  return { response, body };
}

async function boot() {
  try {
    const { response } = await request("/api/me");
    if (!response.ok) {
      showLogin();
      return;
    }
    showApp();
    await refreshDashboard();
  } catch (_error) {
    showLogin("无法连接服务器，请稍后再试。");
  }
}

async function login(event) {
  event.preventDefault();
  const button = byId("login-button");
  const password = byId("password").value;
  const errorBox = byId("login-error");
  errorBox.textContent = "";
  button.disabled = true;
  button.textContent = "登录中…";
  try {
    const { response, body } = await request("/login", {
      method: "POST",
      body: JSON.stringify({ password }),
    });
    if (!response.ok) {
      errorBox.textContent = body?.error || "登录失败";
      return;
    }
    showApp();
    await refreshDashboard();
  } catch (_error) {
    errorBox.textContent = "网络错误，请稍后再试。";
  } finally {
    button.disabled = false;
    button.textContent = "登录";
  }
}

async function logout() {
  try {
    await request("/logout", { method: "POST" });
  } catch (_error) {
    // The local view is cleared even if the request fails.
  }
  stopRefreshTimer();
  showLogin();
}

function stopRefreshTimer() {
  if (state.refreshTimer !== null) {
    window.clearInterval(state.refreshTimer);
    state.refreshTimer = null;
  }
}

function startRefreshTimer() {
  stopRefreshTimer();
  state.refreshTimer = window.setInterval(() => {
    if (document.visibilityState === "visible") {
      refreshDashboard();
    }
  }, 30000);
}

async function refreshDashboard() {
  if (state.loading || byId("app-view").hidden) {
    return;
  }
  state.loading = true;
  byId("refresh-button").disabled = true;
  try {
    const { response, body } = await request("/api/dashboard");
    if (response.status === 401) {
      stopRefreshTimer();
      showLogin("登录已过期，请重新登录。");
      return;
    }
    if (!response.ok || !body) {
      throw new Error(body?.error || "刷新失败");
    }
    setHidden(byId("global-error"), true);
    renderDashboard(body);
  } catch (error) {
    const box = byId("global-error");
    box.textContent = error.message || "刷新失败，请稍后再试。";
    box.hidden = false;
  } finally {
    state.loading = false;
    byId("refresh-button").disabled = false;
  }
}

function renderDashboard(data) {
  state.dashboard = data;
  byId("summary-total").textContent = String(data.summary.total_workers);
  byId("summary-online").textContent = String(data.summary.online);
  byId("summary-offline").textContent = String(data.summary.offline);
  byId("summary-speed").textContent = data.summary.speed_formatted;
  byId("summary-xmr-speed").textContent = data.summary.xmr_hashrate_formatted || "0 H/s";
  byId("updated-at").textContent = `更新于 ${formatClock(data.now)}`;
  byId("telegram-state").textContent = data.telegram_configured
    ? "Telegram 通知已启用"
    : "Telegram 通知未配置";

  renderWorkers(data.workers || []);
  renderKeys(data.found_keys || []);
}

function renderWorkers(workers) {
  const list = byId("workers-list");
  list.replaceChildren();
  byId("workers-count").textContent = `${workers.length} 台`;
  byId("workers-empty").hidden = workers.length > 0;
  for (const worker of workers) {
    list.appendChild(buildWorkerCard(worker));
  }
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

function buildWorkerCard(worker) {
  const card = element("article", "worker-card");
  const isXmr = worker.miner_mode === "xmr";
  const isPaused = Boolean(worker.paused);

  const head = element("div", "worker-head");
  const title = element("div", "worker-title");
  const displayName = worker.display_name || worker.device_id;
  title.appendChild(element("h3", "", displayName));
  const subParts = [];
  if (displayName !== worker.device_id) subParts.push(`设备 ${worker.device_id}`);
  if (worker.worker_name && worker.worker_name !== worker.device_id) subParts.push(`worker ${worker.worker_name}`);
  if (worker.hostname && worker.hostname !== worker.device_id) subParts.push(worker.hostname);
  const cpuModel = worker.cpu_model || worker.model;
  if (cpuModel) subParts.push(cpuModel);
  if (worker.client_version) subParts.push(`v${worker.client_version}`);
  title.appendChild(element("p", "worker-subtitle", subParts.join(" · ") || "等待设备元数据"));
  head.appendChild(title);
  const badges = element("div", "worker-badges");
  badges.appendChild(element("span", `mode-pill ${isXmr ? "xmr" : "btc"}`, isXmr ? "XMR" : "BTC"));
  const statusClass = isPaused ? "paused" : (worker.online ? "online" : "offline");
  const statusText = isPaused ? "已暂停" : (worker.online ? "在线" : "离线");
  badges.appendChild(element("span", `status-pill ${statusClass}`, statusText));
  head.appendChild(badges);
  card.appendChild(head);

  const metrics = element("div", "metrics-grid");
  if (isXmr) {
    metrics.appendChild(metric("实时算力", worker.xmr_hashrate_formatted || "0 H/s"));
    metrics.appendChild(metric("Shares", `${worker.xmr_shares_good || 0} / ${worker.xmr_shares_total || 0}`));
    metrics.appendChild(metric("运行配置", runtimeLabel(worker)));
    metrics.appendChild(metric("矿池连接", worker.xmr_connected ? "SupportXMR · 已连接" : "SupportXMR · 未连接"));
    metrics.appendChild(metric(worker.online ? "连续在线" : "最近在线",
      worker.online ? formatDuration(worker.online_seconds) : timeAgo(worker.last_seen_ago, worker.last_seen)));
    metrics.appendChild(metric("HugePages", hugePagesText(worker)));
    metrics.appendChild(metric("矿工", "Monero · rx/0"));
    metrics.appendChild(metric("累计在线", formatDuration(worker.total_online_seconds || 0)));
  } else {
    metrics.appendChild(metric("实时速度", worker.speed_formatted || "0 keys/s"));
    metrics.appendChild(metric("Puzzle", worker.puzzle ? `Puzzle ${worker.puzzle}` : "未知"));
    metrics.appendChild(metric("运行配置", runtimeLabel(worker)));
    metrics.appendChild(metric(worker.online ? "连续在线" : "最近在线",
      worker.online ? formatDuration(worker.online_seconds) : timeAgo(worker.last_seen_ago, worker.last_seen)));
    metrics.appendChild(metric("已扫范围", `${worker.ranges_scanned || 0} 个`));
    metrics.appendChild(metric("累计在线", formatDuration(worker.total_online_seconds || 0)));
  }
  card.appendChild(metrics);

  if (!isXmr && worker.range_hex) {
    card.appendChild(element("p", "range-line mono", `当前 Range：${worker.range_hex}`));
  }

  if (!isXmr && worker.progress_available) {
    const block = element("div", "progress-block");
    const meta = element("div", "progress-meta");
    const percent = Math.max(0, Math.min(100, Number(worker.progress_percent) || 0));
    meta.appendChild(element("span", "", `当前范围 ${percent.toFixed(1)}%`));
    const eta = worker.eta_seconds > 0 ? `ETA ${formatDuration(worker.eta_seconds)}` : "ETA 计算中";
    meta.appendChild(element("span", "", eta));
    block.appendChild(meta);
    const track = element("div", "progress-track");
    const bar = element("div", "progress-bar");
    bar.style.width = `${percent}%`;
    track.appendChild(bar);
    block.appendChild(track);
    if (worker.progress_stale) {
      block.appendChild(element("p", "stale-note", "进度检查点已超过 15 分钟未更新"));
    }
    card.appendChild(block);
  }

  const actions = element("div", "worker-actions");
  const renameButton = element("button", "card-button", "重命名");
  renameButton.type = "button";
  renameButton.addEventListener("click", () => openRenameDialog(worker));
  actions.appendChild(renameButton);

  const switchButton = element("button", "card-button",
    isXmr ? "切到 BTC Puzzle" : "切到 XMR");
  switchButton.type = "button";
  switchButton.disabled = isPaused || (!isXmr && !worker.xmr_available);
  if (isPaused) {
    switchButton.title = "设备已暂停，请先启动挖矿";
  } else if (!isXmr && !worker.xmr_available) {
    switchButton.title = "该设备尚未安装 XMRig，请先在设备上运行新版安装器";
  }
  switchButton.addEventListener("click", () => confirmSwitchMiner(worker, isXmr ? "btcpuzzle" : "xmr"));
  actions.appendChild(switchButton);

  const threadsButton = element("button", "card-button", "改线程");
  threadsButton.type = "button";
  threadsButton.disabled = isPaused || (!isXmr && worker.backend !== "cpu");
  if (isPaused) {
    threadsButton.title = "设备已暂停，请先启动挖矿";
  } else if (threadsButton.disabled) {
    threadsButton.title = "仅 CPU 后端可调整挖矿线程";
  }
  threadsButton.addEventListener("click", () => openThreadsDialog(worker));
  actions.appendChild(threadsButton);

  if (isXmr) {
    const autoTuneButton = element("button", "card-button", "自动调优");
    autoTuneButton.type = "button";
    autoTuneButton.disabled = isPaused;
    autoTuneButton.title = "自动检测 CPU 拓扑、内存、HugePages、MSR，并重新生成 XMRig 配置";
    autoTuneButton.addEventListener("click", () => confirmAutoTuneWorker(worker));
    actions.appendChild(autoTuneButton);
  }

  const runButton = element("button", "card-button", isPaused ? "启动挖矿" : "停止挖矿");
  runButton.type = "button";
  runButton.addEventListener("click", () => (
    isPaused ? confirmStartWorker(worker) : confirmStopWorker(worker)
  ));
  actions.appendChild(runButton);

  const restartButton = element("button", "card-button", isXmr ? "重启 XMR" : "重启 BTC");
  restartButton.type = "button";
  restartButton.disabled = isPaused;
  if (isPaused) restartButton.title = "设备已暂停，请先启动挖矿";
  restartButton.addEventListener("click", () => confirmRestartWorker(worker));
  actions.appendChild(restartButton);
  card.appendChild(actions);

  return card;
}

function metric(label, value) {
  const box = element("div", "metric");
  box.appendChild(element("span", "", label));
  box.appendChild(element("strong", "", value));
  return box;
}

function runtimeLabel(worker) {
  const backend = (worker.backend || "").toUpperCase();
  if (worker.miner_mode === "xmr") {
    if (worker.cpu_total_threads > 0) {
      const current = worker.cpu_threads === 0 ? `全部/${worker.cpu_total_threads}` : `${worker.cpu_threads}/${worker.cpu_total_threads}`;
      return `XMR · CPU · ${current} 线程`;
    }
    return worker.cpu_threads > 0 ? `XMR · CPU · ${worker.cpu_threads} 线程` : "XMR · CPU · 全部线程";
  }
  if (worker.backend === "cpu") {
    if (worker.cpu_total_threads > 0) {
      const current = worker.cpu_threads === 0 ? `全部/${worker.cpu_total_threads}` : `${worker.cpu_threads}/${worker.cpu_total_threads}`;
      return `CPU · ${current} 线程`;
    }
    return worker.cpu_threads > 0 ? `CPU · ${worker.cpu_threads} 线程` : "CPU · 全部线程";
  }
  if (worker.device_count > 1) {
    return `${backend || "GPU"} · ${worker.device_count} 卡`;
  }
  return backend || worker.model || "未知";
}

function hugePagesText(worker) {
  const allocated = Number(worker.xmr_hugepages_allocated) || 0;
  const total = Number(worker.xmr_hugepages_total) || 0;
  if (total <= 0) return "未分配";
  return `${allocated} / ${total}`;
}

function workerDisplayName(worker) {
  return worker.display_name || worker.device_id;
}

async function openRenameDialog(worker) {
  const current = worker.display_name || worker.device_id;
  const value = window.prompt("新的网页显示名称（1–40 个字符）", current);
  if (value === null) return;
  const name = value.trim();
  if (!name) {
    window.alert("显示名称不能为空。");
    return;
  }
  await sendDeviceCommand(worker.device_id, "rename", name);
}

async function openThreadsDialog(worker) {
  const total = Number(worker.cpu_total_threads) || 0;
  const current = String(worker.cpu_threads ?? 0);
  const hint = total > 0 ? `0 = 全部线程，当前逻辑线程总数 ${total}` : "0 = 全部逻辑线程";
  const minerName = worker.miner_mode === "xmr" ? "XMRig" : "btcpuzzle";
  const value = window.prompt(`${minerName} CPU 挖矿线程数（${hint}）`, current);
  if (value === null) return;
  const parsed = Number(value.trim());
  if (!Number.isInteger(parsed) || parsed < 0 || parsed > 4096 || (total > 0 && parsed > total)) {
    window.alert(total > 0 ? `线程数必须是 0–${total} 的整数。` : "线程数必须是 0–4096 的整数。");
    return;
  }
  await sendDeviceCommand(worker.device_id, "set_threads", String(parsed));
}

async function confirmSwitchMiner(worker, target) {
  const name = workerDisplayName(worker);
  const targetLabel = target === "xmr" ? "XMR（Monero）" : "BTC Puzzle 71";
  const detail = target === "xmr"
    ? "当前 BTC Puzzle 进程会停止，进度已保存，之后可切回继续。"
    : "当前 XMRig 进程会停止，BTC Puzzle 会从上次保存的 range 继续。";
  if (!window.confirm(`确认把 ${name} 切换到 ${targetLabel}？\n${detail}`)) {
    return;
  }
  await sendDeviceCommand(worker.device_id, "switch_miner", target);
}

async function confirmRestartWorker(worker) {
  const name = workerDisplayName(worker);
  const isXmr = worker.miner_mode === "xmr";
  const service = isXmr ? "xmrig.service" : "btcpuzzle.service";
  const detail = isXmr ? "XMRig 会自动重连中转矿池。" : "当前 range 会保存并在重启后继续。";
  if (!window.confirm(`确认重启 ${name} 的 ${service}？\n${detail}`)) {
    return;
  }
  await sendDeviceCommand(worker.device_id, "restart", "");
}

async function confirmAutoTuneWorker(worker) {
  const name = workerDisplayName(worker);
  if (!window.confirm(`确认让 ${name} 自动检测硬件并调优 XMRig？\n会重新计算线程、CPU 绑定、RandomX 模式和 HugePages，并重启 xmrig.service。`)) {
    return;
  }
  await sendDeviceCommand(worker.device_id, "set_threads", "auto");
}

async function confirmStopWorker(worker) {
  const name = workerDisplayName(worker);
  const mode = worker.miner_mode === "xmr" ? "XMR" : "BTC Puzzle";
  if (!window.confirm(`确认暂停 ${name} 的 ${mode} 挖矿？\n会停止并禁用当前矿工服务，保留配置和进度；网页会显示“已暂停”。`)) {
    return;
  }
  await sendDeviceCommand(worker.device_id, "stop_miner", "");
}

async function confirmStartWorker(worker) {
  const name = workerDisplayName(worker);
  const mode = worker.miner_mode === "xmr" ? "XMR" : "BTC Puzzle";
  if (!window.confirm(`确认启动 ${name} 的 ${mode} 挖矿？`)) {
    return;
  }
  await sendDeviceCommand(worker.device_id, "start_miner", "");
}

let toastTimer = null;

function showToast(message, isError = false) {
  const toast = byId("toast");
  toast.textContent = message;
  toast.className = isError ? "toast error" : "toast";
  toast.hidden = false;
  if (toastTimer !== null) window.clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => {
    toast.hidden = true;
    toastTimer = null;
  }, 4200);
}

async function sendDeviceCommand(deviceID, action, value = "") {
  try {
    const { response, body } = await request("/api/commands", {
      method: "POST",
      body: JSON.stringify({ device_id: deviceID, action, value: String(value) }),
    });
    if (!response.ok) {
      showToast(`操作失败：${body?.error || `HTTP ${response.status}`}`, true);
      return null;
    }
    const command = body?.command;
    if (action === "rename") {
      showToast(`显示名称已改为「${value}」`);
    } else if (action === "switch_miner") {
      showToast(`命令 #${command?.id ?? "?"} 已下发，正在切换到 ${value === "xmr" ? "XMR" : "BTC Puzzle"}…`);
    } else if (action === "set_threads" && value === "auto") {
      showToast(`命令 #${command?.id ?? "?"} 已下发，正在自动检测并调优 XMRig…`);
    } else if (action === "stop_miner") {
      showToast(`命令 #${command?.id ?? "?"} 已下发，正在暂停挖矿…`);
    } else if (action === "start_miner") {
      showToast(`命令 #${command?.id ?? "?"} 已下发，正在启动挖矿…`);
    } else if (command?.status === "done") {
      showToast(`命令 #${command.id} 已完成：${command.result || "ok"}`);
    } else {
      showToast(`命令 #${command?.id ?? "?"} 已通过 HTTP 下发，等待设备执行…`);
    }
    window.setTimeout(refreshDashboard, 1200);
    window.setTimeout(refreshDashboard, 5000);
    return body;
  } catch (error) {
    showToast(`操作失败：${error.message || "命令下发失败"}`, true);
    return null;
  }
}

async function confirmUpdateAllAgents() {
  const total = state.dashboard?.workers?.length || 0;
  if (!window.confirm(`确认向全部 ${total} 台设备批量下发 Agent 更新？\n\n只更新脚本和服务定义，不会停止当前 BTC/XMR 挖矿；更新完成后 agent 会自动重启加载新版本。离线设备会在下次上线后执行。`)) {
    return;
  }
  const button = byId("update-agents-button");
  const oldText = button.textContent;
  button.disabled = true;
  button.textContent = "下发中…";
  try {
    const { response, body } = await request("/api/commands/batch", {
      method: "POST",
      body: JSON.stringify({ action: "update_agent", device_ids: [] }),
    });
    if (!response.ok) {
      showToast(`批量更新失败：${body?.error || `HTTP ${response.status}`}`, true);
      return;
    }
    const queued = body?.queued?.length || 0;
    const skipped = body?.skipped?.length || 0;
    showToast(`Agent 更新已下发：${queued} 台${skipped > 0 ? `，跳过 ${skipped} 台` : ""}`);
    window.setTimeout(refreshDashboard, 1500);
    window.setTimeout(refreshDashboard, 8000);
  } catch (error) {
    showToast(`批量更新失败：${error.message || "请求失败"}`, true);
  } finally {
    button.disabled = false;
    button.textContent = oldText;
  }
}

function renderKeys(keys) {
  const list = byId("keys-list");
  list.replaceChildren();
  byId("keys-count").textContent = `${keys.length} 个`;
  byId("keys-empty").hidden = keys.length > 0;
  for (const key of keys) {
    list.appendChild(buildKeyCard(key));
  }
}

function buildKeyCard(key) {
  const card = element("article", "key-card");
  const head = element("div", "key-head");
  const title = element("div");
  title.appendChild(element("h3", "", `Puzzle ${key.puzzle} · 找到密钥`));
  title.appendChild(element("p", "worker-subtitle", `${key.device_id} / ${key.worker_name}`));
  head.appendChild(title);
  head.appendChild(element("span", "pill", formatDateTime(key.found_at)));
  card.appendChild(head);

  const meta = element("div", "key-meta");
  meta.appendChild(element("span", "mono", `Address：${key.address || "未知"}`));
  meta.appendChild(element("span", "mono", `Range：${key.range_hex || "未知"}`));
  meta.appendChild(element("span", "", key.tg_sent ? "Telegram 已发送" : "Telegram 待发送"));
  card.appendChild(meta);

  const details = document.createElement("details");
  details.appendChild(element("summary", "", "查看 RSA 加密密文"));
  details.appendChild(element("pre", "ciphertext mono", key.encrypted_key));
  const copy = element("button", "copy-button", "复制密文");
  copy.type = "button";
  copy.addEventListener("click", async () => {
    const ok = await copyText(key.encrypted_key);
    copy.textContent = ok ? "已复制" : "复制失败";
    window.setTimeout(() => {
      copy.textContent = "复制密文";
    }, 1800);
  });
  details.appendChild(copy);
  card.appendChild(details);
  return card;
}

async function copyText(text) {
  try {
    if (navigator.clipboard && window.isSecureContext) {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch (_error) {
    // Fall back to a temporary textarea.
  }
  const textarea = document.createElement("textarea");
  textarea.value = text;
  textarea.setAttribute("readonly", "");
  textarea.className = "mono";
  textarea.style.position = "fixed";
  textarea.style.opacity = "0";
  document.body.appendChild(textarea);
  textarea.select();
  let ok = false;
  try {
    ok = document.execCommand("copy");
  } catch (_error) {
    ok = false;
  }
  textarea.remove();
  return ok;
}

function formatClock(unixSeconds) {
  if (!unixSeconds) return "未知";
  return new Date(unixSeconds * 1000).toLocaleTimeString("zh-CN", {
    hour12: false,
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

function formatDateTime(unixSeconds) {
  if (!unixSeconds) return "时间未知";
  return new Date(unixSeconds * 1000).toLocaleString("zh-CN", {
    hour12: false,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
  });
}

function timeAgo(seconds, timestamp) {
  if (!timestamp) return "从未上线";
  if (seconds === 0) return "刚刚";
  return `${formatDuration(seconds)}前`;
}

function formatDuration(totalSeconds) {
  let seconds = Math.max(0, Math.floor(Number(totalSeconds) || 0));
  const days = Math.floor(seconds / 86400);
  seconds %= 86400;
  const hours = Math.floor(seconds / 3600);
  seconds %= 3600;
  const minutes = Math.floor(seconds / 60);
  seconds %= 60;
  const parts = [];
  if (days) parts.push(`${days}天`);
  if (hours || days) parts.push(`${hours}小时`);
  if (minutes || hours || days) parts.push(`${minutes}分`);
  parts.push(`${seconds}秒`);
  return parts.join("");
}

byId("login-form").addEventListener("submit", login);
byId("logout-button").addEventListener("click", logout);
byId("update-agents-button").addEventListener("click", confirmUpdateAllAgents);
byId("refresh-button").addEventListener("click", refreshDashboard);
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible" && !byId("app-view").hidden) {
    refreshDashboard();
  }
});

startRefreshTimer();
boot();
