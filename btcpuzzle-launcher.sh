#!/usr/bin/env bash
set -Eeuo pipefail

REPO="ilkerccom/btcpuzzle-v2"
RELEASE_BASE="https://github.com/${REPO}/releases/download"
LATEST_URL="https://github.com/${REPO}/releases/latest"
MINISIGN_PUBKEY="RWQKmbP3AC+1IGbzvf+7JDKWBNpxusGpSyK6xNeGludg0C86BWlg3qQN"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: btcpuzzle-launcher.sh [options] [client arguments...]

Checks GitHub for the latest official btcpuzzle v2 release, verifies it,
caches it by version, and starts it with the persistent pool.conf.

Options:
  --update-only       Download/verify the latest version and exit (do not run)
  --prepare-only      Alias for --update-only
  --tag <tag>         Use a specific tag, e.g. v2.0.2 (env: BTCPUZZLE_TAG)
  -h, --help          Show this help

Environment:
  BTCPUZZLE_HOME      Data directory (default: ${XDG_DATA_HOME:-~/.local/share}/btcpuzzle)
  BTCPUZZLE_CONFIG    Config file (default: $BTCPUZZLE_HOME/pool.conf)
  BTCPUZZLE_TAG       Pin a release tag; omit to use the latest release
  BTCPUZZLE_PROXY     Optional proxy for downloads and the client (requires proxychains4).
                      Supported: http://host:port, socks5://host:port,
                      socks5h://host:port, socks://host:port, with optional user:pass@.
                      HTTPS-to-proxy is not supported; use TUN mode for that.

All other arguments are passed to the btcpuzzle client, for example:
  btcpuzzle-launcher.sh --plain
  btcpuzzle-launcher.sh benchmark --backend cpu --threads 8 --seconds 15
  btcpuzzle-launcher.sh selftest --backend cpu --threads 8 --bits 28
EOF
}

UPDATE_ONLY=0
TAG="${BTCPUZZLE_TAG:-}"
CLIENT_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update-only|--prepare-only)
      UPDATE_ONLY=1
      shift
      ;;
    --tag)
      [[ $# -ge 2 ]] || die "--tag requires a value"
      TAG="$2"
      shift 2
      ;;
    --tag=*)
      TAG="${1#*=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [[ $# -gt 0 ]]; do
        CLIENT_ARGS+=("$1")
        shift
      done
      ;;
    *)
      CLIENT_ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ -n "$TAG" && "$TAG" != v* ]]; then
  TAG="v$TAG"
fi
if [[ -n "$TAG" && ! "$TAG" =~ ^v[0-9][0-9A-Za-z._-]*$ ]]; then
  die "Invalid release tag: $TAG"
fi

[[ "$(uname -s)" == "Linux" ]] || die "This launcher supports Linux/Debian only."
case "$(uname -m)" in
  x86_64|amd64) ;;
  *) die "Official Linux builds are x64 only; detected architecture: $(uname -m)" ;;
esac

for cmd in curl tar sha256sum awk grep sed find; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing required command: $cmd"
done

DATA_DIR="${BTCPUZZLE_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/btcpuzzle}"
[[ -n "$DATA_DIR" && "$DATA_DIR" != "/" ]] || die "Refusing to use an empty or root data directory."
mkdir -p -- "$DATA_DIR"
DATA_DIR="$(cd -- "$DATA_DIR" && pwd)"

if [[ -n "${BTCPUZZLE_CONFIG:-}" ]]; then
  CONFIG_PATH="$BTCPUZZLE_CONFIG"
  if [[ "$CONFIG_PATH" != /* ]]; then
    CONFIG_PATH="$(pwd)/$CONFIG_PATH"
  fi
else
  CONFIG_PATH="$DATA_DIR/pool.conf"
fi

VERSIONS_DIR="$DATA_DIR/versions"
CACHE_DIR="$DATA_DIR/cache"
mkdir -p -- "$VERSIONS_DIR" "$CACHE_DIR"

PROXY="${BTCPUZZLE_PROXY:-}"
PROXY_CONF=""
if [[ -n "$PROXY" ]]; then
  command -v proxychains4 >/dev/null 2>&1 \
    || die "BTCPUZZLE_PROXY is set but proxychains4 is missing. Install it with: apt-get install -y proxychains4"
  [[ "$PROXY" =~ ^(http|socks|socks5|socks5h):// ]] \
    || die "Unsupported BTCPUZZLE_PROXY scheme. Use http://, socks5://, socks5h:// or socks://."

  proxy_scheme="${PROXY%%://*}"
  proxy_rest="${PROXY#*://}"
  proxy_creds=""
  if [[ "$proxy_rest" == *@* ]]; then
    proxy_creds="${proxy_rest%@*}"
    proxy_rest="${proxy_rest##*@}"
  fi
  proxy_rest="${proxy_rest%/}"
  [[ "$proxy_rest" == *:* ]] || die "BTCPUZZLE_PROXY must include host:port."
  proxy_host="${proxy_rest%:*}"
  proxy_port="${proxy_rest##*:}"
  [[ -n "$proxy_host" && "$proxy_host" != *:* ]] \
    || die "BTCPUZZLE_PROXY must use an IPv4 address or hostname."
  [[ "$proxy_port" =~ ^[0-9]+$ ]] && (( proxy_port >= 1 && proxy_port <= 65535 )) \
    || die "Invalid port in BTCPUZZLE_PROXY."

  case "$proxy_scheme" in
    http) proxy_pc_type="http" ;;
    socks|socks5|socks5h) proxy_pc_type="socks5" ;;
  esac

  PROXY_CONF="$DATA_DIR/proxychains.conf"
  (
    umask 077
    {
      printf 'strict_chain\n'
      printf 'proxy_dns\n'
      printf 'tcp_read_time_out 15000\n'
      printf 'tcp_connect_time_out 8000\n'
      printf '[ProxyList]\n'
      if [[ -n "$proxy_creds" ]]; then
        [[ "$proxy_creds" == *:* ]] || die "Proxy credentials must use user:pass@host:port."
        printf '%s %s %s %s %s\n' "$proxy_pc_type" "$proxy_host" "$proxy_port" \
          "${proxy_creds%%:*}" "${proxy_creds#*:}"
      else
        printf '%s %s %s\n' "$proxy_pc_type" "$proxy_host" "$proxy_port"
      fi
    } > "$PROXY_CONF"
  )
  chmod 600 "$PROXY_CONF" 2>/dev/null || true

  # curl honors these variables for GitHub release checks and downloads.
  # The official client ignores proxy environment variables, so the client
  # itself is launched through proxychains4 below.
  curl_proxy_url="$PROXY"
  if [[ "$proxy_scheme" == "socks" ]]; then
    curl_proxy_url="socks5h://${PROXY#*://}"
  fi
  export http_proxy="$curl_proxy_url" https_proxy="$curl_proxy_url"
  export HTTP_PROXY="$curl_proxy_url" HTTPS_PROXY="$curl_proxy_url"
  info "Proxy enabled for launcher downloads and client: $proxy_scheme://$proxy_host:$proxy_port"
fi

resolve_latest() {
  local effective tag
  effective="$(curl -fsSLI --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 30 \
    -o /dev/null -w '%{url_effective}' "$LATEST_URL")" || return 1
  tag="${effective##*/}"
  [[ "$tag" =~ ^v[0-9][0-9A-Za-z._-]*$ ]] || return 1
  printf '%s\n' "$tag"
}

read_current_tag() {
  if [[ -s "$DATA_DIR/current-version" ]]; then
    local tag
    tag="$(tr -d '[:space:]' < "$DATA_DIR/current-version")"
    if [[ "$tag" =~ ^v[0-9][0-9A-Za-z._-]*$ ]]; then
      printf '%s\n' "$tag"
      return 0
    fi
  fi
  return 1
}

if [[ -z "$TAG" ]]; then
  if ! TAG="$(resolve_latest)"; then
    CUR="$(read_current_tag || true)"
    if [[ -n "$CUR" && -x "$VERSIONS_DIR/$CUR/btcpuzzle" ]]; then
      info "WARN: Could not query GitHub for the latest release; using installed $CUR."
      TAG="$CUR"
    else
      die "Could not query GitHub for the latest release and no installed version is available."
    fi
  fi
fi

ensure_version() {
  local tag="$1"
  local ver="${tag#v}"
  local asset="btcpuzzle-${ver}-linux-x64.tar.gz"
  local target_dir="$VERSIONS_DIR/$tag"
  local binary="$target_dir/btcpuzzle"

  if [[ -x "$binary" ]]; then
    return 0
  fi

  local cache_dir="$CACHE_DIR/$tag"
  local sums="$cache_dir/SHA256SUMS.txt"
  local archive="$cache_dir/$asset"
  local signature="$cache_dir/SHA256SUMS.txt.minisig"
  mkdir -p -- "$cache_dir"

  info "Downloading btcpuzzle $tag ($asset)..."
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 600 --remove-on-error \
    -o "$sums" "$RELEASE_BASE/$tag/SHA256SUMS.txt" \
    || die "Failed to download SHA256SUMS.txt for $tag"
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 600 --remove-on-error \
    -o "$archive" "$RELEASE_BASE/$tag/$asset" \
    || die "Failed to download $asset for $tag"

  local expected actual
  expected="$(tr -d '\r' < "$sums" | awk -v name="$asset" '$2 == name { print $1; exit }')"
  [[ -n "$expected" ]] || die "No checksum entry for $asset in SHA256SUMS.txt"
  actual="$(sha256sum "$archive" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    rm -f -- "$archive" "$sums"
    die "SHA-256 mismatch for $asset (got $actual, expected $expected)"
  fi
  info "SHA-256 OK: $asset"

  if command -v minisign >/dev/null 2>&1; then
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 --remove-on-error \
      -o "$signature" "$RELEASE_BASE/$tag/SHA256SUMS.txt.minisig" \
      || die "Failed to download SHA256SUMS.txt.minisig for $tag"
    minisign -Vm "$sums" -P "$MINISIGN_PUBKEY" >/dev/null 2>&1 \
      || die "minisign signature verification failed for $tag"
    info "minisign signature OK"
  else
    info "minisign not installed; SHA-256 verified. Install minisign for signature checking."
  fi

  local tmp="$VERSIONS_DIR/.tmp-${tag}-$$"
  mkdir -p -- "$tmp"
  if ! tar -xzf "$archive" -C "$tmp"; then
    rm -rf -- "$tmp"
    die "Failed to extract $asset"
  fi

  local found src_dir
  found="$(find "$tmp" -type f -name btcpuzzle -print -quit)"
  if [[ -z "$found" ]]; then
    rm -rf -- "$tmp"
    die "btcpuzzle executable not found in $asset"
  fi
  src_dir="$(dirname -- "$found")"
  chmod +x "$found"

  if [[ -e "$target_dir" ]]; then
    rm -rf -- "$tmp"
    die "Version directory exists but is incomplete: $target_dir. Remove it and retry."
  fi

  mv -- "$src_dir" "$target_dir"
  rm -rf -- "$tmp"
  [[ -x "$binary" ]] || die "Installation incomplete: $binary"
}

ensure_version "$TAG"
BINARY="$VERSIONS_DIR/$TAG/btcpuzzle"

printf '%s\n' "$TAG" > "$DATA_DIR/current-version.tmp"
mv -f -- "$DATA_DIR/current-version.tmp" "$DATA_DIR/current-version"

if [[ "$UPDATE_ONLY" -eq 1 ]]; then
  printf 'btcpuzzle %s ready: %s\n' "$TAG" "$BINARY"
  exit 0
fi

if [[ ! -f "$CONFIG_PATH" ]]; then
  mkdir -p -- "$(dirname -- "$CONFIG_PATH")"
  if [[ -f "$SCRIPT_DIR/pool.conf.example" ]]; then
    cp -- "$SCRIPT_DIR/pool.conf.example" "$CONFIG_PATH"
  else
    cat > "$CONFIG_PATH" <<'EOF'
# btcpuzzle.info client v2 configuration
user_token=YOUR_MINER_TOKEN
worker_name=rig1
target_puzzle=71
devices=all
backend=cpu
gpu_mode=separate
cpu_threads=0
public_key=
telegram_token=
telegram_chat_id=
api_share_url=
save_key=false
custom_range=none
EOF
  fi
  chmod 600 "$CONFIG_PATH" 2>/dev/null || true
  info "First run: created configuration template at:"
  info "  $CONFIG_PATH"
  info "Edit it, fill in user_token and any notification settings, then run this launcher again."
  exit 2
fi

chmod 600 "$CONFIG_PATH" 2>/dev/null || true

conf_value() {
  local key="$1" line
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" -- "$CONFIG_PATH" | tail -n 1 || true)"
  if [[ -z "$line" ]]; then
    return 0
  fi
  printf '%s' "${line#*=}" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

TOKEN_VALUE="$(conf_value user_token)"
if [[ -z "$TOKEN_VALUE" || "$TOKEN_VALUE" == *"YOUR_MINER_TOKEN"* || "$TOKEN_VALUE" == *"PASTE_"* ]]; then
  die "user_token is not set in $CONFIG_PATH. Fill in the miner token from your btcpuzzle.info account."
fi

TG_TOKEN="$(conf_value telegram_token)"
TG_CHAT="$(conf_value telegram_chat_id)"
if [[ ( -n "$TG_TOKEN" && -z "$TG_CHAT" ) || ( -z "$TG_TOKEN" && -n "$TG_CHAT" ) ]]; then
  die "Telegram notifications require both telegram_token and telegram_chat_id in $CONFIG_PATH."
fi

WEBHOOK="$(conf_value api_share_url)"
if [[ -n "$WEBHOOK" && "$WEBHOOK" != https://* && "$WEBHOOK" != http://localhost* && "$WEBHOOK" != http://127.0.0.1* ]]; then
  die "api_share_url must start with https:// (http:// is accepted only for localhost/127.0.0.1)."
fi

info "Starting btcpuzzle $TAG"
cd -- "$DATA_DIR"
if [[ -n "$PROXY_CONF" ]]; then
  if [[ ${#CLIENT_ARGS[@]} -gt 0 ]]; then
    exec proxychains4 -q -f "$PROXY_CONF" "$BINARY" --config "$CONFIG_PATH" "${CLIENT_ARGS[@]}"
  else
    exec proxychains4 -q -f "$PROXY_CONF" "$BINARY" --config "$CONFIG_PATH"
  fi
elif [[ ${#CLIENT_ARGS[@]} -gt 0 ]]; then
  exec "$BINARY" --config "$CONFIG_PATH" "${CLIENT_ARGS[@]}"
else
  exec "$BINARY" --config "$CONFIG_PATH"
fi
