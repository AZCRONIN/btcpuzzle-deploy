#!/usr/bin/env bash
set -Eeuo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
INSTALL_DIR="/opt/btcpuzzle-launcher"
DATA_DIR="/opt/btcpuzzle-data"
XMRIG_DIR="/opt/xmrig"
BOT_SCRIPT="btcpuzzle-bot.py"
WITH_BOT=0
RECONFIGURE=0
NONINTERACTIVE=0
DETECT_ONLY=0
PRESET_FILE=""
THREADS_OVERRIDE="${BTCPUZZLE_THREADS:-}"
XMR_THREADS_OVERRIDE="${BTCPUZZLE_XMR_THREADS:-}"
ORIG_ARGS=("$@")

usage() {
  cat <<'EOF'
Usage: sudo ./install-debian.sh [options]

One-click Debian/Ubuntu installer for btcpuzzle v2:
  - detects GPU adapters and asks whether to use CPU or GPU (interactive mode)
  - writes /opt/btcpuzzle-data/pool.conf with mode 600
  - downloads and verifies the latest official Linux x64 release
  - installs both miner services; when XMR is configured, fresh installs
    activate xmrig.service by default, otherwise btcpuzzle.service

Options:
  --with-bot       Also install/enable btcpuzzle-bot.service (Telegram status bot).
                   Run the bot on only ONE machine for a given Bot Token.
  --reconfigure    Ask for settings again instead of reusing existing pool.conf values.
  --preset FILE    Read pre-filled settings from FILE (e.g. decrypted preset config).
                   Skips token/Telegram prompts; backend=ask only prompts if a GPU is found.
  --threads N      CPU worker threads (0 = all logical CPUs). Overrides preset/env.
  --xmr-threads N|auto  Optional independent XMRig thread count; default auto-detects topology.
  --non-interactive  Do not prompt; read values from environment variables.
  --detect-only    Only print detected CPU/GPU and exit.
  -h, --help       Show this help.

Environment variables for non-interactive mode:
  BTCPUZZLE_USER_TOKEN       128-character miner token (required on fresh install)
  BTCPUZZLE_WORKER_NAME      Worker name (default: sanitized hostname)
  BTCPUZZLE_PUZZLE           Puzzle number (default: 71)
  BTCPUZZLE_BACKEND          cpu, auto, cuda or opencl (default: detected)
  BTCPUZZLE_THREADS          CPU threads, 0 = all (overrides preset; default: half of nproc)
  BTCPUZZLE_XMR_THREADS      XMRig threads, 0 = all, auto = detect topology (default: auto)
  BTCPUZZLE_XMR_WALLET       Monero wallet address (optional without preset)
  BTCPUZZLE_XMR_PROXY_HOST   XMRig proxy hostname (optional without preset)
  BTCPUZZLE_XMR_PROXY_PORT   XMRig proxy TLS port (optional without preset)
  BTCPUZZLE_XMR_PROXY_PASSWORD XMRig proxy access password (optional without preset)
  BTCPUZZLE_TELEGRAM_TOKEN   Telegram bot token (optional)
  BTCPUZZLE_TELEGRAM_CHAT_ID Telegram chat id (required if bot token is set)
  BTCPUZZLE_API_SHARE_URL    HTTPS webhook URL (optional)
  BTCPUZZLE_API_URL          Pool API base or hub relay API URL
  BTCPUZZLE_DEVICE_ID        Stable device id used for {device_id} expansion
  BTCPUZZLE_PUBLIC_KEY_FILE  RSA public key PEM file (default: keys/user-public.pem)
  BTCPUZZLE_PROXY            Optional proxy for client + updater (installs proxychains4)
EOF
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*" >&2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-bot) WITH_BOT=1; shift ;;
    --reconfigure) RECONFIGURE=1; shift ;;
    --non-interactive) NONINTERACTIVE=1; shift ;;
    --detect-only) DETECT_ONLY=1; shift ;;
    --preset)
      [[ $# -ge 2 ]] || die "--preset requires a file path"
      PRESET_FILE="$2"
      shift 2
      ;;
    --preset=*)
      PRESET_FILE="${1#*=}"
      shift
      ;;
    --threads)
      [[ $# -ge 2 ]] || die "--threads requires a value"
      THREADS_OVERRIDE="$2"
      shift 2
      ;;
    --threads=*)
      THREADS_OVERRIDE="${1#*=}"
      shift
      ;;
    --xmr-threads)
      [[ $# -ge 2 ]] || die "--xmr-threads requires a value"
      XMR_THREADS_OVERRIDE="$2"
      shift 2
      ;;
    --xmr-threads=*)
      XMR_THREADS_OVERRIDE="${1#*=}"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

if [[ "$EUID" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E bash "$0" "${ORIG_ARGS[@]}"
  fi
  die "Run this installer as root (sudo)."
fi

detect_gpu() {
  GPU_INFO=""
  GPU_BACKEND=""
  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
    local names
    names="$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | paste -sd ';' - | sed 's/;/; /g')"
    GPU_INFO="NVIDIA (CUDA): ${names:-NVIDIA GPU}"
    GPU_BACKEND="cuda"
  fi
  if command -v lspci >/dev/null 2>&1; then
    local nvidia_pci others
    nvidia_pci="$(lspci -nn 2>/dev/null \
      | grep -Ei 'VGA compatible controller|3D controller|Display controller' \
      | grep -Ei '\[10de:' \
      | sed 's/^[^:]*: //' | paste -sd ';' - || true)"
    if [[ -z "$GPU_BACKEND" && -n "$nvidia_pci" ]]; then
      GPU_INFO="NVIDIA (OpenCL): $nvidia_pci"
      GPU_BACKEND="opencl"
    fi
    others="$(lspci -nn 2>/dev/null \
      | grep -Ei 'VGA compatible controller|3D controller|Display controller' \
      | grep -Ei '\[(1002|8086):' \
      | sed 's/^[^:]*: //' | paste -sd ';' - || true)"
    if [[ -n "$others" ]]; then
      GPU_INFO="${GPU_INFO:+$GPU_INFO; }OpenCL GPU: $others"
      GPU_BACKEND="${GPU_BACKEND:-opencl}"
    fi
  fi
  if [[ -z "$GPU_INFO" && -d /dev/dri ]]; then
    local count
    count="$(find /dev/dri -maxdepth 1 -name 'renderD*' 2>/dev/null | wc -l)"
    if (( count > 0 )); then
      GPU_INFO="DRM render node detected (OpenCL)"
      GPU_BACKEND="opencl"
    fi
  fi
}

detect_gpu
if [[ "$DETECT_ONLY" -eq 1 ]]; then
  echo "CPUs: $(nproc)"
  if [[ -n "$GPU_INFO" ]]; then
    echo "GPU detected: $GPU_INFO"
    echo "Suggested GPU backend: $GPU_BACKEND"
  else
    echo "GPU detected: none (or only virtual display adapter)"
    echo "Suggested backend: cpu"
  fi
  exit 0
fi

if [[ "$NONINTERACTIVE" -eq 0 && ! -t 0 ]]; then
  NONINTERACTIVE=1
fi

missing=()
for cmd in curl tar sha256sum awk grep sed find; do
  command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
done
if [[ ${#missing[@]} -gt 0 ]]; then
  info "Installing base dependencies..."
  apt-get update -y >/dev/null
  apt-get install -y ca-certificates curl tar coreutils >/dev/null
fi

if [[ -n "${BTCPUZZLE_PROXY:-}" ]] && ! command -v proxychains4 >/dev/null 2>&1; then
  info "Installing proxychains4 for BTCPUZZLE_PROXY..."
  apt-get update -y >/dev/null
  apt-get install -y proxychains4 >/dev/null
fi

if [[ "$WITH_BOT" -eq 1 ]] && ! command -v python3 >/dev/null 2>&1; then
  info "Installing python3 for the status bot..."
  apt-get update -y >/dev/null
  apt-get install -y python3 >/dev/null
fi

mkdir -p "$INSTALL_DIR" "$DATA_DIR" "$XMRIG_DIR"
chmod 700 "$DATA_DIR"
chmod 700 "$XMRIG_DIR"
if [[ "$REPO_DIR" != "$INSTALL_DIR" ]]; then
  install -m 755 "$REPO_DIR/btcpuzzle-launcher.sh" "$INSTALL_DIR/btcpuzzle-launcher.sh"
  install -m 755 "$REPO_DIR/xmrig-launcher.sh" "$XMRIG_DIR/xmrig-launcher.sh"
  install -m 755 "$REPO_DIR/xmrig-config.sh" "$XMRIG_DIR/config-writer.sh"
  install -m 644 "$REPO_DIR/README.md" "$INSTALL_DIR/README.md"
  install -m 644 "$REPO_DIR/pool.conf.example" "$INSTALL_DIR/pool.conf.example"
  install -m 644 "$REPO_DIR/xmr.conf.example" "$INSTALL_DIR/xmr.conf.example"
  install -m 644 "$REPO_DIR/btcpuzzle.service.example" "$INSTALL_DIR/btcpuzzle.service.example"
  install -m 644 "$REPO_DIR/btcpuzzle-bot.service.example" "$INSTALL_DIR/btcpuzzle-bot.service.example"
  install -m 755 "$REPO_DIR/btcpuzzle-bot.py" "$INSTALL_DIR/btcpuzzle-bot.py"
  install -m 755 "$REPO_DIR/btcpuzzle-reporter.sh" "$INSTALL_DIR/btcpuzzle-reporter.sh"
fi

conf_value() {
  local file="$1" key="$2" line
  [[ -f "$file" ]] || return 0
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" -- "$file" | tail -n 1 || true)"
  [[ -n "$line" ]] || return 0
  printf '%s' "${line#*=}" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

CONF="$DATA_DIR/pool.conf"
XMR_CONF="$DATA_DIR/xmr.conf"
EXISTING_TOKEN=""
EXISTING_WORKER=""
EXISTING_PUZZLE=""
EXISTING_BACKEND=""
EXISTING_THREADS=""
EXISTING_TG_TOKEN=""
EXISTING_TG_CHAT=""
EXISTING_WEBHOOK=""
EXISTING_PUBKEY=""
EXISTING_SAVE_KEY=""
EXISTING_CUSTOM_RANGE=""
EXISTING_API_URL=""
EXISTING_XMR_WALLET=""
EXISTING_XMR_PROXY_HOST=""
EXISTING_XMR_PROXY_PORT=""
EXISTING_XMR_PROXY_PASSWORD=""
EXISTING_XMR_THREADS=""
EXISTING_XMR_API_PORT=""
EXISTING_XMR_API_TOKEN=""

if [[ -f "$CONF" && "$RECONFIGURE" -eq 0 ]]; then
  EXISTING_TOKEN="$(conf_value "$CONF" user_token)"
  EXISTING_WORKER="$(conf_value "$CONF" worker_name)"
  EXISTING_PUZZLE="$(conf_value "$CONF" target_puzzle)"
  EXISTING_BACKEND="$(conf_value "$CONF" backend)"
  EXISTING_THREADS="$(conf_value "$CONF" cpu_threads)"
  EXISTING_TG_TOKEN="$(conf_value "$CONF" telegram_token)"
  EXISTING_TG_CHAT="$(conf_value "$CONF" telegram_chat_id)"
  EXISTING_WEBHOOK="$(conf_value "$CONF" api_share_url)"
  EXISTING_PUBKEY="$(conf_value "$CONF" public_key)"
  EXISTING_SAVE_KEY="$(conf_value "$CONF" save_key)"
  EXISTING_CUSTOM_RANGE="$(conf_value "$CONF" custom_range)"
  EXISTING_API_URL="$(conf_value "$CONF" api_url)"
  EXISTING_XMR_WALLET="$(conf_value "$XMR_CONF" xmr_wallet)"
  EXISTING_XMR_PROXY_HOST="$(conf_value "$XMR_CONF" xmr_proxy_host)"
  EXISTING_XMR_PROXY_PORT="$(conf_value "$XMR_CONF" xmr_proxy_port)"
  EXISTING_XMR_PROXY_PASSWORD="$(conf_value "$XMR_CONF" xmr_proxy_password)"
  EXISTING_XMR_THREADS="$(conf_value "$XMR_CONF" xmr_threads)"
  EXISTING_XMR_API_PORT="$(conf_value "$XMR_CONF" xmr_api_port)"
  EXISTING_XMR_API_TOKEN="$(conf_value "$XMR_CONF" xmr_api_token)"
fi

ask() {
  local prompt="$1" default="${2:-}" answer=""
  if [[ -n "$default" ]]; then
    read -rp "$prompt [$default]: " answer
    printf '%s' "${answer:-$default}"
  else
    read -rp "$prompt: " answer
    printf '%s' "$answer"
  fi
}

ask_secret() {
  local prompt="$1" default_set="${2:-0}" answer=""
  if [[ "$default_set" -eq 1 ]]; then
    read -rsp "$prompt [press Enter to keep existing]: " answer
    echo >&2
    if [[ -n "$answer" ]]; then
      printf '%s' "$answer"
    fi
  else
    read -rsp "$prompt: " answer
    echo >&2
    printf '%s' "$answer"
  fi
}

USE_PRESET=0
PRESET_TOKEN=""
PRESET_WORKER=""
PRESET_PUZZLE=""
PRESET_BACKEND=""
PRESET_THREADS=""
PRESET_TG_TOKEN=""
PRESET_TG_CHAT=""
PRESET_WEBHOOK=""
PRESET_PUBKEY=""
PRESET_SAVE_KEY=""
PRESET_CUSTOM_RANGE=""
PRESET_API_URL=""
PRESET_XMR_WALLET=""
PRESET_XMR_PROXY_HOST=""
PRESET_XMR_PROXY_PORT=""
PRESET_XMR_PROXY_PASSWORD=""
PRESET_XMR_THREADS=""

if [[ -n "$PRESET_FILE" ]]; then
  [[ -f "$PRESET_FILE" ]] || die "Preset file not found: $PRESET_FILE"
  USE_PRESET=1
  PRESET_TOKEN="$(conf_value "$PRESET_FILE" user_token)"
  PRESET_WORKER="$(conf_value "$PRESET_FILE" worker_name)"
  PRESET_PUZZLE="$(conf_value "$PRESET_FILE" target_puzzle)"
  PRESET_BACKEND="$(conf_value "$PRESET_FILE" backend)"
  PRESET_THREADS="$(conf_value "$PRESET_FILE" cpu_threads)"
  PRESET_TG_TOKEN="$(conf_value "$PRESET_FILE" telegram_token)"
  PRESET_TG_CHAT="$(conf_value "$PRESET_FILE" telegram_chat_id)"
  PRESET_WEBHOOK="$(conf_value "$PRESET_FILE" api_share_url)"
  PRESET_PUBKEY="$(conf_value "$PRESET_FILE" public_key)"
  PRESET_SAVE_KEY="$(conf_value "$PRESET_FILE" save_key)"
  PRESET_CUSTOM_RANGE="$(conf_value "$PRESET_FILE" custom_range)"
  PRESET_API_URL="$(conf_value "$PRESET_FILE" api_url)"
  PRESET_XMR_WALLET="$(conf_value "$PRESET_FILE" xmr_wallet)"
  PRESET_XMR_PROXY_HOST="$(conf_value "$PRESET_FILE" xmr_proxy_host)"
  PRESET_XMR_PROXY_PORT="$(conf_value "$PRESET_FILE" xmr_proxy_port)"
  PRESET_XMR_PROXY_PASSWORD="$(conf_value "$PRESET_FILE" xmr_proxy_password)"
  PRESET_XMR_THREADS="$(conf_value "$PRESET_FILE" xmr_threads)"
fi

if [[ "$USE_PRESET" -eq 1 ]]; then
  TOKEN="$PRESET_TOKEN"
  WORKER="$PRESET_WORKER"
  PUZZLE="${PRESET_PUZZLE:-71}"
  BACKEND="$PRESET_BACKEND"
  THREADS="${THREADS_OVERRIDE:-$PRESET_THREADS}"
  TG_TOKEN="$PRESET_TG_TOKEN"
  TG_CHAT="$PRESET_TG_CHAT"
  WEBHOOK="$PRESET_WEBHOOK"
  PUBKEY="$PRESET_PUBKEY"
  SAVE_KEY="${PRESET_SAVE_KEY:-false}"
  CUSTOM_RANGE="${PRESET_CUSTOM_RANGE:-none}"
  API_URL="${PRESET_API_URL:-https://btcpuzzle.info/api}"
  XMR_WALLET="$PRESET_XMR_WALLET"
  XMR_PROXY_HOST="${PRESET_XMR_PROXY_HOST:-btc.118878.xyz}"
  XMR_PROXY_PORT="${PRESET_XMR_PROXY_PORT:-8443}"
  XMR_PROXY_PASSWORD="$PRESET_XMR_PROXY_PASSWORD"
  XMR_THREADS="${XMR_THREADS_OVERRIDE:-$PRESET_XMR_THREADS}"
  XMR_API_PORT="$EXISTING_XMR_API_PORT"
  XMR_API_TOKEN="$EXISTING_XMR_API_TOKEN"
else
  TOKEN="${BTCPUZZLE_USER_TOKEN:-$EXISTING_TOKEN}"
  WORKER="${BTCPUZZLE_WORKER_NAME:-$EXISTING_WORKER}"
  PUZZLE="${BTCPUZZLE_PUZZLE:-${EXISTING_PUZZLE:-71}}"
  BACKEND="${BTCPUZZLE_BACKEND:-$EXISTING_BACKEND}"
  THREADS="${THREADS_OVERRIDE:-$EXISTING_THREADS}"
  TG_TOKEN="${BTCPUZZLE_TELEGRAM_TOKEN:-$EXISTING_TG_TOKEN}"
  TG_CHAT="${BTCPUZZLE_TELEGRAM_CHAT_ID:-$EXISTING_TG_CHAT}"
  WEBHOOK="${BTCPUZZLE_API_SHARE_URL:-$EXISTING_WEBHOOK}"
  PUBKEY="${EXISTING_PUBKEY:-}"
  SAVE_KEY="${EXISTING_SAVE_KEY:-false}"
  CUSTOM_RANGE="${EXISTING_CUSTOM_RANGE:-none}"
  API_URL="${BTCPUZZLE_API_URL:-${EXISTING_API_URL:-https://btcpuzzle.info/api}}"
  XMR_WALLET="${BTCPUZZLE_XMR_WALLET:-$EXISTING_XMR_WALLET}"
  XMR_PROXY_HOST="${BTCPUZZLE_XMR_PROXY_HOST:-${EXISTING_XMR_PROXY_HOST:-btc.118878.xyz}}"
  XMR_PROXY_PORT="${BTCPUZZLE_XMR_PROXY_PORT:-${EXISTING_XMR_PROXY_PORT:-8443}}"
  XMR_PROXY_PASSWORD="${BTCPUZZLE_XMR_PROXY_PASSWORD:-$EXISTING_XMR_PROXY_PASSWORD}"
  XMR_THREADS="${XMR_THREADS_OVERRIDE:-$EXISTING_XMR_THREADS}"
  XMR_API_PORT="$EXISTING_XMR_API_PORT"
  XMR_API_TOKEN="$EXISTING_XMR_API_TOKEN"
fi

if [[ "$USE_PRESET" -eq 0 && "$NONINTERACTIVE" -eq 0 ]]; then
  echo
  if [[ -n "$GPU_INFO" ]]; then
    echo "Detected GPU: $GPU_INFO"
    if [[ -z "$BACKEND" || "$RECONFIGURE" -eq 1 ]]; then
      echo "Choose mining backend:"
      echo "  1) CPU"
      echo "  2) GPU ($GPU_BACKEND)"
      echo "  3) Auto (GPU first, CPU fallback)"
      choice="$(ask "Select 1/2/3" "1")"
      case "$choice" in
        2) BACKEND="$GPU_BACKEND" ;;
        3) BACKEND="auto" ;;
        *) BACKEND="cpu" ;;
      esac
    fi
  else
    echo "No discrete GPU detected; using CPU backend."
    BACKEND="${BACKEND:-cpu}"
  fi

  if [[ -z "$TOKEN" || "$RECONFIGURE" -eq 1 ]]; then
    TOKEN="$(ask_secret 'Miner token (hidden)' 0)"
  else
    info "Using existing user_token from $CONF."
  fi
  [[ -n "$TOKEN" && "$TOKEN" != *"YOUR_MINER_TOKEN"* ]] || die "A valid miner token is required."

  if [[ -z "$WORKER" || "$RECONFIGURE" -eq 1 ]]; then
    default_worker="$(hostname -s 2>/dev/null | tr -cd 'A-Za-z0-9' | cut -c1-16)"
    WORKER="$(ask 'Worker name (1-16 letters/digits)' "${default_worker:-rig1}")"
  fi
  PUZZLE="$(ask 'Puzzle number' "${PUZZLE:-71}")"

  if [[ -z "$TG_TOKEN" || "$RECONFIGURE" -eq 1 ]]; then
    TG_TOKEN="$(ask_secret 'Telegram bot token (hidden, empty to skip)' 0)"
  fi
  if [[ -n "$TG_TOKEN" && ( -z "$TG_CHAT" || "$RECONFIGURE" -eq 1 ) ]]; then
    TG_CHAT="$(ask 'Telegram chat_id' "${TG_CHAT:-}")"
  fi

  if [[ -z "$WEBHOOK" && "$RECONFIGURE" -eq 1 ]]; then
    WEBHOOK="$(ask 'Webhook HTTPS URL (optional, empty to skip)' '')"
  fi
elif [[ "$USE_PRESET" -eq 0 ]]; then
  BACKEND="${BACKEND:-auto}"
fi

if [[ "$BACKEND" == "ask" ]]; then
  if [[ -n "$GPU_INFO" && "$NONINTERACTIVE" -eq 0 ]]; then
    echo
    echo "Detected GPU: $GPU_INFO"
    echo "Choose mining backend:"
    echo "  1) CPU"
    echo "  2) GPU ($GPU_BACKEND)"
    echo "  3) Auto (GPU first, CPU fallback)"
    choice="$(ask "Select 1/2/3" "1")"
    case "$choice" in
      2) BACKEND="$GPU_BACKEND" ;;
      3) BACKEND="auto" ;;
      *) BACKEND="cpu" ;;
    esac
  elif [[ -n "$GPU_INFO" ]]; then
    BACKEND="$GPU_BACKEND"
  else
    echo "No discrete GPU detected; using CPU backend."
    BACKEND="cpu"
  fi
fi

if [[ -z "$BACKEND" ]]; then
  BACKEND="cpu"
fi
if [[ "$BACKEND" == "gpu" ]]; then
  [[ -n "$GPU_BACKEND" ]] || die "No GPU backend detected for BTCPUZZLE_BACKEND=gpu."
  BACKEND="$GPU_BACKEND"
fi
case "$BACKEND" in
  cpu|auto|cuda|opencl) ;;
  *) die "Invalid backend: $BACKEND (use cpu, auto, cuda or opencl)" ;;
esac

if [[ -z "$WORKER" || "$WORKER" == "auto" ]]; then
  WORKER="$(hostname -s 2>/dev/null | tr -cd 'A-Za-z0-9' | cut -c1-16)"
  WORKER="${WORKER:-rig1}"
fi
WORKER="$(printf '%s' "$WORKER" | tr -cd 'A-Za-z0-9' | cut -c1-16)"
[[ -n "$WORKER" ]] || die "Worker name is empty after removing invalid characters."
[[ "$PUZZLE" =~ ^[0-9]+$ ]] || die "Puzzle number must be numeric."

if [[ -n "${BTCPUZZLE_DEVICE_ID:-}" ]]; then
  DEVICE_ID="$BTCPUZZLE_DEVICE_ID"
else
  DEVICE_ID="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "$WORKER")"
fi
DEVICE_ID="$(printf '%s' "$DEVICE_ID" | tr '[:upper:]' '[:lower:]' | tr -cd 'A-Za-z0-9._-' | cut -c1-64)"
[[ -n "$DEVICE_ID" ]] || DEVICE_ID="$WORKER"

API_URL="${API_URL//\{device_id\}/$DEVICE_ID}"
API_URL="${API_URL//\{worker\}/$WORKER}"
WEBHOOK="${WEBHOOK//\{device_id\}/$DEVICE_ID}"
WEBHOOK="${WEBHOOK//\{worker\}/$WORKER}"
API_URL="${API_URL%/}"
[[ -n "$API_URL" ]] || API_URL="https://btcpuzzle.info/api"
if [[ "$API_URL" != https://* && "$API_URL" != http://localhost* && "$API_URL" != http://127.0.0.1* ]]; then
  die "api_url must start with https:// (http:// only for localhost)."
fi

if [[ "$BACKEND" == "cpu" || "$BACKEND" == "auto" ]]; then
  cpu_count="$(nproc)"
  default_threads="$(( cpu_count / 2 ))"
  if (( cpu_count >= 2 && default_threads < 2 )); then
    default_threads=2
  fi
  (( default_threads < 1 )) && default_threads=1
  if [[ -z "$THREADS" || "$THREADS" == "auto" ]]; then
    if [[ "$USE_PRESET" -eq 0 && "$NONINTERACTIVE" -eq 0 && -z "${BTCPUZZLE_THREADS:-}" ]]; then
      THREADS="$(ask 'CPU threads (0 = all logical CPUs)' "$default_threads")"
    else
      THREADS="$default_threads"
    fi
  fi
else
  if [[ -z "$THREADS" || "$THREADS" == "auto" ]]; then
    THREADS="0"
  fi
fi
[[ "$THREADS" =~ ^[0-9]+$ ]] || die "CPU threads must be numeric."

if [[ -n "$XMR_WALLET" ]]; then
  [[ "$XMR_WALLET" =~ ^[1-9A-HJ-NP-Za-km-z]{90,110}$ ]] || die "xmr_wallet is not a valid Monero address."
  [[ "$XMR_PROXY_HOST" =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "xmr_proxy_host is missing or invalid."
  [[ "$XMR_PROXY_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$XMR_PROXY_PORT >= 1 && 10#$XMR_PROXY_PORT <= 65535 )) \
    || die "xmr_proxy_port must be between 1 and 65535."
  [[ "$XMR_PROXY_PASSWORD" =~ ^[A-Za-z0-9._~-]{16,128}$ ]] \
    || die "xmr_proxy_password must be 16-128 URL-safe characters."

  if [[ -n "$XMR_THREADS_OVERRIDE" ]]; then
    XMR_THREADS="$XMR_THREADS_OVERRIDE"
  elif [[ -n "$EXISTING_XMR_THREADS" && "$RECONFIGURE" -eq 0 ]]; then
    XMR_THREADS="$EXISTING_XMR_THREADS"
  elif [[ -n "$XMR_THREADS" && "$XMR_THREADS" != "auto" ]]; then
    XMR_THREADS="$XMR_THREADS"
  else
    XMR_THREADS="auto"
  fi
  if [[ "$XMR_THREADS" != "auto" ]]; then
    [[ "$XMR_THREADS" =~ ^[0-9]{1,4}$ ]] && (( 10#$XMR_THREADS <= 4096 )) \
      || die "xmr_threads must be auto or an integer between 0 and 4096."
    XMR_THREADS="$((10#$XMR_THREADS))"
  fi

  if [[ -z "$XMR_API_PORT" ]]; then
    XMR_API_PORT="18080"
  fi
  [[ "$XMR_API_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$XMR_API_PORT >= 1024 && 10#$XMR_API_PORT <= 65535 )) \
    || die "xmr_api_port must be between 1024 and 65535."
  XMR_API_PORT="$((10#$XMR_API_PORT))"
  if [[ -z "$XMR_API_TOKEN" ]]; then
    XMR_API_TOKEN="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
  fi
  [[ "$XMR_API_TOKEN" =~ ^[A-Za-z0-9_-]{16,128}$ ]] || die "xmr_api_token is invalid."
else
  XMR_PROXY_HOST=""
  XMR_PROXY_PORT=""
  XMR_PROXY_PASSWORD=""
  XMR_THREADS=""
  XMR_API_PORT=""
  XMR_API_TOKEN=""
fi

case "${SAVE_KEY,,}" in
  true|1|yes) SAVE_KEY="true" ;;
  false|0|no|"") SAVE_KEY="false" ;;
  *) die "save_key must be true or false." ;;
esac

if [[ -n "$TG_TOKEN" && -z "$TG_CHAT" ]]; then
  die "telegram_token is set but telegram_chat_id is empty."
fi
if [[ -z "$TG_TOKEN" && -n "$TG_CHAT" ]]; then
  die "telegram_chat_id is set but telegram_token is empty."
fi
if [[ -n "$WEBHOOK" && "$WEBHOOK" != https://* && "$WEBHOOK" != http://localhost* && "$WEBHOOK" != http://127.0.0.1* ]]; then
  die "api_share_url must start with https:// (http:// only for localhost)."
fi

if [[ -n "${BTCPUZZLE_PUBLIC_KEY_FILE:-}" ]]; then
  pubkey_file="$BTCPUZZLE_PUBLIC_KEY_FILE"
  if [[ -z "$pubkey_file" ]]; then
    PUBKEY=""
  elif [[ -f "$pubkey_file" ]]; then
    if grep -q 'BEGIN PRIVATE KEY' "$pubkey_file" 2>/dev/null; then
      die "Refusing to use a private key file as public_key: $pubkey_file"
    fi
    if grep -q 'BEGIN PUBLIC KEY' "$pubkey_file" 2>/dev/null; then
      PUBKEY="$(tr -d '\r' < "$pubkey_file" | sed '/^[[:space:]]*$/d' | paste -sd '|' -)"
    else
      PUBKEY="$(tr -d '\r\n' < "$pubkey_file")"
    fi
  else
    die "BTCPUZZLE_PUBLIC_KEY_FILE not found: $pubkey_file"
  fi
elif [[ -z "$PUBKEY" ]]; then
  pubkey_file="$REPO_DIR/keys/user-public.pem"
  if [[ -n "$pubkey_file" && -f "$pubkey_file" ]]; then
    if grep -q 'BEGIN PRIVATE KEY' "$pubkey_file" 2>/dev/null; then
      die "Refusing to use a private key file as public_key: $pubkey_file"
    fi
    if grep -q 'BEGIN PUBLIC KEY' "$pubkey_file" 2>/dev/null; then
      PUBKEY="$(tr -d '\r' < "$pubkey_file" | sed '/^[[:space:]]*$/d' | paste -sd '|' -)"
    else
      PUBKEY="$(tr -d '\r\n' < "$pubkey_file")"
    fi
  fi
fi
if [[ -n "$PUBKEY" ]]; then
  [[ "$PUBKEY" == *"BEGIN PUBLIC KEY"* && "$PUBKEY" == *"END PUBLIC KEY"* ]] \
    || die "public_key is not a valid PEM public key."
  [[ "$PUBKEY" != *"BEGIN PRIVATE KEY"* ]] || die "public_key must not contain a private key."
fi
if [[ "$SAVE_KEY" == "true" && -z "$PUBKEY" ]]; then
  die "save_key=true requires a public_key."
fi

probe_pool="$(curl -fsSL --retry 2 --connect-timeout 10 --max-time 20 "${API_URL%/}/puzzle/${PUZZLE}/speed" 2>/dev/null || true)"
[[ -n "$probe_pool" ]] || info "WARN: Could not reach the configured API URL right now; installation will continue."

tmp_conf="$(mktemp "$DATA_DIR/.pool.conf.XXXXXX")"
trap 'rm -f -- "$tmp_conf"' EXIT
chmod 600 "$tmp_conf"
{
  printf 'user_token=%s\n' "$TOKEN"
  printf 'worker_name=%s\n' "$WORKER"
  printf 'target_puzzle=%s\n' "$PUZZLE"
  printf 'devices=all\n'
  printf 'backend=%s\n' "$BACKEND"
  printf 'gpu_mode=separate\n'
  printf 'cpu_threads=%s\n' "$THREADS"
  printf 'public_key=%s\n' "$PUBKEY"
  printf 'telegram_token=%s\n' "$TG_TOKEN"
  printf 'telegram_chat_id=%s\n' "$TG_CHAT"
  printf 'api_share_url=%s\n' "$WEBHOOK"
  printf 'save_key=%s\n' "$SAVE_KEY"
  printf 'custom_range=%s\n' "$CUSTOM_RANGE"
  printf 'api_url=%s\n' "$API_URL"
} > "$tmp_conf"
chmod 600 "$tmp_conf"
mv -f -- "$tmp_conf" "$CONF"
trap - EXIT

info "Configuration written to $CONF (mode 600)."
if [[ -n "$XMR_WALLET" ]]; then
  tmp_xmr="$(mktemp "$DATA_DIR/.xmr.conf.XXXXXX")"
  trap 'rm -f -- "$tmp_xmr"' EXIT
  chmod 600 "$tmp_xmr"
  {
    printf 'xmr_wallet=%s\n' "$XMR_WALLET"
    printf 'xmr_proxy_host=%s\n' "$XMR_PROXY_HOST"
    printf 'xmr_proxy_port=%s\n' "$XMR_PROXY_PORT"
    printf 'xmr_proxy_password=%s\n' "$XMR_PROXY_PASSWORD"
    printf 'xmr_threads=%s\n' "$XMR_THREADS"
    printf 'xmr_api_port=%s\n' "$XMR_API_PORT"
    printf 'xmr_api_token=%s\n' "$XMR_API_TOKEN"
  } > "$tmp_xmr"
  chmod 600 "$tmp_xmr"
  mv -f -- "$tmp_xmr" "$XMR_CONF"
  trap - EXIT
  info "XMR configuration written to $XMR_CONF (mode 600)."
fi
BTCPUZZLE_HOME="$DATA_DIR" "$INSTALL_DIR/btcpuzzle-launcher.sh" --update-only

XMR_CONFIGURED=0
if [[ -n "$XMR_WALLET" ]]; then
  BTCPUZZLE_HOME="$DATA_DIR" BTCPUZZLE_XMR_CONF="$XMR_CONF" XMRIG_HOME="$XMRIG_DIR" "$XMRIG_DIR/config-writer.sh" --apply-system
  if XMRIG_HOME="$XMRIG_DIR" "$XMRIG_DIR/xmrig-launcher.sh" --update-only; then
    XMR_CONFIGURED=1
  else
    info "WARN: XMRig download failed; XMR switching will remain disabled until the next install/update."
  fi
fi

service_file="/etc/systemd/system/btcpuzzle.service"
{
  printf '[Unit]\n'
  printf 'Description=btcpuzzle.info pool client\n'
  printf 'After=network-online.target\n'
  printf 'Wants=network-online.target\n\n'
  printf '[Service]\n'
  printf 'Type=simple\n'
  printf 'User=root\n'
  printf 'UMask=0077\n'
  printf 'Environment=BTCPUZZLE_HOME=%s\n' "$DATA_DIR"
  if [[ -n "${BTCPUZZLE_PROXY:-}" ]]; then
    [[ "${BTCPUZZLE_PROXY}" != *$'\n'* && "${BTCPUZZLE_PROXY}" != *'"'* ]] \
      || die "BTCPUZZLE_PROXY contains unsupported characters for systemd Environment."
    printf 'Environment="BTCPUZZLE_PROXY=%s"\n' "$BTCPUZZLE_PROXY"
  fi
  printf 'ExecStart=/bin/bash %s/btcpuzzle-launcher.sh --plain\n' "$INSTALL_DIR"
  printf 'Restart=always\n'
  printf 'RestartSec=15\n\n'
  printf '[Install]\n'
  printf 'WantedBy=multi-user.target\n'
} > "$service_file"
chmod 644 "$service_file"

xmrig_service_file="/etc/systemd/system/xmrig.service"
{
  printf '[Unit]\n'
  printf 'Description=XMRig Monero miner for btcpuzzle hub\n'
  printf 'After=network-online.target\n'
  printf 'Wants=network-online.target\n\n'
  printf '[Service]\n'
  printf 'Type=simple\n'
  printf 'User=root\n'
  printf 'UMask=0077\n'
  printf 'Environment=BTCPUZZLE_HOME=%s\n' "$DATA_DIR"
  printf 'Environment=BTCPUZZLE_XMR_CONF=%s\n' "$XMR_CONF"
  printf 'Environment=XMRIG_HOME=%s\n' "$XMRIG_DIR"
  printf 'ExecStart=/bin/bash %s/xmrig-launcher.sh --prepare-config --no-color --config %s/config.json\n' "$XMRIG_DIR" "$XMRIG_DIR"
  printf 'Restart=always\n'
  printf 'RestartSec=15\n\n'
  printf '[Install]\n'
  printf 'WantedBy=multi-user.target\n'
} > "$xmrig_service_file"
chmod 644 "$xmrig_service_file"

systemctl daemon-reload

# Fresh installs with XMR configured start on XMR. A saved mode from an
# existing install always wins, so re-running the installer never switches
# a running device between BTC and XMR.
CURRENT_MODE="btcpuzzle"
if [[ -n "$XMR_WALLET" ]]; then
  CURRENT_MODE="xmr"
fi
if [[ -f "$DATA_DIR/miner-mode" ]]; then
  saved_mode="$(tr -d '[:space:]' < "$DATA_DIR/miner-mode" 2>/dev/null || true)"
  case "${saved_mode,,}" in
    xmr)
      if [[ -n "$XMR_WALLET" ]]; then
        CURRENT_MODE="xmr"
      fi
      ;;
    btcpuzzle|btc|puzzle)
      CURRENT_MODE="btcpuzzle"
      ;;
  esac
fi
tmp_mode="$(mktemp "$DATA_DIR/.miner-mode.XXXXXX")"
printf '%s\n' "$CURRENT_MODE" > "$tmp_mode"
chmod 600 "$tmp_mode"
mv -f -- "$tmp_mode" "$DATA_DIR/miner-mode"

if [[ "$CURRENT_MODE" == "xmr" ]]; then
  systemctl disable --now btcpuzzle.service >/dev/null 2>&1 || true
  if [[ "$XMR_CONFIGURED" -eq 1 ]]; then
    systemctl enable xmrig.service >/dev/null 2>&1 || true
    systemctl restart xmrig.service
  else
    systemctl disable --now xmrig.service >/dev/null 2>&1 || true
    info "WARN: XMR is configured but XMRig is not ready; no miner was started instead of falling back to BTC."
  fi
else
  systemctl disable --now xmrig.service >/dev/null 2>&1 || true
  systemctl enable btcpuzzle.service >/dev/null 2>&1 || true
  systemctl restart btcpuzzle.service
fi

reporter_file="/etc/systemd/system/btcpuzzle-reporter.service"
if [[ "$API_URL" == *"/r/"*"/api"* ]]; then
  {
    printf '[Unit]\n'
    printf 'Description=btcpuzzle hub metadata and progress reporter\n'
    printf 'After=network-online.target\n'
    printf 'Wants=network-online.target\n\n'
    printf '[Service]\n'
    printf 'Type=simple\n'
    printf 'User=root\n'
    printf 'UMask=0077\n'
    printf 'Environment=BTCPUZZLE_HOME=%s\n' "$DATA_DIR"
    printf 'Environment=BTCPUZZLE_XMR_CONF=%s\n' "$XMR_CONF"
    printf 'Environment=XMRIG_HOME=%s\n' "$XMRIG_DIR"
    printf 'Environment=XMRIG_CONFIG=%s\n' "$XMRIG_DIR/config.json"
    printf 'Environment=XMRIG_WRITER=%s\n' "$XMRIG_DIR/config-writer.sh"
    printf 'ExecStart=/bin/bash %s/btcpuzzle-reporter.sh\n' "$INSTALL_DIR"
    printf 'Restart=on-failure\n'
    printf 'RestartSec=30\n\n'
    printf '[Install]\n'
    printf 'WantedBy=multi-user.target\n'
  } > "$reporter_file"
  chmod 644 "$reporter_file"
  systemctl daemon-reload
  systemctl enable btcpuzzle-reporter.service >/dev/null 2>&1 || true
  systemctl restart btcpuzzle-reporter.service
else
  systemctl disable --now btcpuzzle-reporter.service >/dev/null 2>&1 || true
fi

if [[ "$WITH_BOT" -eq 1 ]]; then
  bot_file="/etc/systemd/system/btcpuzzle-bot.service"
  {
    printf '[Unit]\n'
    printf 'Description=btcpuzzle Telegram status bot\n'
    printf 'After=network-online.target btcpuzzle.service\n'
    printf 'Wants=network-online.target\n\n'
    printf '[Service]\n'
    printf 'Type=simple\n'
    printf 'User=root\n'
    printf 'UMask=0077\n'
    printf 'Environment=BTCPUZZLE_HOME=%s\n' "$DATA_DIR"
    printf 'Environment=BTCPUZZLE_SERVICE=btcpuzzle.service\n'
    if [[ -n "${BTCPUZZLE_BOT_WORKERS:-}" ]]; then
      printf 'Environment=BTCPUZZLE_BOT_WORKERS=%s\n' "$BTCPUZZLE_BOT_WORKERS"
    fi
    printf 'ExecStart=/usr/bin/python3 %s/%s\n' "$INSTALL_DIR" "$BOT_SCRIPT"
    printf 'Restart=always\n'
    printf 'RestartSec=10\n\n'
    printf '[Install]\n'
    printf 'WantedBy=multi-user.target\n'
  } > "$bot_file"
  chmod 644 "$bot_file"
  systemctl daemon-reload
  systemctl enable btcpuzzle-bot.service >/dev/null 2>&1 || true
  systemctl restart btcpuzzle-bot.service
fi

sleep 6
info ""
info "Installation complete."
ACTIVE_SERVICE="btcpuzzle.service"
if [[ "$CURRENT_MODE" == "xmr" ]]; then
  ACTIVE_SERVICE="xmrig.service"
fi
systemctl --no-pager --full status "$ACTIVE_SERVICE" | sed -n '1,18p' || true
info ""
info "Recent miner log:"
journalctl -u "$ACTIVE_SERVICE" -n 16 --no-pager -o cat | tail -12 || true
if [[ "$WITH_BOT" -eq 1 ]]; then
  info ""
  info "Status bot: $(systemctl is-active btcpuzzle-bot.service) ($(systemctl is-enabled btcpuzzle-bot.service))"
fi
info ""
info "Backend=$BACKEND, CPU threads=$THREADS, worker=$WORKER, puzzle=$PUZZLE"
if [[ -n "$XMR_WALLET" ]]; then
  info "XMR: wallet configured, proxy=$XMR_PROXY_HOST:$XMR_PROXY_PORT, threads=$XMR_THREADS, active_mode=$CURRENT_MODE"
  if [[ -f "$XMRIG_DIR/tuning-summary.txt" ]]; then
    info "XMR auto-tune: $(tr '\n' ' ' < "$XMRIG_DIR/tuning-summary.txt")"
  fi
  if [[ "$XMR_CONFIGURED" -eq 1 ]]; then
    info "XMRig ready; switch modes from the Hub web page."
  else
    info "XMRig is not installed yet; rerun the installer to retry."
  fi
fi
info "API URL: $API_URL"
if [[ "$API_URL" == *"/r/"*"/api"* ]]; then
  info "Hub reporter: active; Telegram key notifications are sent by the hub."
fi
info "View logs: journalctl -u $ACTIVE_SERVICE -f"

if [[ -n "$TG_TOKEN" ]]; then
  if ! curl -fsS --max-time 10 https://api.telegram.org/ >/dev/null 2>&1; then
    if curl -fsS --max-time 10 --resolve api.telegram.org:443:149.154.167.220 https://api.telegram.org/ >/dev/null 2>&1; then
      info ""
      info "WARN: api.telegram.org is not reachable via current DNS."
      info "This network may have DNS pollution. If so, add this line to /etc/hosts:"
      info "  149.154.167.220 api.telegram.org"
    else
      info ""
      info "WARN: api.telegram.org is not reachable. Telegram notifications need direct access or a proxy/TUN."
    fi
  fi
fi
