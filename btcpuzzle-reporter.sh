#!/usr/bin/env bash
# Reports static device metadata and local range checkpoint progress to a
# btcpuzzle-hub instance. It never sends proof keys or the miner UserToken.
set -uo pipefail

DATA_DIR="${BTCPUZZLE_HOME:-/opt/btcpuzzle-data}"
CONF="$DATA_DIR/pool.conf"
INTERVAL="${BTCPUZZLE_HUB_REPORT_INTERVAL:-60}"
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
  local worker backend threads total_threads cpu_model puzzle version hostname payload
  worker="$(sanitize_id "$(conf_value "$CONF" worker_name)")"
  [[ -n "$worker" ]] || worker="$DEVICE_ID"
  backend="$(sanitize_id "$(conf_value "$CONF" backend)")"
  [[ -n "$backend" ]] || backend="unknown"
  threads="$(sanitize_num "$(conf_value "$CONF" cpu_threads)")"
  [[ -n "$threads" ]] || threads="0"
  total_threads="$(nproc 2>/dev/null | tr -cd '0-9' | cut -c1-4)"
  [[ -n "$total_threads" ]] || total_threads="0"
  cpu_model="$(awk -F: '/^[[:space:]]*model name[[:space:]]*:/ { sub(/^[[:space:]]+/, "", $2); print $2; exit }' /proc/cpuinfo 2>/dev/null | tr -cd 'A-Za-z0-9 ._()+@/-' | cut -c1-120)"
  puzzle="$(sanitize_num "$(conf_value "$CONF" target_puzzle)")"
  [[ -n "$puzzle" ]] || puzzle="71"
  version="$(sanitize_version "$(tr -d '\r\n' < "$DATA_DIR/current-version" 2>/dev/null || true)")"
  hostname="$(sanitize_id "$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "$DEVICE_ID")")"
  [[ -n "$hostname" ]] || hostname="$DEVICE_ID"
  payload="$(printf '{"device_id":"%s","hostname":"%s","worker_name":"%s","backend":"%s","puzzle":%s,"cpu_threads":%s,"cpu_total_threads":%s,"cpu_model":"%s","client_version":"%s"}' \
    "$DEVICE_ID" "$hostname" "$worker" "$backend" "$puzzle" "$threads" "$total_threads" "$cpu_model" "$version")"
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

update_threads_conf() {
  local value="$1" tmp
  tmp="$(mktemp "$DATA_DIR/.pool.conf.XXXXXX")" || return 1
  chmod 600 "$tmp" 2>/dev/null || true
  if ! awk -v n="$value" '
    BEGIN { done = 0 }
    /^[[:space:]]*cpu_threads[[:space:]]*=/ {
      print "cpu_threads=" n
      done = 1
      next
    }
    { print }
    END {
      if (!done) print "cpu_threads=" n
    }
  ' "$CONF" > "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  if ! mv -f -- "$tmp" "$CONF"; then
    rm -f -- "$tmp"
    return 1
  fi
  chmod 600 "$CONF" 2>/dev/null || true
  return 0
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

execute_command_body() {
  local body="$1" id action value last_file last last_status last_result status result
  id="$(json_number_in "$body" id)"
  action="$(json_string_in "$body" action)"
  value="$(json_string_in "$body" value)"
  [[ "$id" =~ ^[0-9]+$ ]] || return 0
  [[ -n "$action" ]] || return 0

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
  case "$action" in
    set_threads)
      if [[ "$value" =~ ^[0-9]{1,4}$ ]] && (( 10#$value <= 4096 )); then
        if update_threads_conf "$((10#$value))"; then
          if systemctl restart btcpuzzle.service >/dev/null 2>&1; then
            if wait_for_client; then
              status="done"
              result="threads updated; client running"
            else
              result="threads updated; client start not confirmed"
            fi
          else
            result="threads updated; restart failed"
          fi
        else
          result="could not update pool.conf"
        fi
      else
        result="invalid thread count"
      fi
      ;;
    restart)
      if systemctl restart btcpuzzle.service >/dev/null 2>&1; then
        if wait_for_client; then
          status="done"
          result="service restarted; client running"
        else
          result="client start not confirmed"
        fi
      else
        result="restart failed"
      fi
      ;;
  esac

  printf '%s|%s|%s\n' "$id" "$status" "$result" > "$last_file" 2>/dev/null || true
  chmod 600 "$last_file" 2>/dev/null || true
  post_command_result "$id" "$status" "$result"
}

poll_commands() {
  local body
  if ! body="$(curl -fsS \
      --connect-timeout 5 \
      --max-time 30 \
      -A "$USER_AGENT" \
      "$AGENT_BASE/commands?wait=20" 2>/dev/null)"; then
    sleep 10
    return 0
  fi
  [[ -n "$body" ]] || return 0
  if grep -q '"command":{' <<<"$body"; then
    execute_command_body "$body"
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

trap 'exit 0' INT TERM
last_register=-300
last_progress=-60
while :; do
  read_hub_endpoint || exit 0
  now="$SECONDS"
  if (( now - last_register >= 300 )); then
    send_register || true
    last_register="$now"
  fi
  if (( now - last_progress >= INTERVAL )); then
    send_progress || true
    last_progress="$now"
  fi
  poll_commands
done
