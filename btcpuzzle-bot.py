#!/usr/bin/env python3
"""Read-only Telegram status bot for btcpuzzle v2.

Uses only the Python standard library. Reads the bot token, allowed chat id,
puzzle and local worker name from pool.conf. Local speed comes from the
btcpuzzle systemd journal; worker presence and pool speed come from the public
btcpuzzle.info API.
"""

import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path


HOME = Path(os.environ.get("BTCPUZZLE_HOME", "/opt/btcpuzzle-data"))
SERVICE = os.environ.get("BTCPUZZLE_SERVICE", "btcpuzzle.service")
POOL_API = os.environ.get("BTCPUZZLE_POOL_API", "https://btcpuzzle.info/api").rstrip("/")
OFFSET_FILE = HOME / "bot.offset"
USER_AGENT = "btcpuzzle-status-bot/1.0"


def read_conf():
    conf = {}
    path = HOME / "pool.conf"
    try:
        for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            conf[key.strip()] = value.strip()
    except OSError:
        pass
    return conf


def run_cmd(args, timeout=8):
    try:
        proc = subprocess.run(
            args,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout.strip(), proc.stderr.strip()
    except Exception as exc:  # noqa: BLE001
        return 127, "", str(exc)


def fetch_json(url, timeout=12):
    req = urllib.request.Request(
        url,
        headers={"User-Agent": USER_AGENT, "Accept": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.load(resp)


def local_status():
    conf = read_conf()
    _, active_out, _ = run_cmd(["systemctl", "is-active", SERVICE], timeout=5)
    _, pid_out, _ = run_cmd(["systemctl", "show", "-p", "MainPID", "--value", SERVICE], timeout=5)
    _, logs, _ = run_cmd(
        ["journalctl", "-u", SERVICE, "-n", "400", "--no-pager", "-o", "cat"],
        timeout=10,
    )
    status_lines = [line for line in logs.splitlines() if "Status:" in line]
    latest = status_lines[-1] if status_lines else ""
    speed = detail = scanned = uptime = None
    match = re.search(
        r"Status:\s*(.*?)\s*\|\s*(.*?)\s*\|\s*(\d+)\s+ranges scanned\s*\|\s*uptime\s+(.+?)\s*$",
        latest,
    )
    if match:
        speed, detail, scanned, uptime = match.groups()
    return {
        "conf": conf,
        "active": active_out.strip() == "active",
        "state": active_out.strip() or "unknown",
        "pid": pid_out.strip() or "0",
        "speed": speed,
        "detail": detail,
        "scanned": scanned,
        "uptime": uptime,
        "raw_status": latest,
    }


def configured_workers(conf):
    names = []

    def add(value):
        value = (value or "").strip()
        if value and value not in names:
            names.append(value)

    add(conf.get("worker_name", ""))
    for item in re.split(r"[\s,;]+", os.environ.get("BTCPUZZLE_BOT_WORKERS", "")):
        add(item)
    workers_file = HOME / "bot-workers.txt"
    if workers_file.is_file():
        try:
            for item in re.split(r"[\s,;]+", workers_file.read_text(encoding="utf-8", errors="replace")):
                add(item)
        except OSError:
            pass
    return names


def pool_status(conf):
    puzzle = conf.get("target_puzzle", "71") or "71"
    out = {"puzzle": puzzle, "pool_workers": [], "pool_speed": None, "error": None}
    try:
        workers = fetch_json(f"{POOL_API}/puzzle/{puzzle}/workers")
        if isinstance(workers, list):
            out["pool_workers"] = workers
    except Exception as exc:  # noqa: BLE001
        out["error"] = f"workers: {exc}"
    try:
        speed = fetch_json(f"{POOL_API}/puzzle/{puzzle}/speed")
        current = speed.get("currentSpeed") if isinstance(speed, dict) else None
        if isinstance(current, dict):
            out["pool_speed"] = current
    except Exception as exc:  # noqa: BLE001
        out["error"] = (out["error"] + "; " if out["error"] else "") + f"speed: {exc}"
    return out


def build_local_block(info):
    conf = info["conf"]
    lines = [
        "btcpuzzle 状态",
        f"本机服务：{info['state']}（PID {info['pid']}）",
        f"Worker：{conf.get('worker_name', '?')}",
        f"Puzzle：{conf.get('target_puzzle', '?')}  后端：{conf.get('backend', '?')}  线程：{conf.get('cpu_threads', '?')}",
    ]
    if info["speed"]:
        lines.append(f"实时算力：{info['speed']}")
    if info["detail"]:
        lines.append(f"当前任务：{info['detail']}")
    if info["scanned"] is not None:
        lines.append(f"本会话已扫描：{info['scanned']} 个范围")
    if info["uptime"]:
        lines.append(f"运行时长：{info['uptime']}")
    elif not info["active"]:
        lines.append("最近状态：服务未运行")
    else:
        lines.append("最近状态：等待客户端输出（约每 30 秒更新一次）")
    if info["raw_status"] and not info["speed"]:
        lines.append(f"原始状态：{info['raw_status']}")
    return "\n".join(lines)


def build_pool_block(info, pool):
    conf = info["conf"]
    names = configured_workers(conf)
    lines = ["矿池情况（公开 API）"]
    if pool["pool_workers"]:
        by_name = {}
        for entry in pool["pool_workers"]:
            if isinstance(entry, dict):
                by_name[str(entry.get("workerName", "")).lower()] = entry
        for name in names:
            online = name.lower() in by_name
            lines.append(f"  {name}：{'在线' if online else '未出现在矿池活跃列表'}")
    else:
        lines.append("  worker 列表：暂不可用")
    speed = pool["pool_speed"]
    if speed:
        lines.append(
            f"矿池总速度：{speed.get('keysPerSecondFormatted', '?')}；当前活跃 worker：{speed.get('activeWorkerCount', '?')}"
        )
    if pool["error"]:
        lines.append(f"（部分查询失败：{pool['error']}）")
    lines.append("注：矿池 worker 列表以近 30 分钟内有过 ping 为准；本机在线状态以 systemd 为准。")
    return "\n".join(lines)


def build_status(info):
    pool = pool_status(info["conf"])
    return build_local_block(info) + "\n\n" + build_pool_block(info, pool)


def build_hashrate(info):
    pool = pool_status(info["conf"])
    lines = ["算力情况"]
    if info["speed"]:
        lines.append(f"本机实时算力：{info['speed']}")
    else:
        lines.append(f"本机实时算力：暂无（服务 {info['state']}）")
    speed = pool["pool_speed"]
    if speed:
        lines.append(
            f"矿池总速度：{speed.get('keysPerSecondFormatted', '?')}；活跃 worker：{speed.get('activeWorkerCount', '?')}"
        )
    else:
        lines.append("矿池总速度：查询失败")
    return "\n".join(lines)


def build_online(info):
    pool = pool_status(info["conf"])
    lines = ["在线情况"]
    lines.append(f"本机 {info['conf'].get('worker_name', '?')}：{info['state']}（systemd PID {info['pid']}）")
    lines.extend(build_pool_block(info, pool).splitlines()[1:])
    return "\n".join(lines)


HELP_TEXT = """btcpuzzle 状态机器人

可用命令：
/status  - 本机状态、实时算力、任务进度、矿池在线情况
/hashrate  - 本机实时算力与矿池总速度
/online  - 本机服务状态与配置的 worker 在线情况
/help  - 显示本帮助

本机实时算力来自 btcpuzzle.service 的日志；远端 worker 是否在线来自矿池公开 API。"""


class Telegram:
    def __init__(self, token):
        self.token = token
        self.base = f"https://api.telegram.org/bot{token}"

    def sanitize(self, value):
        return str(value).replace(self.token, "[redacted]")

    def call(self, method, payload=None, timeout=40):
        url = f"{self.base}/{method}"
        data = None
        headers = {"User-Agent": USER_AGENT}
        if payload is not None:
            data = json.dumps(payload).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers)
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.load(resp)


def load_offset():
    try:
        return int(OFFSET_FILE.read_text(encoding="ascii").strip())
    except (OSError, ValueError):
        return None


def save_offset(value):
    try:
        OFFSET_FILE.parent.mkdir(parents=True, exist_ok=True)
        tmp = OFFSET_FILE.with_suffix(".tmp")
        tmp.write_text(str(value), encoding="ascii")
        os.replace(tmp, OFFSET_FILE)
    except OSError as exc:
        print(f"offset save failed: {exc}", file=sys.stderr, flush=True)


def handle_command(text, info):
    cmd = (text or "").strip().split()[0].lower() if (text or "").strip() else ""
    cmd = cmd.split("@", 1)[0]
    if cmd in ("/start", "/help"):
        return HELP_TEXT
    if cmd == "/status":
        return build_status(info)
    if cmd in ("/hashrate", "/speed"):
        return build_hashrate(info)
    if cmd in ("/online", "/workers"):
        return build_online(info)
    if cmd:
        return "未知命令。\n\n" + HELP_TEXT
    return None


def run_once():
    info = local_status()
    print(build_status(info))


def run_bot():
    conf = read_conf()
    token = conf.get("telegram_token", "").strip()
    if not token:
        print("telegram_token is missing in pool.conf", file=sys.stderr)
        sys.exit(2)
    allowed = set()
    chat = conf.get("telegram_chat_id", "").strip()
    if chat:
        allowed.add(chat)
    for item in re.split(r"[\s,;]+", os.environ.get("BTCPUZZLE_BOT_CHATS", "")):
        if item.strip():
            allowed.add(item.strip())
    if not allowed:
        print("No allowed chat id: set telegram_chat_id or BTCPUZZLE_BOT_CHATS", file=sys.stderr)
        sys.exit(2)

    tg = Telegram(token)
    offset = load_offset()
    print("btcpuzzle status bot started", flush=True)
    while True:
        params = {"timeout": 25, "allowed_updates": ["message"]}
        if offset is not None:
            params["offset"] = offset
        try:
            data = tg.call("getUpdates", params, timeout=40)
        except Exception as exc:  # noqa: BLE001
            print(f"poll error: {tg.sanitize(exc)}", file=sys.stderr, flush=True)
            time.sleep(5)
            continue
        updates = data.get("result", []) if isinstance(data, dict) else []
        for update in updates:
            update_id = update.get("update_id")
            if isinstance(update_id, int):
                offset = update_id + 1
                save_offset(offset)
            msg = update.get("message") or {}
            chat_obj = msg.get("chat") or {}
            chat_id = str(chat_obj.get("id", ""))
            if chat_id not in allowed:
                continue
            text = msg.get("text") or ""
            info = local_status()
            reply = handle_command(text, info)
            if not reply:
                continue
            try:
                tg.call(
                    "sendMessage",
                    {
                        "chat_id": chat_obj.get("id"),
                        "text": reply,
                        "disable_web_page_preview": True,
                    },
                    timeout=20,
                )
            except Exception as exc:  # noqa: BLE001
                print(f"send error: {tg.sanitize(exc)}", file=sys.stderr, flush=True)


if __name__ == "__main__":
    if "--once" in sys.argv:
        run_once()
    else:
        run_bot()
