#!/bin/bash
# Pack extension/ into crx/omarchy-webapp-theme.crx for Google Chrome on Linux.
#
# Google Chrome ignores --load-extension, so it loads the extension via a
# signed CRX registered under /usr/share/google-chrome/extensions/<id>.json.
# Run this after editing extension/ (with extension/manifest.json's version
# bumped, since Chrome only upgrades an external_crx when external_version
# increases).
#
# Usage:
#   ./scripts/pack-crx.sh [--force] [path/to/key.pem | op://vault/item/field]
#
# If no key path is given, reads $OMARCHY_WEBAPP_THEME_KEY. Supports a local
# .pem file or a 1Password op:// reference (read into a mode-0700 temp dir and
# removed on exit). The private key MUST match the public "key" in
# extension/manifest.json so the CRX keeps the pinned extension ID
# (egagnaecglnnmbbnpbbccgajinplhckp) that the native-messaging host manifests
# allow.

set -euo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
EXT_DIR="$REPO/extension"
CRX_DIR="$REPO/crx"
CRX_OUT="$CRX_DIR/omarchy-webapp-theme.crx"

FORCE=0
KEY_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
  --force) FORCE=1 ;;
  -h | --help)
    sed -n '2,16p' "$0"
    exit 0
    ;;
  -*)
    echo "Unknown option: $1" >&2
    exit 2
    ;;
  *)
    if [[ -n $KEY_PATH ]]; then
      echo "Unexpected argument: $1" >&2
      exit 2
    fi
    KEY_PATH="$1"
    ;;
  esac
  shift
done

KEY_PATH="${KEY_PATH:-${OMARCHY_WEBAPP_THEME_KEY:-}}"
if [[ -z $KEY_PATH ]]; then
  echo "Usage: ./scripts/pack-crx.sh [--force] <path/to/key.pem | op://...>" >&2
  echo "       (or set OMARCHY_WEBAPP_THEME_KEY)" >&2
  exit 2
fi

for tool in openssl jq bsdtar sha256sum base64; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Error: required tool not found: $tool" >&2
    exit 1
  fi
done

PACK_BIN=""
for candidate in google-chrome-stable google-chrome chromium brave brave-origin; do
  if command -v "$candidate" >/dev/null 2>&1; then
    PACK_BIN="$candidate"
    break
  fi
done
if [[ -z $PACK_BIN ]]; then
  echo "Error: need google-chrome-stable, chromium, or brave to pack the CRX" >&2
  exit 1
fi

work=$(mktemp -d)
chmod 700 "$work"
trap 'rm -rf "$work"' EXIT

if [[ $KEY_PATH == op://* ]]; then
  if ! command -v op >/dev/null 2>&1; then
    echo "Error: op:// key reference requires the 1Password CLI (op)" >&2
    exit 1
  fi
  resolved_key="$work/key.pem"
  op read --no-newline --out-file "$resolved_key" "$KEY_PATH" >/dev/null
  chmod 600 "$resolved_key"
  KEY_PATH="$resolved_key"
elif [[ ! -r $KEY_PATH ]]; then
  echo "Error: cannot read signing key: $KEY_PATH" >&2
  exit 1
fi

manifest_id=$(jq -r .key "$EXT_DIR/manifest.json" | base64 -d | sha256sum | cut -c1-32 | tr '0-9a-f' 'a-p')
key_id=$(openssl pkey -in "$KEY_PATH" -pubout -outform DER 2>/dev/null | sha256sum | cut -c1-32 | tr '0-9a-f' 'a-p')

if [[ -z $manifest_id || $key_id != "$manifest_id" ]]; then
  echo "Error: signing key ID ($key_id) does not match extension/manifest.json key ID ($manifest_id)." >&2
  echo "Using a different key would break native-messaging allowed_origins." >&2
  exit 1
fi

stage="$work/omarchy-webapp-theme"
cp -rL "$EXT_DIR" "$stage"
# Chrome refuses --pack-extension when manifest.json still carries "key"; the
# CRX header supplies the public key and Chrome re-injects it on unpack.
jq 'del(.key)' "$EXT_DIR/manifest.json" >"$stage/manifest.json"
version=$(jq -r .version "$stage/manifest.json")

if [[ -f $CRX_OUT && $FORCE -eq 0 ]]; then
  mkdir -p "$work/shipped"
  # bsdtar reads the zip payload past the CRX header via its central directory.
  bsdtar -xf "$CRX_OUT" -C "$work/shipped"
  if diff -rq "$stage" "$work/shipped" >/dev/null; then
    echo "$CRX_OUT is already up to date ($version, $key_id)"
    exit 0
  fi
  shipped_version=$(jq -r .version "$work/shipped/manifest.json")
  if [[ $shipped_version == "$version" ]]; then
    echo "Error: extension/ changed without a version bump (still $version)." >&2
    echo "Chrome won't upgrade an external_crx unless external_version increases." >&2
    echo "Bump version in extension/manifest.json first, or pass --force." >&2
    exit 1
  fi
fi

"$PACK_BIN" --headless=new --no-first-run --user-data-dir="$work/profile" \
  --pack-extension="$stage" --pack-extension-key="$KEY_PATH" >/dev/null 2>&1 || true

if [[ ! -f $stage.crx ]]; then
  echo "Error: $PACK_BIN did not produce $stage.crx" >&2
  exit 1
fi

mkdir -p "$CRX_DIR"
install -m 0644 "$stage.crx" "$CRX_OUT"
size=$(wc -c <"$CRX_OUT")
echo "Packed $CRX_OUT (version $version, id $key_id, $size bytes)"
