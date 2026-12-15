#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PRESET_FILE="$SCRIPT_DIR/preset/pool.preset.conf.gpg"
ORIG_ARGS=("$@")

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*" >&2
}

if [[ "$EUID" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    exec sudo -E bash "$0" "${ORIG_ARGS[@]}"
  fi
  die "Run this script as root (sudo)."
fi

[[ -f "$PRESET_FILE" ]] || die "Encrypted preset not found: $PRESET_FILE"
[[ -x "$SCRIPT_DIR/install-debian.sh" ]] || die "install-debian.sh not found or not executable in $SCRIPT_DIR"

if ! command -v gpg >/dev/null 2>&1; then
  info "Installing gnupg for preset decryption..."
  apt-get update -y >/dev/null
  apt-get install -y gnupg >/dev/null
fi

tmp_dir="$(mktemp -d /tmp/btcpuzzle-preset.XXXXXX)"
chmod 700 "$tmp_dir"
trap 'rm -rf -- "$tmp_dir"' EXIT
plain="$tmp_dir/pool.preset.conf"
ok=0

if [[ -n "${BTCPUZZLE_PRESET_PASSPHRASE:-}" ]]; then
  if printf '%s' "$BTCPUZZLE_PRESET_PASSPHRASE" | gpg --batch --yes --quiet \
      --pinentry-mode loopback --passphrase-fd 0 --output "$plain" --decrypt "$PRESET_FILE"; then
    ok=1
  fi
else
  for attempt in 1 2 3; do
    read -rsp "Preset passphrase: " pass
    echo >&2
    if printf '%s' "$pass" | gpg --batch --yes --quiet \
        --pinentry-mode loopback --passphrase-fd 0 --output "$plain" --decrypt "$PRESET_FILE"; then
      ok=1
      unset pass
      break
    fi
    unset pass
    info "Wrong passphrase or corrupted preset (attempt $attempt/3)."
  done
fi

unset BTCPUZZLE_PRESET_PASSPHRASE
[[ "$ok" -eq 1 ]] || die "Could not decrypt preset: $PRESET_FILE"
[[ -s "$plain" ]] || die "Decrypted preset is empty."
chmod 600 "$plain"

"$SCRIPT_DIR/install-debian.sh" --preset "$plain" "$@"
