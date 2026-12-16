"use strict";

const byId = (id) => document.getElementById(id);
const state = {
  refreshTimer: null,
  loading: false,
  dashboard: null,
  terminalReady: false,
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
  byId("updated-at").textContent = `更新于 ${formatClock(data.now)}`;
  byId("telegram-state").textContent = data.telegram_configured
    ? "Telegram 通知已启用"
    : "Telegram 通知未配置";

  renderWorkers(data.workers || []);
  renderTerminalDevices(data.workers || []);
  renderCommandHistory(data.recent_commands || []);
  renderKeys(data.found_keys || []);
  initTerminal();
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
  head.appendChild(element("span", `status-pill ${worker.online ? "online" : "offline"}`,
    worker.online ? "在线" : "离线"));
  card.appendChild(head);

  const metrics = element("div", "metrics-grid");
  metrics.appendChild(metric("实时速度", worker.speed_formatted || "0 keys/s"));
  metrics.appendChild(metric("Puzzle", worker.puzzle ? `Puzzle ${worker.puzzle}` : "未知"));
  metrics.appendChild(metric("运行配置", runtimeLabel(worker)));
  metrics.appendChild(metric(worker.online ? "连续在线" : "最近在线",
    worker.online ? formatDuration(worker.online_seconds) : timeAgo(worker.last_seen_ago, worker.last_seen)));
  metrics.appendChild(metric("已扫范围", `${worker.ranges_scanned || 0} 个`));
  metrics.appendChild(metric("累计在线", formatDuration(worker.total_online_seconds || 0)));
  card.appendChild(metrics);

  if (worker.range_hex) {
    card.appendChild(element("p", "range-line mono", `当前 Range：${worker.range_hex}`));
  }

  if (worker.progress_available) {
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

  const threadsButton = element("button", "card-button", "改线程");
  threadsButton.type = "button";
  threadsButton.disabled = worker.backend !== "cpu";
  if (worker.backend !== "cpu") threadsButton.title = "仅 CPU 后端可调整挖矿线程";
  threadsButton.addEventListener("click", () => openThreadsDialog(worker));
  actions.appendChild(threadsButton);

  const restartButton = element("button", "card-button", "重启挖矿");
  restartButton.type = "button";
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

function initTerminal() {
  if (state.terminalReady) return;
  state.terminalReady = true;
  appendTerminalLine("Puzzle 中心安全命令终端已连接。输入 help 查看可用命令。", "muted");
}

function appendTerminalLine(text, className = "") {
  initTerminal();
  const output = byId("terminal-output");
  const line = element("div", `terminal-line ${className}`.trim(), text);
  output.appendChild(line);
  output.scrollTop = output.scrollHeight;
}

function terminalHelp() {
  return [
    "安全命令终端（仅白名单操作，不是 shell）：",
    "  help                 显示帮助",
    "  status               查看当前选中设备状态",
    "  status all           查看所有设备摘要",
    "  threads N            修改选中设备的 CPU 挖矿线程，0 表示全部",
    "  rename 名称          修改选中设备的网页显示名称",
    "  restart              重启选中设备的 btcpuzzle.service",
    "  clear                清空终端输出",
    "",
    "也可以直接使用设备卡片上的按钮执行相同操作。",
  ].join("\n");
}

function renderTerminalDevices(workers) {
  const select = byId("terminal-device");
  const previous = select.value;
  const devices = new Map();
  for (const worker of workers) {
    if (!devices.has(worker.device_id)) {
      devices.set(worker.device_id, worker.display_name || worker.device_id);
    }
  }
  select.replaceChildren();
  if (devices.size === 0) {
    const option = document.createElement("option");
    option.value = "";
    option.textContent = "暂无设备";
    select.appendChild(option);
    select.disabled = true;
    return;
  }
  select.disabled = false;
  for (const [deviceID, displayName] of devices.entries()) {
    const option = document.createElement("option");
    option.value = deviceID;
    option.textContent = displayName === deviceID ? deviceID : `${displayName} (${deviceID})`;
    select.appendChild(option);
  }
  if ([...devices.keys()].includes(previous)) {
    select.value = previous;
  }
}

function selectedTerminalWorker() {
  const deviceID = byId("terminal-device").value;
  if (!deviceID || !state.dashboard) return null;
  return (state.dashboard.workers || []).find((worker) => worker.device_id === deviceID) || null;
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
  const value = window.prompt(`CPU 挖矿线程数（${hint}）`, current);
  if (value === null) return;
  const parsed = Number(value.trim());
  if (!Number.isInteger(parsed) || parsed < 0 || parsed > 4096 || (total > 0 && parsed > total)) {
    window.alert(total > 0 ? `线程数必须是 0–${total} 的整数。` : "线程数必须是 0–4096 的整数。");
    return;
  }
  await sendDeviceCommand(worker.device_id, "set_threads", String(parsed));
}

async function confirmRestartWorker(worker) {
  const name = workerDisplayName(worker);
  if (!window.confirm(`确认重启 ${name} 的 btcpuzzle.service？\n当前 range 会保存并在重启后继续。`)) {
    return;
  }
  await sendDeviceCommand(worker.device_id, "restart", "");
}

async function sendDeviceCommand(deviceID, action, value = "") {
  try {
    const { response, body } = await request("/api/commands", {
      method: "POST",
      body: JSON.stringify({ device_id: deviceID, action, value: String(value) }),
    });
    if (!response.ok) {
      const message = body?.error || `HTTP ${response.status}`;
      appendTerminalLine(`错误：${message}`, "error");
      return null;
    }
    const command = body?.command;
    if (action === "rename") {
      appendTerminalLine(`✓ ${deviceID} 显示名称已改为「${value}」`, "");
    } else if (command?.status === "done") {
      appendTerminalLine(`✓ 命令 #${command.id} 已完成：${command.result || "ok"}`, "");
    } else {
      appendTerminalLine(`命令 #${command?.id ?? "?"} 已下发，等待设备执行…`, "muted");
    }
    window.setTimeout(refreshDashboard, 1200);
    return body;
  } catch (error) {
    appendTerminalLine(`错误：${error.message || "命令下发失败"}`, "error");
    return null;
  }
}

function statusLabel(status) {
  const map = {
    pending: "等待",
    delivered: "执行中",
    done: "完成",
    failed: "失败",
  };
  return map[status] || status;
}

function actionLabel(action) {
  const map = {
    rename: "重命名",
    set_threads: "改线程",
    restart: "重启",
  };
  return map[action] || action;
}

function deviceDisplayByID(deviceID) {
  if (!state.dashboard) return deviceID;
  const worker = (state.dashboard.workers || []).find((item) => item.device_id === deviceID);
  return worker ? workerDisplayName(worker) : deviceID;
}

function renderCommandHistory(commands) {
  const list = byId("command-history");
  list.replaceChildren();
  for (const command of commands.slice(0, 8)) {
    const item = element("div", "command-history-item");
    item.appendChild(element("span", `command-status ${command.status}`, statusLabel(command.status)));
    const detail = command.value ? `${actionLabel(command.action)} ${command.value}` : actionLabel(command.action);
    const result = command.result ? ` · ${command.result}` : "";
    item.appendChild(element("span", "", `${deviceDisplayByID(command.device_id)} · ${detail}${result}`));
    item.appendChild(element("span", "muted", formatClock(command.completed_at || command.created_at)));
    list.appendChild(item);
  }
}

function workerStatusLine(worker) {
  const runtime = worker.backend === "cpu"
    ? `CPU ${worker.cpu_threads === 0 ? "全部" : worker.cpu_threads}${worker.cpu_total_threads ? `/${worker.cpu_total_threads}` : ""} 线程`
    : (worker.backend || "GPU").toUpperCase();
  const progress = worker.progress_available ? ` · ${Number(worker.progress_percent).toFixed(2)}%` : "";
  const eta = worker.eta_seconds > 0 ? ` · ETA ${formatDuration(worker.eta_seconds)}` : "";
  return `${workerDisplayName(worker)} [${worker.device_id}/${worker.worker_name}] · ${worker.online ? "在线" : "离线"} · ${worker.speed_formatted} · Puzzle ${worker.puzzle} · ${runtime}${progress}${eta}`;
}

function showTerminalStatus(argument) {
  if (!state.dashboard) {
    appendTerminalLine("状态尚未加载。", "error");
    return;
  }
  const workers = state.dashboard.workers || [];
  if (argument.toLowerCase() === "all" || !byId("terminal-device").value) {
    appendTerminalLine(`在线 ${state.dashboard.summary.online} / ${state.dashboard.summary.total_workers} · 总速度 ${state.dashboard.summary.speed_formatted}`, "");
    if (workers.length === 0) {
      appendTerminalLine("还没有设备上报。", "muted");
      return;
    }
    for (const worker of workers) appendTerminalLine(workerStatusLine(worker), "");
    return;
  }
  const selected = selectedTerminalWorker();
  if (!selected) {
    appendTerminalLine("请选择目标设备。", "error");
    return;
  }
  const deviceID = selected.device_id;
  const deviceWorkers = workers.filter((worker) => worker.device_id === deviceID);
  appendTerminalLine(`设备 ${deviceID}，共 ${deviceWorkers.length} 个 worker：`, "muted");
  for (const worker of deviceWorkers) appendTerminalLine(workerStatusLine(worker), "");
}

function handleTerminalCommand(raw) {
  const trimmed = raw.trim();
  if (!trimmed) return;
  appendTerminalLine(`$ ${trimmed}`, "command");
  const match = trimmed.match(/^(\S+)(?:\s+([\s\S]+))?$/);
  const command = (match?.[1] || "").toLowerCase().replace(/^\//, "");
  const argument = (match?.[2] || "").trim();

  switch (command) {
    case "help":
      appendTerminalLine(terminalHelp(), "");
      return;
    case "clear":
      byId("terminal-output").replaceChildren();
      return;
    case "status":
      showTerminalStatus(argument);
      return;
    case "threads":
    case "set_threads":
    case "setthreads": {
      const worker = selectedTerminalWorker();
      if (!worker) {
        appendTerminalLine("没有可用目标设备。", "error");
        return;
      }
      if (!/^\d{1,4}$/.test(argument)) {
        appendTerminalLine("用法：threads N（N 为 0–设备逻辑线程数）", "error");
        return;
      }
      const value = Number(argument);
      if (value < 0 || value > 4096 || (worker.cpu_total_threads > 0 && value > worker.cpu_total_threads)) {
        appendTerminalLine("线程数超出设备逻辑线程范围。", "error");
        return;
      }
      sendDeviceCommand(worker.device_id, "set_threads", String(value));
      return;
    }
    case "rename": {
      const worker = selectedTerminalWorker();
      if (!worker) {
        appendTerminalLine("没有可用目标设备。", "error");
        return;
      }
      if (!argument) {
        appendTerminalLine("用法：rename 新名称", "error");
        return;
      }
      sendDeviceCommand(worker.device_id, "rename", argument);
      return;
    }
    case "restart": {
      const worker = selectedTerminalWorker();
      if (!worker) {
        appendTerminalLine("没有可用目标设备。", "error");
        return;
      }
      sendDeviceCommand(worker.device_id, "restart", "");
      return;
    }
    default:
      appendTerminalLine(`未知命令：${command}。输入 help 查看可用命令。`, "error");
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
byId("refresh-button").addEventListener("click", refreshDashboard);
byId("terminal-form").addEventListener("submit", (event) => {
  event.preventDefault();
  const input = byId("terminal-input");
  const value = input.value;
  input.value = "";
  handleTerminalCommand(value);
  input.focus();
});
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible" && !byId("app-view").hidden) {
    refreshDashboard();
  }
});

initTerminal();
startRefreshTimer();
boot();
