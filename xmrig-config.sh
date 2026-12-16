#!/usr/bin/env bash
# Generates /opt/xmrig/config.json from the root-only xmr.conf and tunes XMRig
# for the detected CPU, memory, hugepage and MSR capabilities.
set -Eeuo pipefail

DATA_DIR="${BTCPUZZLE_HOME:-/opt/btcpuzzle-data}"
POOL_CONF="${BTCPUZZLE_CONFIG:-$DATA_DIR/pool.conf}"
XMR_CONF="${BTCPUZZLE_XMR_CONF:-$DATA_DIR/xmr.conf}"
XMRIG_HOME="${XMRIG_HOME:-/opt/xmrig}"
OUT="${XMRIG_CONFIG:-$XMRIG_HOME/config.json}"
APPLY_SYSTEM=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply-system) APPLY_SYSTEM=1; shift ;;
    *)
      printf 'xmrig-config: unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

die() {
  printf 'xmrig-config: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*" >&2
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

if [[ -z "$threads" ]]; then
  threads="auto"
fi
if [[ "$threads" != "auto" ]]; then
  [[ "$threads" =~ ^[0-9]{1,4}$ ]] && (( 10#$threads <= 4096 )) \
    || die "xmr_threads must be auto, 0, or a number up to 4096"
fi

if [[ -z "$device_id" ]]; then
  device_id="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo rig1)"
fi
device_id="$(printf '%s' "$device_id" | tr '[:upper:]' '[:lower:]' | tr -cd 'A-Za-z0-9._-' | cut -c1-64)"
[[ -n "$device_id" ]] || device_id="rig1"

logical_threads="$(nproc 2>/dev/null | tr -cd '0-9' | cut -c1-4)"
[[ -n "$logical_threads" && "$logical_threads" != "0" ]] || logical_threads=1
logical_threads="$((10#$logical_threads))"

primary_cpus=""
secondary_cpus=""
physical_cores=0
if command -v lscpu >/dev/null 2>&1; then
  topology="$(lscpu -p=CPU,CORE,SOCKET 2>/dev/null | awk -F, '
    !/^#/ && NF >= 3 {
      key = $3 ":" $2
      if (!(key in seen)) {
        seen[key] = 1
        print "P " $1
      } else {
        print "S " $1
      }
    }' || true)"
  primary_cpus="$(printf '%s\n' "$topology" | awk '$1 == "P" { print $2 }' | sort -n | paste -sd ' ' -)"
  secondary_cpus="$(printf '%s\n' "$topology" | awk '$1 == "S" { print $2 }' | sort -n | paste -sd ' ' -)"
  physical_cores="$(printf '%s\n' "$topology" | awk '$1 == "P" { n++ } END { print n + 0 }')"
fi
(( physical_cores > 0 )) || physical_cores="$logical_threads"

thread_mode="fixed"
if [[ "$threads" == "auto" ]]; then
  thread_mode="auto"
  if (( logical_threads <= 2 )); then
    cfg_threads=1
  else
    cfg_threads="$physical_cores"
    headroom_cap="$(( (logical_threads * 3 + 3) / 4 ))"
    (( cfg_threads > headroom_cap )) && cfg_threads="$headroom_cap"
    (( cfg_threads < 1 )) && cfg_threads=1
  fi
elif (( 10#$threads == 0 )); then
  thread_mode="all"
  cfg_threads="$logical_threads"
else
  cfg_threads="$((10#$threads))"
  (( cfg_threads > logical_threads )) && cfg_threads="$logical_threads"
  (( cfg_threads < 1 )) && cfg_threads=1
fi

mem_total_kb="$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null || true)"
mem_available_kb="$(awk '/^MemAvailable:/ { print $2; exit }' /proc/meminfo 2>/dev/null || true)"
[[ "$mem_total_kb" =~ ^[0-9]+$ ]] || mem_total_kb=0
[[ "$mem_available_kb" =~ ^[0-9]+$ ]] || mem_available_kb=0

if (( mem_total_kb >= 6 * 1024 * 1024 )); then
  randomx_mode="fast"
  dataset_mb=2336
else
  randomx_mode="light"
  dataset_mb=256
fi

hugepages_1g_available=0
hp1g_path="/sys/kernel/mm/hugepages/hugepages-1048576kB/nr_hugepages"
if [[ -r "$hp1g_path" ]]; then
  hugepages_1g_available="$(tr -cd '0-9' < "$hp1g_path" 2>/dev/null || echo 0)"
  [[ -n "$hugepages_1g_available" ]] || hugepages_1g_available=0
fi
use_1gb_pages=false
if [[ "$randomx_mode" == "fast" ]] && (( hugepages_1g_available >= 2 && mem_total_kb >= 8 * 1024 * 1024 )); then
  use_1gb_pages=true
fi

msr_available=false
if [[ -r /dev/cpu/0/msr ]] && command -v dd >/dev/null 2>&1; then
  if dd if=/dev/cpu/0/msr bs=1 skip=$((0xc0011020)) count=8 of=/dev/null status=none 2>/dev/null; then
    msr_available=true
  fi
fi

if (( APPLY_SYSTEM == 1 )) && [[ "$msr_available" != "true" ]]; then
  virtualization="$(systemd-detect-virt 2>/dev/null || true)"
  if [[ -z "$virtualization" || "$virtualization" == "none" || "$virtualization" == "unknown" ]]; then
    if command -v modprobe >/dev/null 2>&1 && modprobe msr >/dev/null 2>&1; then
      if dd if=/dev/cpu/0/msr bs=1 skip=$((0xc0011020)) count=8 of=/dev/null status=none 2>/dev/null; then
        msr_available=true
      fi
    fi
  fi
fi

affinity_csv=""
needed="$cfg_threads"
if [[ -n "$primary_cpus" || -n "$secondary_cpus" ]]; then
  for cpu in $primary_cpus $secondary_cpus; do
    (( needed <= 0 )) && break
    if [[ -z "$affinity_csv" ]]; then
      affinity_csv="$cpu"
    else
      affinity_csv="${affinity_csv},${cpu}"
    fi
    needed=$((needed - 1))
  done
fi
[[ "$needed" -eq 0 ]] || affinity_csv=""

hugepages_target=0
current_hugepages=0
if [[ -r /proc/sys/vm/nr_hugepages ]]; then
  current_hugepages="$(tr -cd '0-9' < /proc/sys/vm/nr_hugepages 2>/dev/null || echo 0)"
  [[ -n "$current_hugepages" ]] || current_hugepages=0
fi
hugepages_applied="$current_hugepages"
if (( APPLY_SYSTEM == 1 )) && [[ "$randomx_mode" == "fast" || "$mem_total_kb" -ge 2097152 ]]; then
  hugepages_target="$(( (dataset_mb + cfg_threads * 2 + 128 + 1) / 2 ))"
  if [[ -r /proc/sys/vm/nr_hugepages ]]; then
    required_kb="$(( hugepages_target * 2048 ))"
    if (( hugepages_target > current_hugepages && mem_available_kb > required_kb + 524288 )); then
      if command -v sysctl >/dev/null 2>&1; then
        sysctl -w "vm.nr_hugepages=$hugepages_target" >/dev/null 2>&1 || true
      else
        printf '%s\n' "$hugepages_target" > /proc/sys/vm/nr_hugepages 2>/dev/null || true
      fi
      mkdir -p /etc/sysctl.d
      umask 022
      printf '# Managed by btcpuzzle XMR auto-tuner\nvm.nr_hugepages=%s\n' "$hugepages_target" \
        > /etc/sysctl.d/99-xmrig-hugepages.conf
      chmod 644 /etc/sysctl.d/99-xmrig-hugepages.conf
      hugepages_applied="$(tr -cd '0-9' < /proc/sys/vm/nr_hugepages 2>/dev/null || echo "$hugepages_target")"
    else
      hugepages_applied="$current_hugepages"
    fi
  fi
fi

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
  printf '  "randomx": {"init": -1, "mode": "%s", "1gb-pages": %s, "rdmsr": %s, "wrmsr": %s, "numa": true, "scratchpad_prefetch_mode": 1},\n' \
    "$randomx_mode" "$use_1gb_pages" "$msr_available" "$msr_available"
  printf '  "cpu": {\n'
  printf '    "enabled": true,\n'
  printf '    "huge-pages": true,\n'
  printf '    "huge-pages-jit": false,\n'
  printf '    "hw-aes": null,\n'
  printf '    "priority": null,\n'
  printf '    "memory-pool": false,\n'
  printf '    "yield": true,\n'
  printf '    "asm": true,\n'
  if [[ -n "$affinity_csv" ]]; then
    printf '    "*": [%s]\n' "$affinity_csv"
  else
    printf '    "*": {"intensity": 1, "threads": %d, "affinity": -1}\n' "$cfg_threads"
  fi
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

printf '%s\n' "$cfg_threads" > "$XMRIG_HOME/effective-threads"
chmod 600 "$XMRIG_HOME/effective-threads" 2>/dev/null || true

{
  printf 'threads=%s\n' "$cfg_threads"
  printf 'thread_mode=%s\n' "$thread_mode"
  printf 'physical_cores=%s\n' "$physical_cores"
  printf 'logical_cores=%s\n' "$logical_threads"
  printf 'randomx_mode=%s\n' "$randomx_mode"
  printf 'msr=%s\n' "$msr_available"
  printf 'hugepages_1gb=%s\n' "$use_1gb_pages"
  printf 'hugepages_target=%s\n' "$hugepages_applied"
  printf 'affinity=%s\n' "${affinity_csv:-unbound}"
} > "$XMRIG_HOME/tuning-summary.txt"
chmod 600 "$XMRIG_HOME/tuning-summary.txt" 2>/dev/null || true

if (( APPLY_SYSTEM == 1 )); then
  info "XMR auto-tune: threads=$cfg_threads physical=$physical_cores logical=$logical_threads mode=$randomx_mode msr=$msr_available hugepages=$hugepages_applied affinity=${affinity_csv:-unbound}"
fi
