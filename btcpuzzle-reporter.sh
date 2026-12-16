#!/usr/bin/env bash
# Hub agent for btcpuzzle and XMRig.
# Uploads only device metadata, local miner status and range checkpoints.
set -uo pipefail

DATA_DIR="${BTCPUZZLE_HOME:-/opt/btcpuzzle-data}"
CONF="$DATA_DIR/pool.conf"
XMR_CONF="${BTCPUZZLE_XMR_CONF:-$DATA_DIR/xmr.conf}"
XMRIG_HOME="${XMRIG_HOME:-/opt/xmrig}"
XMRIG_CONFIG="${XMRIG_CONFIG:-$XMRIG_HOME/config.json}"
XMRIG_WRITER="${XMRIG_WRITER:-$XMRIG_HOME/config-writer.sh}"
MODE_FILE="$DATA_DIR/miner-mode"
PROGRESS_INTERVAL="${BTCPUZZLE_HUB_PROGRESS_INTERVAL:-60}"
METRICS_INTERVAL="${BTCPUZZLE_HUB_METRICS_INTERVAL:-5}"
COMMAND_WAIT="${BTCPUZZLE_HUB_COMMAND_WAIT:-5}"
USER_AGENT="btcpuzzle-reporter/2.0"
force_refresh=0
schedule_reporter_restart=0

log() {
  printf '%s\n' "$*" >&2
}

conf_value() {
  local file="$1" key="$2" line
  [[ -f "$file" ]] || return 0
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" -- "$file" | tail -n 1 || true)"
  [[ -n "$line" ]] || return 0
  printf '%s' "${line#*=}" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

sanitize_id() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9._-' | cut -c1-64
}

sanitize_num() {
  printf '%s' "$1" | tr -cd '0-9' | cut -c1-8
}

sanitize_uint() {
  printf '%s' "$1" | tr -cd '0-9' | cut -c1-18
}

sanitize_version() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9._-' | sed 's/^[vV]//' | cut -c1-64
}

sanitize_float() {
  awk -v v="$1" 'BEGIN {
    if (v !~ /^[0-9]+([.][0-9]+)?$/) { print "0"; exit }
    n = v + 0
    if (n < 0) n = 0
    printf "%.2f", n
  }'
}

valid_hex() {
  [[ "$1" =~ ^[0-9A-Fa-f]{1,64}$ ]]
}

valid_digits() {
  [[ "$1" =~ ^[0-9]{1,40}$ ]]
}

normalize_mode() {
  local mode
  mode="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "$mode" in
    xmr|monero) printf 'xmr' ;;
    btcpuzzle|btc|puzzle|"") printf 'btcpuzzle' ;;
    *) return 1 ;;
  esac
}

current_mode() {
  local mode=""
  [[ -f "$MODE_FILE" ]] && mode="$(tr -d '[:space:]' < "$MODE_FILE" 2>/dev/null || true)"
  normalize_mode "$mode" 2>/dev/null || printf 'btcpuzzle'
}

set_mode_file() {
  local mode="$1" tmp
  tmp="$(mktemp "$DATA_DIR/.miner-mode.XXXXXX")" || return 1
  printf '%s\n' "$mode" > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$MODE_FILE" || { rm -f -- "$tmp"; return 1; }
  return 0
}

read_hub_endpoint() {
  local api_url base prefix suffix
  api_url="$(conf_value "$CONF" api_url)"
  [[ -n "$api_url" && "$api_url" == */api ]] || return 1
  base="${api_url%/api}"
  [[ "$base" == https://*/r/* ]] || return 1
  prefix="${base%%/r/*}"
  suffix="${base#*/r/}"
  [[ -n "$prefix" && -n "$suffix" ]] || return 1
  AGENT_BASE="${prefix}/agent/${suffix}"
  if [[ "$suffix" == */d/* ]]; then
    DEVICE_ID="$(sanitize_id "${suffix##*/d/}")"
  else
    DEVICE_ID="$(sanitize_id "$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo rig1)")"
  fi
  [[ -n "$DEVICE_ID" ]] || DEVICE_ID="rig1"
  return 0
}

http_post() {
  local endpoint="$1" payload="$2"
  curl -fsS \
    --connect-timeout 5 \
    --max-time 15 \
    -A "$USER_AGENT" \
    -H 'Content-Type: application/json' \
    --data-binary "$payload" \
    -o /dev/null \
    "$AGENT_BASE/$endpoint" 2>/dev/null
}

xmr_configured() {
  local wallet host port password version
  wallet="$(conf_value "$XMR_CONF" xmr_wallet)"
  host="$(conf_value "$XMR_CONF" xmr_proxy_host)"
  port="$(conf_value "$XMR_CONF" xmr_proxy_port)"
  password="$(conf_value "$XMR_CONF" xmr_proxy_password)"
  version="$(tr -d '[:space:]' < "$XMRIG_HOME/current-version" 2>/dev/null || true)"
  [[ -n "$wallet" && -n "$host" && -n "$port" && -n "$password" \
    && -x "$XMRIG_WRITER" && -f "$XMRIG_CONFIG" \
    && "$version" =~ ^v[0-9][0-9A-Za-z._-]*$ \
    && -x "$XMRIG_HOME/versions/$version/xmrig" ]]
}

thread_count_for_mode() {
  local mode="$1" threads
  if [[ "$mode" == "xmr" ]]; then
    threads="$(conf_value "$XMR_CONF" xmr_threads)"
    if [[ -z "$threads" || "$threads" == "auto" ]]; then
      threads="$(tr -cd '0-9' < "$XMRIG_HOME/effective-threads" 2>/dev/null || true)"
    fi
    [[ -n "$threads" ]] || threads="$(conf_value "$CONF" cpu_threads)"
  else
    threads="$(conf_value "$CONF" cpu_threads)"
  fi
  threads="$(sanitize_num "$threads")"
  [[ -n "$threads" ]] || threads="0"
  printf '%s' "$threads"
}

send_register() {
  local mode worker backend threads total_threads cpu_model puzzle version hostname payload xmr_avail
  mode="$(current_mode)"
  worker="$(sanitize_id "$(conf_value "$CONF" worker_name)")"
  [[ -n "$worker" ]] || worker="$DEVICE_ID"
  backend="$(sanitize_id "$(conf_value "$CONF" backend)")"
  [[ -n "$backend" ]] || backend="cpu"
  if [[ "$mode" == "xmr" ]]; then
    backend="cpu"
  fi
  threads="$(thread_count_for_mode "$mode")"
  total_threads="$(nproc 2>/dev/null | tr -cd '0-9' | cut -c1-4)"
  [[ -n "$total_threads" ]] || total_threads="0"
  cpu_model="$(awk -F: '/^[[:space:]]*model name[[:space:]]*:/ { sub(/^[[:space:]]+/, "", $2); print $2; exit }' /proc/cpuinfo 2>/dev/null | tr -cd 'A-Za-z0-9 ._()+@/-' | cut -c1-120)"
  puzzle="$(sanitize_num "$(conf_value "$CONF" target_puzzle)")"
  [[ -n "$puzzle" ]] || puzzle="71"
  if [[ "$mode" == "xmr" ]]; then
    version="$(sanitize_version "$(tr -d '\r\n' < "$XMRIG_HOME/current-version" 2>/dev/null || true)")"
  else
    version="$(sanitize_version "$(tr -d '\r\n' < "$DATA_DIR/current-version" 2>/dev/null || true)")"
  fi
  hostname="$(sanitize_id "$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "$DEVICE_ID")")"
  [[ -n "$hostname" ]] || hostname="$DEVICE_ID"
  xmr_avail=false
  xmr_configured && xmr_avail=true
  payload="$(printf '{"device_id":"%s","hostname":"%s","worker_name":"%s","backend":"%s","miner_mode":"%s","xmr_available":%s,"puzzle":%s,"cpu_threads":%s,"cpu_total_threads":%s,"cpu_model":"%s","client_version":"%s"}' \
    "$DEVICE_ID" "$hostname" "$worker" "$backend" "$mode" "$xmr_avail" "$puzzle" "$threads" "$total_threads" "$cpu_model" "$version")"
  if ! http_post "register" "$payload"; then
    log "btcpuzzle-hub: register failed; will retry"
    return 1
  fi
  return 0
}

json_string() {
  local key="$1"
  printf '%s' "$json" | sed -n "s/.*\"${key}\":\"\([^\"]*\)\".*/\1/p" | head -n 1
}

json_number() {
  local key="$1"
  printf '%s' "$json" | sed -n "s/.*\"${key}\":\([0-9][0-9]*\).*/\1/p" | head -n 1
}

json_string_in() {
  local text="$1" key="$2"
  printf '%s' "$text" | sed -n "s/.*\"${key}\":\"\([^\"]*\)\".*/\1/p" | head -n 1
}

json_number_in() {
  local text="$1" key="$2"
  printf '%s' "$text" | sed -n "s/.*\"${key}\":\([0-9][0-9]*\).*/\1/p" | head -n 1
}

XMR_HASH=0
XMR_HASH_1M=0
XMR_HASH_15M=0
XMR_SHARES_GOOD=0
XMR_SHARES_TOTAL=0
XMR_UPTIME=0
XMR_HP_ALLOC=0
XMR_HP_TOTAL=0
XMR_CONNECTED=0

parse_xmr_summary() {
  local token port body hash_obj total_arr vals hp_obj first_uptime
  token="$(conf_value "$XMR_CONF" xmr_api_token)"
  port="$(conf_value "$XMR_CONF" xmr_api_port)"
  [[ -n "$token" && "$port" =~ ^[0-9]{1,5}$ ]] || return 1
  body="$(curl -fsS --connect-timeout 2 --max-time 4 \
    -H "Authorization: Bearer $token" \
    "http://127.0.0.1:${port}/2/summary" 2>/dev/null)" || return 1
  [[ -n "$body" ]] || return 1
  body="$(printf '%s' "$body" | tr -d '[:space:]')"

  XMR_HASH=0
  XMR_HASH_1M=0
  XMR_HASH_15M=0
  XMR_SHARES_GOOD=0
  XMR_SHARES_TOTAL=0
  XMR_UPTIME=0
  XMR_HP_ALLOC=0
  XMR_HP_TOTAL=0
  XMR_CONNECTED=0

  hash_obj="$(printf '%s' "$body" | grep -o '"hashrate":{[^}]*}' | head -n 1 || true)"
  total_arr="$(printf '%s' "$hash_obj" | grep -o '"total":\[[^]]*\]' | head -n 1 || true)"
  if [[ -n "$total_arr" ]]; then
    vals="$(printf '%s' "$total_arr" | sed -E 's/.*\[([^,]+),([^,]+),([^]]+)\].*/\1 \2 \3/')"
    set -- $vals
    XMR_HASH="$(sanitize_float "${1:-0}")"
    XMR_HASH_1M="$(sanitize_float "${2:-0}")"
    XMR_HASH_15M="$(sanitize_float "${3:-0}")"
  fi

  XMR_SHARES_GOOD="$(sanitize_uint "$(json_number_in "$body" shares_good)")"
  XMR_SHARES_TOTAL="$(sanitize_uint "$(json_number_in "$body" shares_total)")"
  [[ -n "$XMR_SHARES_GOOD" ]] || XMR_SHARES_GOOD=0
  [[ -n "$XMR_SHARES_TOTAL" ]] || XMR_SHARES_TOTAL=0

  first_uptime="$(printf '%s' "$body" | grep -o '"uptime":[0-9][0-9]*' | head -n 1 | cut -d: -f2 || true)"
  XMR_UPTIME="$(sanitize_uint "$first_uptime")"
  [[ -n "$XMR_UPTIME" ]] || XMR_UPTIME=0

  hp_obj="$(printf '%s' "$body" | grep -o '"hugepages":\[[0-9][0-9]*,[0-9][0-9]*\]' | head -n 1 || true)"
  if [[ -n "$hp_obj" ]]; then
    XMR_HP_ALLOC="$(printf '%s' "$hp_obj" | sed -E 's/.*\[([0-9]+),([0-9]+)\].*/\1/')"
    XMR_HP_TOTAL="$(printf '%s' "$hp_obj" | sed -E 's/.*\[([0-9]+),([0-9]+)\].*/\2/')"
  fi

  if printf '%s' "$body" | grep -Eq '"connection":\{[^}]*"pool":"[^"]+'; then
    XMR_CONNECTED=1
  fi
  return 0
}

btcpuzzle_service_active() {
  if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet btcpuzzle.service 2>/dev/null && return 0
  fi
  command -v pgrep >/dev/null 2>&1 && pgrep -x btcpuzzle >/dev/null 2>&1
}

send_metrics() {
  local mode backend worker threads total_threads puzzle xmr_avail service_active connected_json payload
  mode="$(current_mode)"
  worker="$(sanitize_id "$(conf_value "$CONF" worker_name)")"
  [[ -n "$worker" ]] || worker="$DEVICE_ID"
  backend="$(sanitize_id "$(conf_value "$CONF" backend)")"
  [[ -n "$backend" ]] || backend="cpu"
  if [[ "$mode" == "xmr" ]]; then
    backend="cpu"
  fi
  threads="$(thread_count_for_mode "$mode")"
  total_threads="$(nproc 2>/dev/null | tr -cd '0-9' | cut -c1-4)"
  [[ -n "$total_threads" ]] || total_threads="0"
  puzzle="$(sanitize_num "$(conf_value "$CONF" target_puzzle)")"
  [[ -n "$puzzle" ]] || puzzle="71"
  xmr_avail=false
  xmr_configured && xmr_avail=true

  if [[ "$mode" == "xmr" ]]; then
    if parse_xmr_summary; then
      service_active=true
    else
      service_active=false
      XMR_HASH=0
      XMR_HASH_1M=0
      XMR_HASH_15M=0
      XMR_SHARES_GOOD=0
      XMR_SHARES_TOTAL=0
      XMR_UPTIME=0
      XMR_HP_ALLOC=0
      XMR_HP_TOTAL=0
      XMR_CONNECTED=0
    fi
    connected_json=false
    [[ "$XMR_CONNECTED" == "1" ]] && connected_json=true
    payload="$(printf '{"device_id":"%s","worker_name":"%s","backend":"cpu","miner_mode":"xmr","xmr_available":%s,"service_active":%s,"puzzle":%s,"cpu_threads":%s,"xmr_hashrate":%s,"xmr_hashrate_1m":%s,"xmr_hashrate_15m":%s,"xmr_shares_good":%s,"xmr_shares_total":%s,"xmr_uptime":%s,"xmr_hugepages_allocated":%s,"xmr_hugepages_total":%s,"xmr_connected":%s}' \
      "$DEVICE_ID" "$worker" "$xmr_avail" "$service_active" "$puzzle" "$threads" \
      "$XMR_HASH" "$XMR_HASH_1M" "$XMR_HASH_15M" \
      "$XMR_SHARES_GOOD" "$XMR_SHARES_TOTAL" "$XMR_UPTIME" \
      "$XMR_HP_ALLOC" "$XMR_HP_TOTAL" "$connected_json")"
  else
    if btcpuzzle_service_active; then
      service_active=true
    else
      service_active=false
    fi
    payload="$(printf '{"device_id":"%s","worker_name":"%s","backend":"%s","miner_mode":"btcpuzzle","xmr_available":%s,"service_active":%s,"puzzle":%s,"cpu_threads":%s,"xmr_hashrate":0,"xmr_hashrate_1m":0,"xmr_hashrate_15m":0,"xmr_shares_good":0,"xmr_shares_total":0,"xmr_uptime":0,"xmr_hugepages_allocated":0,"xmr_hugepages_total":0,"xmr_connected":false}' \
      "$DEVICE_ID" "$worker" "$backend" "$xmr_avail" "$service_active" "$puzzle" "$threads")"
  fi
  if ! http_post "metrics" "$payload"; then
    log "btcpuzzle-hub: metrics report failed; will retry"
    return 1
  fi
  return 0
}

send_progress() {
  local latest="" file json worker puzzle hex range_hex start end done saved payload
  [[ "$(current_mode)" == "btcpuzzle" ]] || return 0
  for file in "$DATA_DIR"/ranges/*.checkpoint; do
    [[ -f "$file" ]] || continue
    if [[ -z "$latest" || "$file" -nt "$latest" ]]; then
      latest="$file"
    fi
  done
  [[ -n "$latest" ]] || return 0
  json="$(cat -- "$latest" 2>/dev/null || true)"
  [[ -n "$json" ]] || return 0

  worker="$(sanitize_id "$(json_string worker)")"
  puzzle="$(sanitize_num "$(json_number puzzleCode)")"
  range_hex="$(json_string hex)"
  start="$(json_string workloadStart)"
  end="$(json_string workloadEnd)"
  done="$(json_string done)"
  saved="$(json_number savedAt)"

  [[ -n "$worker" && -n "$puzzle" ]] || return 0
  valid_hex "$range_hex" || return 0
  valid_hex "$start" || return 0
  valid_hex "$end" || return 0
  valid_digits "$done" || return 0
  valid_digits "$saved" || return 0

  payload="$(printf '{"device_id":"%s","worker_name":"%s","puzzle":%s,"range_hex":"%s","workload_start":"%s","workload_end":"%s","done":"%s","saved_at":%s}' \
    "$DEVICE_ID" "$worker" "$puzzle" "$range_hex" "$start" "$end" "$done" "$saved")"
  if ! http_post "progress" "$payload"; then
    log "btcpuzzle-hub: progress report failed; will retry"
    return 1
  fi
  return 0
}

post_command_result() {
  local id="$1" status="$2" result="$3"
  local payload
  payload="$(printf '{"status":"%s","result":"%s"}' "$status" "$result")"
  curl -fsS \
    --connect-timeout 5 \
    --max-time 15 \
    -A "$USER_AGENT" \
    -H 'Content-Type: application/json' \
    --data-binary "$payload" \
    -o /dev/null \
    "$AGENT_BASE/commands/$id/result" 2>/dev/null || true
}

update_conf_key() {
  local file="$1" key="$2" value="$3" tmp
  tmp="$(mktemp "$DATA_DIR/.pool.conf.XXXXXX")" || return 1
  chmod 600 "$tmp" 2>/dev/null || true
  if ! awk -v k="$key" -v v="$value" '
    BEGIN { done = 0 }
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
      print k "=" v
      done = 1
      next
    }
    { print }
    END {
      if (!done) print k "=" v
    }
  ' "$file" > "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! mv -f -- "$tmp" "$file"; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod 600 "$file" 2>/dev/null || true
  return 0
}

write_xmrig_config() {
  local mode="${1:-}"
  [[ -x "$XMRIG_WRITER" ]] || return 1
  if [[ "$mode" == "--apply-system" ]]; then
    BTCPUZZLE_HOME="$DATA_DIR" BTCPUZZLE_XMR_CONF="$XMR_CONF" XMRIG_HOME="$XMRIG_HOME" "$XMRIG_WRITER" --apply-system
  else
    BTCPUZZLE_HOME="$DATA_DIR" BTCPUZZLE_XMR_CONF="$XMR_CONF" XMRIG_HOME="$XMRIG_HOME" "$XMRIG_WRITER"
  fi
}

wait_for_client() {
  local i
  if command -v pgrep >/dev/null 2>&1; then
    for i in $(seq 1 22); do
      if pgrep -x btcpuzzle >/dev/null 2>&1; then
        return 0
      fi
      sleep 2
    done
    return 1
  fi
  sleep 3
  systemctl is-active --quiet btcpuzzle.service
}

wait_for_xmrig() {
  local token port i
  token="$(conf_value "$XMR_CONF" xmr_api_token)"
  port="$(conf_value "$XMR_CONF" xmr_api_port)"
  [[ -n "$token" && "$port" =~ ^[0-9]{1,5}$ ]] || return 1
  for i in $(seq 1 45); do
    if curl -fsS --connect-timeout 2 --max-time 3 \
        -H "Authorization: Bearer $token" \
        "http://127.0.0.1:${port}/2/summary" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

switch_miner() {
  local target="$1" result status
  status="failed"
  if [[ "$target" == "xmr" ]]; then
    if ! xmr_configured; then
      result="XMRig config is not available on this device"
    elif ! write_xmrig_config; then
      result="could not generate XMRig config"
    else
      systemctl stop btcpuzzle.service >/dev/null 2>&1 || true
      systemctl disable btcpuzzle.service >/dev/null 2>&1 || true
      systemctl enable xmrig.service >/dev/null 2>&1 || true
      if systemctl restart xmrig.service >/dev/null 2>&1 && wait_for_xmrig; then
        set_mode_file xmr
        status="done"
        result="switched to XMR; xmrig is running"
      else
        systemctl stop xmrig.service >/dev/null 2>&1 || true
        systemctl disable xmrig.service >/dev/null 2>&1 || true
        systemctl enable btcpuzzle.service >/dev/null 2>&1 || true
        systemctl restart btcpuzzle.service >/dev/null 2>&1 || true
        set_mode_file btcpuzzle
        result="xmrig start not confirmed; restored btcpuzzle"
      fi
    fi
  else
    systemctl stop xmrig.service >/dev/null 2>&1 || true
    systemctl disable xmrig.service >/dev/null 2>&1 || true
    systemctl enable btcpuzzle.service >/dev/null 2>&1 || true
    if systemctl restart btcpuzzle.service >/dev/null 2>&1 && wait_for_client; then
      set_mode_file btcpuzzle
      status="done"
      result="switched to btcpuzzle; client is running"
    else
      result="btcpuzzle start not confirmed"
    fi
  fi
  force_refresh=1
  printf '%s|%s|%s\n' "$CURRENT_COMMAND_ID" "$status" "$result"
}

execute_command_body() {
  local body="$1" id action value last_file last last_status last_result status result mode
  id="$(json_number_in "$body" id)"
  action="$(json_string_in "$body" action)"
  value="$(json_string_in "$body" value)"
  [[ "$id" =~ ^[0-9]+$ ]] || return 0
  [[ -n "$action" ]] || return 0
  CURRENT_COMMAND_ID="$id"

  last_file="$DATA_DIR/hub-agent-last-command"
  last="$(cat -- "$last_file" 2>/dev/null || true)"
  if [[ "$last" == "$id|"* ]]; then
    last_status="${last#*|}"
    last_status="${last_status%%|*}"
    last_result="${last#*|*|}"
    post_command_result "$id" "$last_status" "$last_result"
    return 0
  fi

  status="failed"
  result="unsupported action"
  mode="$(current_mode)"
  case "$action" in
    switch_miner)
      local target
      if target="$(normalize_mode "$value")"; then
        local switched
        switched="$(switch_miner "$target")"
        status="${switched#*|}"
        status="${status%%|*}"
        result="${switched#*|*|}"
      else
        result="invalid miner mode"
      fi
      ;;
    update_agent)
      local update_tmp="" update_repo="" update_out="" update_ver="" fetched=0
      update_tmp="$(mktemp -d /tmp/btcpuzzle-agent-update.XXXXXX 2>/dev/null || true)"
      if [[ -n "$update_tmp" ]]; then
        update_repo="$update_tmp/repo"
        if command -v git >/dev/null 2>&1; then
          if command -v timeout >/dev/null 2>&1; then
            if timeout 90 git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git "$update_repo" >/dev/null 2>&1; then
              fetched=1
            fi
          elif git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git "$update_repo" >/dev/null 2>&1; then
            fetched=1
          fi
        else
          mkdir -p "$update_repo"
          if curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
              https://github.com/AZCRONIN/btcpuzzle-deploy/archive/refs/heads/main.tar.gz \
              | tar -xz --strip-components=1 -C "$update_repo" 2>/dev/null; then
            fetched=1
          fi
        fi
      fi
      if [[ "$fetched" -eq 1 ]]; then
        if update_out="$(BTCPUZZLE_UPDATE_FROM_AGENT=1 "$update_repo/update-agent.sh" 2>&1)"; then
          update_ver="$(printf '%s\n' "$update_out" | sed -n 's/^agent-version=//p' | tail -n 1)"
          status="done"
          if [[ "$update_ver" =~ ^[A-Za-z0-9._-]{1,64}$ ]]; then
            result="agent updated to $update_ver; reporter reload scheduled"
          else
            result="agent updated; reporter reload scheduled"
          fi
          schedule_reporter_restart=1
        else
          result="agent update script failed"
        fi
      else
        result="could not download latest agent"
      fi
      if [[ -n "$update_tmp" && "$update_tmp" == /tmp/btcpuzzle-agent-update.* ]]; then
        rm -rf -- "$update_tmp" 2>/dev/null || true
      fi
      ;;
    stop_miner)
      local service
      if [[ "$mode" == "xmr" ]]; then
        service="xmrig.service"
      else
        service="btcpuzzle.service"
      fi
      systemctl disable --now "$service" >/dev/null 2>&1 || systemctl stop "$service" >/dev/null 2>&1 || true
      if systemctl is-active --quiet "$service" 2>/dev/null; then
        result="could not stop $service"
      else
        status="done"
        result="miner paused; mode kept as $mode"
      fi
      ;;
    start_miner)
      if [[ "$mode" == "xmr" ]]; then
        if ! xmr_configured || ! write_xmrig_config; then
          result="XMRig config is not available on this device"
        else
          systemctl enable xmrig.service >/dev/null 2>&1 || true
          if systemctl restart xmrig.service >/dev/null 2>&1 && wait_for_xmrig; then
            status="done"
            result="XMRig resumed; miner running"
          else
            result="XMRig start not confirmed"
          fi
        fi
      else
        systemctl enable btcpuzzle.service >/dev/null 2>&1 || true
        if systemctl restart btcpuzzle.service >/dev/null 2>&1 && wait_for_client; then
          status="done"
          result="btcpuzzle resumed; client running"
        else
          result="btcpuzzle start not confirmed"
        fi
      fi
      ;;
    set_threads)
      local threads total_threads
      threads="$(sanitize_num "$value")"
      total_threads="$(nproc 2>/dev/null | tr -cd '0-9' | cut -c1-4)"
      [[ -n "$total_threads" ]] || total_threads="4096"
      if [[ "$mode" == "xmr" && "$value" == "auto" ]]; then
        if update_conf_key "$XMR_CONF" xmr_threads auto && write_xmrig_config --apply-system; then
          if systemctl restart xmrig.service >/dev/null 2>&1 && wait_for_xmrig; then
            status="done"
            result="XMRig auto-tuned; miner running"
          else
            result="auto-tune updated; XMRig start not confirmed"
          fi
        else
          result="could not update XMRig auto-tune config"
        fi
      elif [[ "$value" =~ ^[0-9]{1,4}$ ]] && (( 10#$value <= 4096 && 10#$value <= total_threads )); then
        threads="$((10#$value))"
        if [[ "$mode" == "xmr" ]]; then
          if update_conf_key "$XMR_CONF" xmr_threads "$threads" && write_xmrig_config; then
            if systemctl restart xmrig.service >/dev/null 2>&1 && wait_for_xmrig; then
              status="done"
              result="XMRig threads updated; miner running"
            else
              result="threads updated; XMRig start not confirmed"
            fi
          else
            result="could not update XMRig config"
          fi
        else
          if update_conf_key "$CONF" cpu_threads "$threads"; then
            if systemctl restart btcpuzzle.service >/dev/null 2>&1 && wait_for_client; then
              status="done"
              result="btcpuzzle threads updated; client running"
            else
              result="threads updated; client start not confirmed"
            fi
          else
            result="could not update pool.conf"
          fi
        fi
      else
        result="invalid thread count"
      fi
      ;;
    restart)
      if [[ "$mode" == "xmr" ]]; then
        if systemctl restart xmrig.service >/dev/null 2>&1 && wait_for_xmrig; then
          status="done"
          result="xmrig restarted; miner running"
        else
          result="XMRig restart not confirmed"
        fi
      else
        if systemctl restart btcpuzzle.service >/dev/null 2>&1 && wait_for_client; then
          status="done"
          result="service restarted; client running"
        else
          result="client start not confirmed"
        fi
      fi
      ;;
  esac

  printf '%s|%s|%s\n' "$id" "$status" "$result" > "$last_file" 2>/dev/null || true
  chmod 600 "$last_file" 2>/dev/null || true
  post_command_result "$id" "$status" "$result"
  force_refresh=1
}

poll_commands() {
  local body wait_seconds="$COMMAND_WAIT"
  [[ "$wait_seconds" =~ ^[0-9]+$ ]] || wait_seconds=5
  (( wait_seconds >= 1 )) || wait_seconds=1
  (( wait_seconds <= 20 )) || wait_seconds=20
  if ! body="$(curl -fsS \
      --connect-timeout 5 \
      --max-time $(( wait_seconds + 10 )) \
      -A "$USER_AGENT" \
      "$AGENT_BASE/commands?wait=$wait_seconds" 2>/dev/null)"; then
    sleep 2
    return 0
  fi
  [[ -n "$body" ]] || return 0
  if grep -q '"command":{' <<<"$body"; then
    execute_command_body "$body"
    if [[ "$schedule_reporter_restart" == "1" ]]; then
      schedule_reporter_restart=0
      if command -v systemd-run >/dev/null 2>&1; then
        systemd-run --quiet --collect --on-active=2s \
          /bin/systemctl restart btcpuzzle-reporter.service >/dev/null 2>&1 || true
      fi
    fi
  fi
}

if [[ ! -f "$CONF" ]]; then
  log "btcpuzzle-hub: $CONF not found; reporter disabled"
  exit 0
fi
if ! read_hub_endpoint; then
  log "btcpuzzle-hub: api_url is not a hub relay URL; reporter disabled"
  exit 0
fi
if [[ ! -f "$MODE_FILE" ]]; then
  set_mode_file "$(current_mode)" || true
fi

trap 'exit 0' INT TERM
last_register=-300
last_progress=-60
last_metrics=-60
[[ "$PROGRESS_INTERVAL" =~ ^[0-9]+$ ]] && (( 10#$PROGRESS_INTERVAL >= 5 )) || PROGRESS_INTERVAL=60
[[ "$METRICS_INTERVAL" =~ ^[0-9]+$ ]] && (( 10#$METRICS_INTERVAL >= 1 )) || METRICS_INTERVAL=5
PROGRESS_INTERVAL="$((10#$PROGRESS_INTERVAL))"
METRICS_INTERVAL="$((10#$METRICS_INTERVAL))"
while :; do
  read_hub_endpoint || exit 0
  now="$SECONDS"
  loop_mode="$(current_mode)"
  if (( force_refresh == 1 || now - last_register >= 60 )); then
    send_register || true
    last_register="$now"
  fi
  if (( force_refresh == 1 || now - last_metrics >= METRICS_INTERVAL )); then
    send_metrics || true
    last_metrics="$now"
  fi
  if [[ "$loop_mode" != "xmr" ]] && (( force_refresh == 1 || now - last_progress >= PROGRESS_INTERVAL )); then
    send_progress || true
    last_progress="$now"
  fi
  force_refresh=0
  poll_commands
done
