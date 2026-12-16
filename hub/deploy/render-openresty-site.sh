#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
DOMAIN=""
CERT=""
KEY=""
OUTPUT=""

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./render-openresty-site.sh --domain HOST --cert FILE --key FILE --output FILE

Renders deploy/openresty-site.conf.template with the TLS certificate paths.
Reload OpenResty through 1Panel or the service that manages it afterwards.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain) DOMAIN="${2:-}"; shift 2 ;;
    --cert) CERT="${2:-}"; shift 2 ;;
    --key) KEY="${2:-}"; shift 2 ;;
    --output) OUTPUT="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option: $1" ;;
  esac
done

[[ -n "$DOMAIN" && -n "$CERT" && -n "$KEY" && -n "$OUTPUT" ]] || {
  usage >&2
  die "--domain, --cert, --key and --output are required"
}
[[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]] || die "Invalid domain"
[[ -f "$SCRIPT_DIR/openresty-site.conf.template" ]] || die "Template missing"

tmp="$(mktemp "${OUTPUT}.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
sed \
  -e "s|__DOMAIN__|$DOMAIN|g" \
  -e "s|__SSL_CERT__|$CERT|g" \
  -e "s|__SSL_KEY__|$KEY|g" \
  "$SCRIPT_DIR/openresty-site.conf.template" > "$tmp"
install -m 644 "$tmp" "$OUTPUT"
trap - EXIT
printf 'Wrote %s\n' "$OUTPUT"
