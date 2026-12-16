#!/usr/bin/env bash
# Generates /opt/xmrig/config.json from the root-only pool.conf.
# Secrets stay on the miner; nothing is printed or uploaded.
set -Eeuo pipefail

DATA_DIR="${BTCPUZZLE_HOME:-/opt/btcpuzzle-data}"
POOL_CONF="${BTCPUZZLE_CONFIG:-$DATA_DIR/pool.conf}"
XMR_CONF="${BTCPUZZLE_XMR_CONF:-$DATA_DIR/xmr.conf}"
XMRIG_HOME="${XMRIG_HOME:-/opt/xmrig}"
OUT="${XMRIG_CONFIG:-$XMRIG_HOME/config.json}"

die() {
  printf 'xmrig-config: %s\n' "$*" >&2
  exit 1
}

conf_value() {
  local file="$1" key="$2" line
  [[ -f "$file" ]] || return 0
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" -- "$file" | tail -n 1 || true)"
  [[ -n "$line" ]] || return 0
  printf '%s' "${line#*=}" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

[[ -f "$XMR_CONF" ]] || die "missing $XMR_CONF"

wallet="$(conf_value "$XMR_CONF" xmr_wallet)"
proxy_host="$(conf_value "$XMR_CONF" xmr_proxy_host)"
proxy_port="$(conf_value "$XMR_CONF" xmr_proxy_port)"
proxy_password="$(conf_value "$XMR_CONF" xmr_proxy_password)"
api_token="$(conf_value "$XMR_CONF" xmr_api_token)"
api_port="$(conf_value "$XMR_CONF" xmr_api_port)"
threads="$(conf_value "$XMR_CONF" xmr_threads)"
api_url="$(conf_value "$POOL_CONF" api_url)"
device_id=""
if [[ "$api_url" == */d/*/api* ]]; then
  api_base="${api_url%/api}"
  device_id="${api_base##*/d/}"
fi
if [[ -z "$device_id" || "$device_id" == */* ]]; then
  device_id="$(conf_value "$POOL_CONF" worker_name)"
fi

[[ "$wallet" =~ ^[1-9A-HJ-NP-Za-km-z]{90,110}$ ]] || die "xmr_wallet is missing or invalid"
[[ "$proxy_host" =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "xmr_proxy_host is missing or invalid"
[[ "$proxy_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$proxy_port >= 1 && 10#$proxy_port <= 65535 )) \
  || die "xmr_proxy_port is missing or invalid"
[[ "$proxy_password" =~ ^[A-Za-z0-9._~-]{16,128}$ ]] || die "xmr_proxy_password is missing or invalid"
[[ "$api_token" =~ ^[A-Za-z0-9_-]{16,128}$ ]] || die "xmr_api_token is missing or invalid"
[[ "$api_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$api_port >= 1024 && 10#$api_port <= 65535 )) \
  || die "xmr_api_port is missing or invalid"
[[ "$threads" =~ ^[0-9]{1,4}$ ]] && (( 10#$threads <= 4096 )) \
  || die "xmr_threads is missing or invalid"

if [[ -z "$device_id" ]]; then
  device_id="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo rig1)"
fi
device_id="$(printf '%s' "$device_id" | tr '[:upper:]' '[:lower:]' | tr -cd 'A-Za-z0-9._-' | cut -c1-64)"
[[ -n "$device_id" ]] || device_id="rig1"

total_threads="$(nproc 2>/dev/null | tr -cd '0-9' | cut -c1-4)"
[[ -n "$total_threads" && "$total_threads" != "0" ]] || total_threads="1"
cfg_threads="$((10#$threads))"
if (( cfg_threads == 0 || cfg_threads > total_threads )); then
  cfg_threads="$total_threads"
fi
(( cfg_threads >= 1 )) || cfg_threads=1

mkdir -p -- "$XMRIG_HOME"
chmod 700 "$XMRIG_HOME" 2>/dev/null || true
tmp="$(mktemp "$XMRIG_HOME/.config.json.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
umask 077

{
  printf '{\n'
  printf '  "api": {"id": null, "worker-id": "%s"},\n' "$device_id"
  printf '  "http": {"enabled": true, "host": "127.0.0.1", "port": %d, "access-token": "%s", "restricted": true},\n' \
    "$((10#$api_port))" "$api_token"
  printf '  "autosave": false,\n'
  printf '  "background": false,\n'
  printf '  "colors": false,\n'
  printf '  "title": false,\n'
  printf '  "randomx": {"init": -1, "mode": "auto", "1gb-pages": false, "rdmsr": true, "wrmsr": true, "numa": true},\n'
  printf '  "cpu": {\n'
  printf '    "enabled": true,\n'
  printf '    "huge-pages": true,\n'
  printf '    "huge-pages-jit": false,\n'
  printf '    "hw-aes": null,\n'
  printf '    "priority": null,\n'
  printf '    "memory-pool": false,\n'
  printf '    "yield": true,\n'
  printf '    "asm": true,\n'
  printf '    "*": {"intensity": 1, "threads": %d, "affinity": -1}\n' "$cfg_threads"
  printf '  },\n'
  printf '  "opencl": {"enabled": false},\n'
  printf '  "cuda": {"enabled": false},\n'
  printf '  "donate-level": 0,\n'
  printf '  "pools": [\n'
  printf '    {\n'
  printf '      "algo": "rx/0",\n'
  printf '      "coin": "monero",\n'
  printf '      "url": "%s:%d",\n' "$proxy_host" "$((10#$proxy_port))"
  printf '      "user": "%s",\n' "$wallet"
  printf '      "pass": "%s",\n' "$proxy_password"
  printf '      "rig-id": "%s",\n' "$device_id"
  printf '      "nicehash": false,\n'
  printf '      "keepalive": true,\n'
  printf '      "enabled": true,\n'
  printf '      "tls": true,\n'
  printf '      "sni": true,\n'
  printf '      "tls-fingerprint": null,\n'
  printf '      "daemon": false,\n'
  printf '      "socks5": null,\n'
  printf '      "self-select": null,\n'
  printf '      "submit-to-origin": false\n'
  printf '    }\n'
  printf '  ],\n'
  printf '  "print-time": 15,\n'
  printf '  "health-print-time": 60,\n'
  printf '  "retries": 5,\n'
  printf '  "retry-pause": 5,\n'
  printf '  "syslog": false,\n'
  printf '  "tls": {"enabled": false},\n'
  printf '  "user-agent": "xmrig-hub/%s",\n' "$device_id"
  printf '  "verbose": 0,\n'
  printf '  "watch": true,\n'
  printf '  "pause-on-battery": false,\n'
  printf '  "pause-on-active": false\n'
  printf '}\n'
} > "$tmp"

chmod 600 "$tmp"
mv -f -- "$tmp" "$OUT"
trap - EXIT
chmod 600 "$OUT" 2>/dev/null || true
