#!/usr/bin/env bash
# Updates and starts the official XMRig static Linux build.
set -Eeuo pipefail

REPO="xmrig/xmrig"
RELEASE_BASE="https://github.com/${REPO}/releases/download"
LATEST_URL="https://github.com/${REPO}/releases/latest"

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '%s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: xmrig-launcher.sh [options] [xmrig arguments...]

Checks GitHub for the latest official XMRig release, verifies SHA-256, caches
the binary by version, and starts it with the supplied arguments.

Options:
  --update-only   Download/verify the latest version and exit
  --prepare-config Regenerate config.json from hardware detection before starting
  --tag TAG       Use a specific release tag (env: XMRIG_TAG)
  -h, --help      Show this help

Environment:
  XMRIG_HOME      Runtime directory (default: /opt/xmrig)
  XMRIG_TAG       Pin a release tag; omit to use latest
EOF
}

UPDATE_ONLY=0
PREPARE_CONFIG=0
TAG="${XMRIG_TAG:-}"
CLIENT_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update-only) UPDATE_ONLY=1; shift ;;
    --prepare-config) PREPARE_CONFIG=1; shift ;;
    --tag)
      [[ $# -ge 2 ]] || die "--tag requires a value"
      TAG="$2"
      shift 2
      ;;
    --tag=*) TAG="${1#*=}"; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; while [[ $# -gt 0 ]]; do CLIENT_ARGS+=("$1"); shift; done ;;
    *) CLIENT_ARGS+=("$1"); shift ;;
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

for cmd in curl tar sha256sum awk grep sed find install; do
  command -v "$cmd" >/dev/null 2>&1 || die "Missing required command: $cmd"
done

XMRIG_HOME="${XMRIG_HOME:-/opt/xmrig}"
[[ -n "$XMRIG_HOME" && "$XMRIG_HOME" != "/" ]] || die "Refusing to use an empty or root XMRIG_HOME."
mkdir -p -- "$XMRIG_HOME"
XMRIG_HOME="$(cd -- "$XMRIG_HOME" && pwd)"
VERSIONS_DIR="$XMRIG_HOME/versions"
CACHE_DIR="$XMRIG_HOME/cache"
mkdir -p -- "$VERSIONS_DIR" "$CACHE_DIR"
chmod 700 "$XMRIG_HOME" 2>/dev/null || true

resolve_latest() {
  local effective tag
  effective="$(curl -fsSLI --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 30 \
    -o /dev/null -w '%{url_effective}' "$LATEST_URL")" || return 1
  tag="${effective##*/}"
  [[ "$tag" =~ ^v[0-9][0-9A-Za-z._-]*$ ]] || return 1
  printf '%s\n' "$tag"
}

read_current_tag() {
  if [[ -s "$XMRIG_HOME/current-version" ]]; then
    local tag
    tag="$(tr -d '[:space:]' < "$XMRIG_HOME/current-version")"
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
    if [[ -n "$CUR" && -x "$VERSIONS_DIR/$CUR/xmrig" ]]; then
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
  local asset="xmrig-${ver}-linux-static-x64.tar.gz"
  local target_dir="$VERSIONS_DIR/$tag"
  local binary="$target_dir/xmrig"

  if [[ -x "$binary" ]]; then
    return 0
  fi

  local cache_dir="$CACHE_DIR/$tag"
  local sums="$cache_dir/SHA256SUMS"
  local archive="$cache_dir/$asset"
  local extract_dir="$cache_dir/extract.$$"
  mkdir -p -- "$cache_dir"
  rm -rf -- "$extract_dir"

  info "Downloading XMRig $tag ($asset)..."
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 600 --remove-on-error \
    -o "$sums" "$RELEASE_BASE/$tag/SHA256SUMS" \
    || die "Failed to download SHA256SUMS for $tag"
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 600 --remove-on-error \
    -o "$archive" "$RELEASE_BASE/$tag/$asset" \
    || die "Failed to download $asset for $tag"

  local expected actual
  expected="$(tr -d '\r' < "$sums" | awk -v name="$asset" '{ n=$2; sub(/^[*]/, "", n); if (n == name) { print $1; exit } }')"
  [[ -n "$expected" ]] || die "No checksum entry for $asset in SHA256SUMS"
  actual="$(sha256sum "$archive" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    rm -f -- "$archive" "$sums"
    die "SHA-256 mismatch for $asset (got $actual, expected $expected)"
  fi
  info "SHA-256 OK: $asset"

  mkdir -p -- "$extract_dir"
  tar -xzf "$archive" -C "$extract_dir" || die "Failed to extract $asset"
  local extracted
  extracted="$(find "$extract_dir" -type f -name xmrig -perm -u+x | head -n 1 || true)"
  [[ -n "$extracted" ]] || die "xmrig binary not found in $asset"
  mkdir -p -- "$target_dir"
  install -m 755 "$extracted" "$binary"
  rm -rf -- "$extract_dir"
  info "XMRig $tag ready: $binary"
}

ensure_version "$TAG"
printf '%s\n' "$TAG" > "$XMRIG_HOME/current-version"
chmod 600 "$XMRIG_HOME/current-version" 2>/dev/null || true

if [[ "$UPDATE_ONLY" -eq 1 ]]; then
  exit 0
fi

if [[ "$PREPARE_CONFIG" -eq 1 && -x "$XMRIG_HOME/config-writer.sh" ]]; then
  "$XMRIG_HOME/config-writer.sh"
fi

exec "$VERSIONS_DIR/$TAG/xmrig" "${CLIENT_ARGS[@]}"
