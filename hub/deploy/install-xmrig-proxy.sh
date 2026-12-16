#!/usr/bin/env bash
# Installs a private TLS XMRig proxy on the VPS.
# The proxy listens directly on a raw TLS port; no OpenResty/1Panel route is needed.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
ORIG_ARGS=("$@")

REPO="xmrig/xmrig-proxy"
RELEASE_BASE="https://github.com/${REPO}/releases/download"
LATEST_URL="https://github.com/${REPO}/releases/latest"
INSTALL_DIR="/opt/xmrig-proxy"
CONFIG_DIR="/etc/xmrig-proxy"
ENV_FILE="$CONFIG_DIR/proxy.env"
CONFIG_FILE="$CONFIG_DIR/config.json"
SERVICE_FILE="/etc/systemd/system/xmrig-proxy.service"
CERT_PATH_UNIT="/etc/systemd/system/xmrig-proxy-cert.path"

DOMAIN="btc.118878.xyz"
PORT="8443"
API_PORT="18081"
WALLET=""
CERT_FILE=""
KEY_FILE=""
ACCESS_PASSWORD_ARG=""
RECONFIGURE=0
TAG="${XMRIG_PROXY_TAG:-}"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: sudo ./install-xmrig-proxy.sh --wallet ADDRESS [options]

Options:
  --wallet ADDRESS          Monero wallet for all miners using this proxy
  --domain HOST             TLS hostname (default: btc.118878.xyz)
  --port PORT               Miner-facing raw TLS port (default: 8443)
  --api-port PORT           Local-only proxy API port (default: 18081)
  --cert FILE               Full certificate chain PEM
  --key FILE                Certificate private key PEM
  --access-password VALUE   Shared miner->proxy password (default: generated)
  --tag TAG                 Pin an xmrig-proxy release tag
  --reconfigure             Replace saved proxy secrets and settings
  -h, --help                Show this help

The access password and wallet are written only to /etc/xmrig-proxy (mode 600).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --wallet) [[ $# -ge 2 ]] || die "--wallet requires a value"; WALLET="$2"; shift 2 ;;
    --wallet=*) WALLET="${1#*=}"; shift ;;
    --domain) [[ $# -ge 2 ]] || die "--domain requires a value"; DOMAIN="$2"; shift 2 ;;
    --domain=*) DOMAIN="${1#*=}"; shift ;;
    --port) [[ $# -ge 2 ]] || die "--port requires a value"; PORT="$2"; shift 2 ;;
    --port=*) PORT="${1#*=}"; shift ;;
    --api-port) [[ $# -ge 2 ]] || die "--api-port requires a value"; API_PORT="$2"; shift 2 ;;
    --api-port=*) API_PORT="${1#*=}"; shift ;;
    --cert) [[ $# -ge 2 ]] || die "--cert requires a file"; CERT_FILE="$2"; shift 2 ;;
    --cert=*) CERT_FILE="${1#*=}"; shift ;;
    --key) [[ $# -ge 2 ]] || die "--key requires a file"; KEY_FILE="$2"; shift 2 ;;
    --key=*) KEY_FILE="${1#*=}"; shift ;;
    --access-password) [[ $# -ge 2 ]] || die "--access-password requires a value"; ACCESS_PASSWORD_ARG="$2"; shift 2 ;;
    --access-password=*) ACCESS_PASSWORD_ARG="${1#*=}"; shift ;;
    --tag) [[ $# -ge 2 ]] || die "--tag requires a value"; TAG="$2"; shift 2 ;;
    --tag=*) TAG="${1#*=}"; shift ;;
    --reconfigure) RECONFIGURE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

if [[ "$EUID" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E bash "$0" "${ORIG_ARGS[@]}"
  fi
  die "Run this script as root."
fi

for cmd in systemctl curl tar sha256sum awk grep sed find install openssl; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing required command: $cmd"
done

if [[ "$TAG" != "" && "$TAG" != v* ]]; then
  TAG="v$TAG"
fi
if [[ -n "$TAG" && ! "$TAG" =~ ^v[0-9][0-9A-Za-z._-]*$ ]]; then
  die "Invalid release tag: $TAG"
fi

EXISTING_PASSWORD=""
EXISTING_API_TOKEN=""
EXISTING_WALLET=""
if [[ -f "$ENV_FILE" && "$RECONFIGURE" -eq 0 ]]; then
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  EXISTING_PASSWORD="${XMRIG_PROXY_ACCESS_PASSWORD:-}"
  EXISTING_API_TOKEN="${XMRIG_PROXY_API_TOKEN:-}"
  EXISTING_WALLET="${XMRIG_PROXY_WALLET:-}"
fi
if [[ -n "$ACCESS_PASSWORD_ARG" ]]; then
  ACCESS_PASSWORD="$ACCESS_PASSWORD_ARG"
elif [[ -n "$EXISTING_PASSWORD" && "$RECONFIGURE" -eq 0 ]]; then
  ACCESS_PASSWORD="$EXISTING_PASSWORD"
else
  ACCESS_PASSWORD="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')"
fi
if [[ -n "$EXISTING_API_TOKEN" && "$RECONFIGURE" -eq 0 ]]; then
  API_TOKEN="$EXISTING_API_TOKEN"
else
  API_TOKEN="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')"
fi
if [[ -z "$WALLET" && "$RECONFIGURE" -eq 0 ]]; then
  WALLET="$EXISTING_WALLET"
fi

[[ "$WALLET" =~ ^[1-9A-HJ-NP-Za-km-z]{90,110}$ ]] || die "A valid Monero wallet is required (--wallet)."
[[ "$DOMAIN" =~ ^[A-Za-z0-9.-]{1,253}$ ]] || die "Invalid domain."
[[ "$PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || die "Invalid port."
[[ "$API_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$API_PORT >= 1024 && 10#$API_PORT <= 65535 )) || die "Invalid API port."
[[ "$ACCESS_PASSWORD" =~ ^[A-Za-z0-9._~-]{16,128}$ ]] || die "Invalid access password."
[[ "$API_TOKEN" =~ ^[A-Za-z0-9_-]{16,128}$ ]] || die "Invalid API token."

if [[ -z "$CERT_FILE" ]]; then
  CERT_FILE="/opt/1panel/www/sites/$DOMAIN/ssl/fullchain.pem"
fi
if [[ -z "$KEY_FILE" ]]; then
  KEY_FILE="/opt/1panel/www/sites/$DOMAIN/ssl/privkey.pem"
fi
[[ -f "$CERT_FILE" ]] || die "Certificate file not found: $CERT_FILE"
[[ -f "$KEY_FILE" ]] || die "Private key file not found: $KEY_FILE"
[[ "$CERT_FILE" != *'"'* && "$KEY_FILE" != *'"'* ]] || die "Certificate paths contain unsupported characters."

if [[ -z "$TAG" ]]; then
  effective="$(curl -fsSLI --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 30 \
    -o /dev/null -w '%{url_effective}' "$LATEST_URL")" || die "Could not query latest xmrig-proxy release."
  TAG="${effective##*/}"
  [[ "$TAG" =~ ^v[0-9][0-9A-Za-z._-]*$ ]] || die "Could not parse latest xmrig-proxy tag."
fi

work_dir="$(mktemp -d /tmp/xmrig-proxy-install.XXXXXX)"
chmod 700 "$work_dir"
trap 'rm -rf -- "$work_dir"' EXIT
ver="${TAG#v}"
asset="xmrig-proxy-${ver}-linux-static-x64.tar.gz"
info "Downloading xmrig-proxy $TAG..."
curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 \
  -o "$work_dir/SHA256SUMS" "$RELEASE_BASE/$TAG/SHA256SUMS" \
  || die "Could not download SHA256SUMS."
curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 \
  -o "$work_dir/$asset" "$RELEASE_BASE/$TAG/$asset" \
  || die "Could not download $asset."
expected="$(tr -d '\r' < "$work_dir/SHA256SUMS" | awk -v name="$asset" '{ n=$2; sub(/^[*]/, "", n); if (n == name) { print $1; exit } }')"
[[ -n "$expected" ]] || die "Checksum entry missing for $asset."
actual="$(sha256sum "$work_dir/$asset" | awk '{print $1}')"
[[ "$actual" == "$expected" ]] || die "SHA-256 mismatch for $asset."
mkdir -p "$work_dir/extract"
tar -xzf "$work_dir/$asset" -C "$work_dir/extract" || die "Could not extract $asset."
binary="$(find "$work_dir/extract" -type f -name xmrig-proxy -perm -u+x | head -n 1 || true)"
[[ -n "$binary" ]] || die "xmrig-proxy binary not found in archive."

install -d -m 755 "$INSTALL_DIR"
install -m 755 "$binary" "$INSTALL_DIR/xmrig-proxy"
printf '%s\n' "$TAG" > "$INSTALL_DIR/current-version"
chmod 600 "$INSTALL_DIR/current-version"
install -d -m 700 "$CONFIG_DIR"

tmp_env="$(mktemp "$CONFIG_DIR/.proxy.env.XXXXXX")"
chmod 600 "$tmp_env"
{
  printf 'XMRIG_PROXY_ACCESS_PASSWORD=%s\n' "$ACCESS_PASSWORD"
  printf 'XMRIG_PROXY_API_TOKEN=%s\n' "$API_TOKEN"
  printf 'XMRIG_PROXY_WALLET=%s\n' "$WALLET"
} > "$tmp_env"
mv -f -- "$tmp_env" "$ENV_FILE"
chmod 600 "$ENV_FILE"

tmp_config="$(mktemp "$CONFIG_DIR/.config.json.XXXXXX")"
chmod 600 "$tmp_config"
{
  printf '{\n'
  printf '  "access-log-file": null,\n'
  printf '  "access-password": "%s",\n' "$ACCESS_PASSWORD"
  printf '  "algo-ext": true,\n'
  printf '  "api": {"id": null, "worker-id": "hub-proxy"},\n'
  printf '  "http": {"enabled": true, "host": "127.0.0.1", "port": %d, "access-token": "%s", "restricted": true},\n' "$((10#$API_PORT))" "$API_TOKEN"
  printf '  "background": false,\n'
  printf '  "bind": [{"host": "0.0.0.0", "port": %d, "tls": true}],\n' "$((10#$PORT))"
  printf '  "colors": false,\n'
  printf '  "custom-diff": 0,\n'
  printf '  "custom-diff-stats": false,\n'
  printf '  "donate-level": 1,\n'
  printf '  "log-file": null,\n'
  printf '  "mode": "nicehash",\n'
  printf '  "pools": [\n'
  printf '    {\n'
  printf '      "algo": "rx/0",\n'
  printf '      "coin": "monero",\n'
  printf '      "url": "pool.supportxmr.com:9000",\n'
  printf '      "user": "%s",\n' "$WALLET"
  printf '      "pass": "x",\n'
  printf '      "rig-id": "hub-proxy",\n'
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
  printf '  "retries": 2,\n'
  printf '  "retry-pause": 1,\n'
  printf '  "reuse-timeout": 0,\n'
  printf '  "tls": {"enabled": true, "protocols": "TLSv1.2 TLSv1.3", "cert": "%s", "cert_key": "%s"},\n' "$CERT_FILE" "$KEY_FILE"
  printf '  "dns": {"ip_version": 0, "ttl": 30},\n'
  printf '  "user-agent": "xmrig-proxy-hub/%s",\n' "$TAG"
  printf '  "syslog": false,\n'
  printf '  "verbose": false,\n'
  printf '  "watch": true,\n'
  printf '  "workers": true\n'
  printf '}\n'
} > "$tmp_config"
mv -f -- "$tmp_config" "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"

install -m 644 "$SCRIPT_DIR/xmrig-proxy.service" "$SERVICE_FILE"
cat > "$CERT_PATH_UNIT" <<EOF
[Unit]
Description=Restart xmrig-proxy when TLS certificate changes

[Path]
PathChanged=$KEY_FILE
Unit=xmrig-proxy.service

[Install]
WantedBy=paths.target
EOF
chmod 644 "$CERT_PATH_UNIT"

systemctl daemon-reload
systemctl enable xmrig-proxy.service >/dev/null 2>&1 || true
systemctl restart xmrig-proxy.service
systemctl enable --now xmrig-proxy-cert.path >/dev/null 2>&1 || true

ok=0
for _ in $(seq 1 20); do
  if systemctl is-active --quiet xmrig-proxy.service \
      && curl -fsS --max-time 2 \
        -H "Authorization: Bearer $API_TOKEN" \
        "http://127.0.0.1:${API_PORT}/1/summary" >/dev/null 2>&1; then
    ok=1
    break
  fi
  sleep 1
done
if [[ "$ok" -ne 1 ]]; then
  journalctl -u xmrig-proxy.service -n 60 --no-pager -o cat >&2 || true
  die "xmrig-proxy did not become healthy."
fi

info ""
info "xmrig-proxy $TAG is installed and healthy."
info "Miner TLS endpoint: $DOMAIN:$PORT"
info "Upstream: pool.supportxmr.com:9000 (TLS)"
info "Wallet: ${WALLET:0:8}…${WALLET: -6}"
info "Secrets/config: $CONFIG_DIR (mode 600; not in Git)"
info "No OpenResty/1Panel reverse proxy is required for this port."
