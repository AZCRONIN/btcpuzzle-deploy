#!/usr/bin/env bash
# Updates installed miner agent scripts and systemd units without stopping the
# currently running BTC/XMR miner. Used by the Hub batch update command and can
# also be run manually from a fresh checkout as root.
set -Eeuo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
INSTALL_DIR="/opt/btcpuzzle-launcher"
DATA_DIR="/opt/btcpuzzle-data"
XMRIG_DIR="/opt/xmrig"
CONF="$DATA_DIR/pool.conf"
XMR_CONF="$DATA_DIR/xmr.conf"
FROM_AGENT="${BTCPUZZLE_UPDATE_FROM_AGENT:-0}"
ORIG_ARGS=("$@")

die() {
  printf 'update-agent: %s\n' "$*" >&2
  exit 1
}

conf_value() {
  local file="$1" key="$2" line
  [[ -f "$file" ]] || return 0
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" -- "$file" | tail -n 1 || true)"
  [[ -n "$line" ]] || return 0
  printf '%s' "${line#*=}" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

atomic_install() {
  local src="$1" dst="$2" mode="$3"
  [[ -f "$src" ]] || die "source file not found: $src"
  local tmp
  tmp="$(mktemp "$(dirname -- "$dst")/.$(basename -- "$dst").XXXXXX")"
  install -m "$mode" "$src" "$tmp"
  mv -f -- "$tmp" "$dst"
}

if [[ "$EUID" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E bash "$0" "${ORIG_ARGS[@]}"
  fi
  die "run as root"
fi
[[ -f "$REPO_DIR/btcpuzzle-reporter.sh" ]] || die "not a btcpuzzle-deploy checkout"

mkdir -p "$INSTALL_DIR" "$DATA_DIR" "$XMRIG_DIR"
chmod 700 "$DATA_DIR" "$XMRIG_DIR" 2>/dev/null || true

atomic_install "$REPO_DIR/btcpuzzle-launcher.sh" "$INSTALL_DIR/btcpuzzle-launcher.sh" 755
atomic_install "$REPO_DIR/btcpuzzle-reporter.sh" "$INSTALL_DIR/btcpuzzle-reporter.sh" 755
atomic_install "$REPO_DIR/btcpuzzle-bot.py" "$INSTALL_DIR/btcpuzzle-bot.py" 755
atomic_install "$REPO_DIR/deploy-preset.sh" "$INSTALL_DIR/deploy-preset.sh" 755
atomic_install "$REPO_DIR/install-debian.sh" "$INSTALL_DIR/install-debian.sh" 755
atomic_install "$REPO_DIR/xmrig-launcher.sh" "$XMRIG_DIR/xmrig-launcher.sh" 755
atomic_install "$REPO_DIR/xmrig-config.sh" "$XMRIG_DIR/config-writer.sh" 755

for example in README.md pool.conf.example xmr.conf.example; do
  [[ -f "$REPO_DIR/$example" ]] && atomic_install "$REPO_DIR/$example" "$INSTALL_DIR/$example" 644
done

version="$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || date -u +%Y%m%d%H%M%S)"
tmp_version="$(mktemp "$INSTALL_DIR/.agent-version.XXXXXX")"
printf '%s\n' "$version" > "$tmp_version"
chmod 644 "$tmp_version"
mv -f -- "$tmp_version" "$INSTALL_DIR/agent-version"

service_tmp="$(mktemp /etc/systemd/system/.xmrig.service.XXXXXX)"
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
} > "$service_tmp"
chmod 644 "$service_tmp"
mv -f -- "$service_tmp" /etc/systemd/system/xmrig.service

api_url="$(conf_value "$CONF" api_url)"
if [[ "$api_url" == *"/r/"*"/api"* ]]; then
  reporter_tmp="$(mktemp /etc/systemd/system/.btcpuzzle-reporter.service.XXXXXX)"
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
    printf 'Environment=XMRIG_CONFIG=%s/config.json\n' "$XMRIG_DIR"
    printf 'Environment=XMRIG_WRITER=%s/config-writer.sh\n' "$XMRIG_DIR"
    printf 'ExecStart=/bin/bash %s/btcpuzzle-reporter.sh\n' "$INSTALL_DIR"
    printf 'Restart=on-failure\n'
    printf 'RestartSec=30\n\n'
    printf '[Install]\n'
    printf 'WantedBy=multi-user.target\n'
  } > "$reporter_tmp"
  chmod 644 "$reporter_tmp"
  mv -f -- "$reporter_tmp" /etc/systemd/system/btcpuzzle-reporter.service
  systemctl enable btcpuzzle-reporter.service >/dev/null 2>&1 || true
fi

systemctl daemon-reload

if [[ "$FROM_AGENT" != "1" ]]; then
  if systemctl is-enabled --quiet btcpuzzle-reporter.service 2>/dev/null; then
    systemctl restart btcpuzzle-reporter.service >/dev/null 2>&1 || true
  fi
fi

printf 'agent-version=%s\n' "$version"
