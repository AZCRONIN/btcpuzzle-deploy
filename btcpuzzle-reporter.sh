#!/usr/bin/env bash
# Reports static device metadata and local range checkpoint progress to a
# btcpuzzle-hub instance. It never sends proof keys or the miner UserToken.
set -uo pipefail

DATA_DIR="${BTCPUZZLE_HOME:-/opt/btcpuzzle-data}"
CONF="$DATA_DIR/pool.conf"
INTERVAL="${BTCPUZZLE_HUB_REPORT_INTERVAL:-60}"
REGISTER_EVERY="${BTCPUZZLE_HUB_REGISTER_EVERY:-5}"
USER_AGENT="btcpuzzle-reporter/1.0"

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

sanitize_version() {
  printf '%s' "$1" | tr -cd 'A-Za-z0-9._-' | sed 's/^[vV]//' | cut -c1-64
}

valid_hex() {
  [[ "$1" =~ ^[0-9A-Fa-f]{1,64}$ ]]
}

valid_digits() {
  [[ "$1" =~ ^[0-9]{1,40}$ ]]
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

send_register() {
  local worker backend threads puzzle version hostname payload
  worker="$(sanitize_id "$(conf_value "$CONF" worker_name)")"
  [[ -n "$worker" ]] || worker="$DEVICE_ID"
  backend="$(sanitize_id "$(conf_value "$CONF" backend)")"
  [[ -n "$backend" ]] || backend="unknown"
  threads="$(sanitize_num "$(conf_value "$CONF" cpu_threads)")"
  [[ -n "$threads" ]] || threads="0"
  puzzle="$(sanitize_num "$(conf_value "$CONF" target_puzzle)")"
  [[ -n "$puzzle" ]] || puzzle="71"
  version="$(sanitize_version "$(tr -d '\r\n' < "$DATA_DIR/current-version" 2>/dev/null || true)")"
  hostname="$(sanitize_id "$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "$DEVICE_ID")")"
  [[ -n "$hostname" ]] || hostname="$DEVICE_ID"
  payload="$(printf '{"device_id":"%s","hostname":"%s","worker_name":"%s","backend":"%s","puzzle":%s,"cpu_threads":%s,"client_version":"%s"}' \
    "$DEVICE_ID" "$hostname" "$worker" "$backend" "$puzzle" "$threads" "$version")"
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

send_progress() {
  local latest="" file json worker puzzle hex range_hex start end done saved payload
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

if [[ ! -f "$CONF" ]]; then
  log "btcpuzzle-hub: $CONF not found; reporter disabled"
  exit 0
fi
if ! read_hub_endpoint; then
  log "btcpuzzle-hub: api_url is not a hub relay URL; reporter disabled"
  exit 0
fi

trap 'exit 0' INT TERM
tick=0
while :; do
  read_hub_endpoint || exit 0
  if (( tick % REGISTER_EVERY == 0 )); then
    send_register || true
  fi
  send_progress || true
  tick=$((tick + 1))
  sleep "$INTERVAL" &
  wait $! || exit 0
done
