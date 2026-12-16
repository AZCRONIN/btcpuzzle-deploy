#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
ORIG_ARGS=("$@")

DOMAIN=""
BINARY=""
RECONFIGURE=0
TELEGRAM_TOKEN_ARG=""
TELEGRAM_CHAT_ARG=""

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: sudo ./install-hub.sh --binary FILE [--domain HOST] [options]

Installs the btcpuzzle-hub backend as a systemd service. It does not install
Docker, Redis, or another web server.

Options:
  --binary FILE             Path to the Linux amd64 btcpuzzle-hub binary
  --domain HOST             Public dashboard hostname (sets HUB_PUBLIC_URL)
  --telegram-token TOKEN    Telegram bot token for first install
  --telegram-chat-id ID     Allowed Telegram chat id for first install
  --reconfigure             Replace an existing /etc/btcpuzzle-hub/hub.env
  -h, --help                Show this help

Environment for the first install:
  HUB_ADMIN_PASSWORD        Dashboard password (if omitted, prompted hidden)
  HUB_RELAY_TOKEN           Relay token (if omitted, generated)
  HUB_TELEGRAM_TOKEN        Telegram bot token (optional)
  HUB_TELEGRAM_CHAT_ID      Telegram chat id (optional)

The OpenResty/1Panel TLS site is rendered separately after DNS and certificate
issuance; the backend only listens on 127.0.0.1:8787.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --binary)
      [[ $# -ge 2 ]] || die "--binary requires a file"
      BINARY="$2"
      shift 2
      ;;
    --domain)
      [[ $# -ge 2 ]] || die "--domain requires a hostname"
      DOMAIN="$2"
      shift 2
      ;;
    --telegram-token)
      [[ $# -ge 2 ]] || die "--telegram-token requires a value"
      TELEGRAM_TOKEN_ARG="$2"
      shift 2
      ;;
    --telegram-chat-id)
      [[ $# -ge 2 ]] || die "--telegram-chat-id requires a value"
      TELEGRAM_CHAT_ARG="$2"
      shift 2
      ;;
    --reconfigure)
      RECONFIGURE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1"
      ;;
  esac
done

if [[ "$EUID" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E bash "$0" "${ORIG_ARGS[@]}"
  fi
  die "Run this script as root."
fi

if [[ -z "$BINARY" ]]; then
  for candidate in \
    "$SCRIPT_DIR/btcpuzzle-hub-linux-amd64" \
    "$SCRIPT_DIR/../btcpuzzle-hub-linux-amd64" \
    "$SCRIPT_DIR/../../btcpuzzle-hub-linux-amd64"; do
    if [[ -f "$candidate" ]]; then
      BINARY="$candidate"
      break
    fi
  done
fi
[[ -n "$BINARY" && -f "$BINARY" ]] || die "btcpuzzle-hub binary not found; pass --binary FILE"
[[ -x "$BINARY" ]] || chmod +x "$BINARY"

for cmd in systemctl curl openssl install; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing required command: $cmd"
done

if ! id -u btcpuzzle >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/btcpuzzle-hub --shell /usr/sbin/nologin btcpuzzle
fi

install -d -m 755 /opt/btcpuzzle-hub
install -d -m 700 -o btcpuzzle -g btcpuzzle /var/lib/btcpuzzle-hub
install -d -m 700 /etc/btcpuzzle-hub
install -m 755 "$BINARY" /opt/btcpuzzle-hub/btcpuzzle-hub

ENV_FILE="/etc/btcpuzzle-hub/hub.env"
if [[ ! -f "$ENV_FILE" || "$RECONFIGURE" -eq 1 ]]; then
  relay_token="${HUB_RELAY_TOKEN:-}"
  if [[ -z "$relay_token" ]]; then
    relay_token="$("/opt/btcpuzzle-hub/btcpuzzle-hub" gen-token)"
  fi
  [[ "$relay_token" =~ ^[A-Za-z0-9_-]{32,128}$ ]] \
    || die "HUB_RELAY_TOKEN must be 32-128 URL-safe characters"

  session_secret="$(openssl rand -hex 32)"

  password="${HUB_ADMIN_PASSWORD:-}"
  if [[ -z "$password" ]]; then
    if [[ ! -t 0 ]]; then
      die "HUB_ADMIN_PASSWORD is required when stdin is not interactive"
    fi
    read -rsp "Dashboard password (at least 12 characters): " password
    echo >&2
    read -rsp "Repeat password: " password2
    echo >&2
    [[ "$password" == "$password2" ]] || die "Passwords do not match."
    unset password2
  fi
  [[ ${#password} -ge 12 ]] || die "Dashboard password must be at least 12 characters."
  password_hash="$(printf '%s' "$password" | /opt/btcpuzzle-hub/btcpuzzle-hub hash-password)"
  unset password

  telegram_token="${TELEGRAM_TOKEN_ARG:-${HUB_TELEGRAM_TOKEN:-}}"
  telegram_chat="${TELEGRAM_CHAT_ARG:-${HUB_TELEGRAM_CHAT_ID:-}}"
  if [[ -n "$telegram_token" && -z "$telegram_chat" ]]; then
    die "Telegram token set but chat id is empty."
  fi
  if [[ -z "$telegram_token" && -n "$telegram_chat" ]]; then
    die "Telegram chat id set but token is empty."
  fi
  public_url=""
  if [[ -n "$DOMAIN" ]]; then
    public_url="https://$DOMAIN"
  fi

  tmp_env="$(mktemp /etc/btcpuzzle-hub/.hub.env.XXXXXX)"
  chmod 600 "$tmp_env"
  {
    printf 'HUB_LISTEN_ADDR=127.0.0.1:8787\n'
    printf 'HUB_DATA_DIR=/var/lib/btcpuzzle-hub\n'
    printf 'HUB_DB_PATH=/var/lib/btcpuzzle-hub/hub.db\n'
    printf 'HUB_UPSTREAM_API=https://btcpuzzle.info/api\n'
    printf 'HUB_PUBLIC_URL=%s\n' "$public_url"
    printf 'HUB_RELAY_TOKEN=%s\n' "$relay_token"
    printf 'HUB_ADMIN_PASSWORD_HASH=%s\n' "$password_hash"
    printf 'HUB_SESSION_SECRET=%s\n' "$session_secret"
    printf 'HUB_TELEGRAM_TOKEN=%s\n' "$telegram_token"
    printf 'HUB_TELEGRAM_CHAT_ID=%s\n' "$telegram_chat"
    printf 'HUB_OFFLINE_AFTER_SECONDS=360\n'
    printf 'HUB_COOKIE_SECURE=true\n'
    printf 'HUB_TRUST_PROXY=true\n'
    printf 'HUB_TELEGRAM_POLL_TIMEOUT=25\n'
  } > "$tmp_env"
  mv -f "$tmp_env" "$ENV_FILE"
  unset relay_token session_secret password_hash telegram_token telegram_chat
else
  info "Keeping existing $ENV_FILE (use --reconfigure to replace secrets)."
fi
chmod 600 "$ENV_FILE"

install -m 644 "$SCRIPT_DIR/btcpuzzle-hub.service" /etc/systemd/system/btcpuzzle-hub.service
systemctl daemon-reload
systemctl enable btcpuzzle-hub.service >/dev/null 2>&1 || true
systemctl restart btcpuzzle-hub.service

ok=0
for _ in $(seq 1 30); do
  if curl -fsS --max-time 2 http://127.0.0.1:8787/healthz >/dev/null 2>&1; then
    ok=1
    break
  fi
  sleep 1
done
if [[ "$ok" -ne 1 ]]; then
  journalctl -u btcpuzzle-hub.service -n 60 --no-pager -o cat >&2 || true
  die "btcpuzzle-hub did not become healthy."
fi

info ""
info "btcpuzzle-hub is installed and healthy."
systemctl --no-pager --full status btcpuzzle-hub.service | sed -n '1,14p' || true
info ""
info "Secrets are stored in $ENV_FILE (mode 600)."
info "Next: render the OpenResty site with deploy/render-openresty-site.sh and reload OpenResty."
