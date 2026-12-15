#!/bin/bash
# Wire up the Omarchy Web App Theme extension for the current user: the omarchy
# theme-set hook, the browser --load-extension flag (or Google Chrome external
# extension JSON outside a packaged install), and — outside a packaged install —
# the native-messaging host manifests.
#
# Usage:
#   ./install.sh [--no-flags] [--uninstall]
#
#   --no-flags   Skip browser registration (flags files and Google Chrome's
#                external extension JSON). Use this if you'd rather load the
#                extension by hand via Developer mode.
#   --uninstall  Reverse everything this script installs.
#
# No extension ID argument: extension/manifest.json pins the ID with a "key",
# so it's the same on every machine and is baked into the host manifest.
#
# This same script ships twice: as ./install.sh in a git checkout, and as
# /usr/bin/omarchy-webapp-theme-setup in the AUR package. It figures out which it
# is from its own path, so there's only ever one copy of this logic to maintain.

set -euo pipefail

SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/$(basename -- "${BASH_SOURCE[0]}")"
SHARE_DIR="/usr/share/omarchy-webapp-theme"

REPO="$(dirname -- "$SELF")"

# Decide by what's actually next to us, not by our own filename — a checkout can
# be cloned to any directory, and the package may be installed at the same time.
if [[ -f "$REPO/native-host/omarchy-webapp-theme-host" ]]; then
  # Git checkout: everything lives beside this script, and we own the per-user
  # native-messaging manifests too since there's no package to place them.
  PACKAGED=0
  HOST_SCRIPT="$REPO/native-host/omarchy-webapp-theme-host"
  HOST_TEMPLATE="$REPO/native-host/com.omarchy.webapp_theme.json.template"
  HOOK_SCRIPT="$REPO/hooks/omarchy-webapp-theme"
  EXT_DIR="$REPO/extension"
  CRX_FILE="$REPO/crx/omarchy-webapp-theme.crx"
elif [[ -d $SHARE_DIR ]]; then
  # Packaged: pacman owns the host binary, the system-wide native-messaging
  # manifests under /etc, and Google Chrome's external extension JSON under
  # /usr/share/google-chrome/extensions, so all that's left is per-user wiring.
  PACKAGED=1
  HOST_SCRIPT="/usr/bin/omarchy-webapp-theme-host"
  HOST_TEMPLATE=""
  HOOK_SCRIPT="$SHARE_DIR/hooks/omarchy-webapp-theme"
  EXT_DIR="$SHARE_DIR/extension"
  CRX_FILE="$SHARE_DIR/crx/omarchy-webapp-theme.crx"
else
  echo "Error: can't find the extension files (looked beside $SELF and in $SHARE_DIR)." >&2
  exit 1
fi

HOST_NAME="com.omarchy.webapp_theme"
CHROME_EXT_DIR="${CHROME_EXT_DIR:-/usr/share/google-chrome/extensions}"

# The pinned 32-char extension ID, read back from whichever manifest this mode
# has so it stays single-sourced rather than duplicated here.
pinned_ext_id() {
  local src id
  for src in "${HOST_TEMPLATE:-}" \
    "/etc/opt/chrome/native-messaging-hosts/$HOST_NAME.json" \
    "/etc/chromium/native-messaging-hosts/$HOST_NAME.json"; do
    [[ -n $src && -f $src ]] || continue
    id=$(grep -o 'chrome-extension://[a-p]*' "$src" | head -1 | sed 's|chrome-extension://||')
    if [[ $id =~ ^[a-p]{32}$ ]]; then
      printf '%s' "$id"
      return 0
    fi
  done
  return 1
}

ext_id() {
  pinned_ext_id || printf 'the pinned ID'
}

pinned_ext_key() {
  [[ -f "$EXT_DIR/manifest.json" ]] || return 1
  sed -n 's/.*"key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$EXT_DIR/manifest.json" | head -1
}

PINNED_KEY="$(pinned_ext_key || true)"

json_escape_str() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

sed_escape() {
  printf '%s' "$1" | sed 's/[][\.^$*|]/\\&/g'
}
MARKER="omarchy-webapp-theme"

HOOKS_DIR="$HOME/.config/omarchy/hooks"

DO_FLAGS=1
DO_UNINSTALL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --no-flags) DO_FLAGS=0 ;;
  --uninstall) DO_UNINSTALL=1 ;;
  -h | --help)
    sed -n '2,14p' "$0"
    exit 0
    ;;
  *)
    echo "Unknown argument: $1" >&2
    exit 2
    ;;
  esac
  shift
done

# Every Chromium-family profile root that supports native messaging. Mirrors
# omarchy's own bin/omarchy-install-chromium-copy-url — we write to all of them
# unconditionally so the host is registered whichever browser you end up using.
BROWSER_PROFILE_DIRS=(
  "$HOME/.config/chromium"
  "$HOME/.config/google-chrome"
  "$HOME/.config/google-chrome-beta"
  "$HOME/.config/google-chrome-unstable"
  "$HOME/.config/BraveSoftware/Brave-Browser"
  "$HOME/.config/BraveSoftware/Brave-Browser-Beta"
  "$HOME/.config/BraveSoftware/Brave-Browser-Nightly"
  # Brave Origin is a separate browser, not a Brave channel: its own package
  # (brave-origin-bin), binary, flags conf and profile root. Verified against the
  # stable binary, which stores under BraveSoftware/Brave-Origin and reads
  # system-wide hosts from /etc/chromium and /etc/opt/chrome; beta/nightly follow
  # the same -Beta/-Nightly suffix convention as Brave-Browser.
  "$HOME/.config/BraveSoftware/Brave-Origin"
  "$HOME/.config/BraveSoftware/Brave-Origin-Beta"
  "$HOME/.config/BraveSoftware/Brave-Origin-Nightly"
  "$HOME/.config/microsoft-edge"
  "$HOME/.config/microsoft-edge-dev"
  # Helium stores its profile under the Chromium product name net.imput.helium,
  # not the browser name; the flags conf keeps the browser name (see below).
  "$HOME/.config/net.imput.helium"
)

# Arch's browser launchers read ~/.config/<name>-flags.conf. The conf name doesn't
# map 1:1 onto profile dirs, so this is a separate list — the same one omarchy's
# yt-dlp migration uses (plus Brave Origin's beta/nightly channels), paired with
# the binaries that prove the browser exists.
#
# Detect by BINARY, not profile dir: omarchy's own chromium-extension installers
# mkdir every Chromium profile dir on every machine, so "the dir exists" would be
# true for browsers you've never installed and we'd litter confs for all of them.
#
# Helium (helium-browser-bin) is a Chromium fork wrapped by /usr/bin/helium-browser,
# whose wrapper reads ~/.config/helium-browser-flags.conf and execs the fork —
# so the conf name here is helium-browser while its profile dir is net.imput.helium.
#
# Google Chrome is deliberately NOT in this list: branded Google Chrome ignores
# --load-extension entirely. On Linux it loads our signed CRX via an external
# extension JSON in /usr/share/google-chrome/extensions/ instead (see below).
FLAGS_TARGETS=(
  "chromium:chromium"
  "brave:brave brave-browser"
  "brave-beta:brave-beta brave-browser-beta"
  "brave-nightly:brave-nightly brave-browser-nightly"
  "brave-origin:brave-origin"
  "brave-origin-beta:brave-origin-beta"
  "brave-origin-nightly:brave-origin-nightly"
  "microsoft-edge-stable:microsoft-edge-stable microsoft-edge"
  "helium-browser:helium-browser"
)

CHROME_BINS="google-chrome-stable google-chrome google-chrome-beta google-chrome-unstable"
# Older versions of this script wrote --load-extension into Chrome's flags confs
# before Google Chrome stopped honoring it; strip any leftover entries cleanly.
CHROME_STALE_FLAGS=(chrome google-chrome)

browser_installed() {
  local bin
  for bin in $1; do
    command -v "$bin" >/dev/null 2>&1 && return 0
  done
  return 1
}

# ------------------------------------------------------------ host manifests --

install_host_manifests() {
  local template manifest escaped_host dir count=0
  template=$(<"$HOST_TEMPLATE")
  escaped_host=$(json_escape_str "$HOST_SCRIPT")
  manifest="${template//__HOST_PATH__/$escaped_host}"
  for dir in "${BROWSER_PROFILE_DIRS[@]}"; do
    mkdir -p "$dir/NativeMessagingHosts"
    printf '%s\n' "$manifest" >"$dir/NativeMessagingHosts/$HOST_NAME.json"
    count=$((count + 1))
  done
  echo "  native-messaging host registered in $count profile dir(s)"
}

# In Chromium-family browsers on Linux, per-user manifests under
# ~/.config/<browser>/NativeMessagingHosts/ take precedence over the system-wide
# manifests under /etc/.../native-messaging-hosts/ that the package owns. A
# leftover per-user manifest from an earlier git-checkout ./install.sh (or a
# restored browser profile backup) therefore shadows the package's /etc manifest
# and points at an old or deleted checkout, silently breaking connectNative.
# Remove any per-user manifests when activating the packaged install so the
# system-wide ones actually take effect.
clean_user_host_manifests() {
  local dir count=0
  for dir in "${BROWSER_PROFILE_DIRS[@]}"; do
    if [[ -f "$dir/NativeMessagingHosts/$HOST_NAME.json" ]]; then
      rm -f "$dir/NativeMessagingHosts/$HOST_NAME.json"
      count=$((count + 1))
    fi
  done
  ((count)) && echo "  removed $count stale per-user host manifest(s) shadowing the package"
  return 0
}

remove_host_manifests() {
  local dir file escaped_host count=0 kept=0
  escaped_host=$(json_escape_str "$HOST_SCRIPT")
  for dir in "${BROWSER_PROFILE_DIRS[@]}"; do
    file="$dir/NativeMessagingHosts/$HOST_NAME.json"
    [[ -f $file ]] || continue
    if ! grep -qF "\"$escaped_host\"" "$file"; then
      kept=$((kept + 1))
      continue
    fi
    rm -f "$file"
    count=$((count + 1))
  done
  echo "  removed $count host manifest(s)"
  ((kept)) && echo "  kept $kept host manifest(s) (owned by another install)"
  return 0
}

# --------------------------------------------------------------------- hook --

# Omarchy runs every script in hooks/theme-set.d/ on a theme switch (the .d form
# has been there since Omarchy 3.8, so it's always present on the Omarchy 4+ this
# targets). We symlink our hook in; it SIGUSR1s every running host so the
# extension repaints the instant you switch themes.
install_hook() {
  mkdir -p "$HOOKS_DIR/theme-set.d"
  ln -sfn "$HOOK_SCRIPT" "$HOOKS_DIR/theme-set.d/$MARKER"
  echo "  hook symlinked into hooks/theme-set.d/"
}

remove_hook() {
  local link="$HOOKS_DIR/theme-set.d/$MARKER"
  [[ -L $link || -f $link ]] || return 0

  # Only remove the hook WE installed. A git checkout and the package both use
  # this same marker name but point it at their own tree, so a clone's
  # --uninstall must not delete the symlink a packaged install owns (and vice
  # versa). Getting this wrong is silent and total: the host has no polling
  # fallback, so with no hook there is no SIGUSR1 and themes simply stop
  # updating, while --load-extension and the host manifest still look fine.
  if [[ -L $link ]]; then
    local have want
    have=$(readlink -f "$link" 2>/dev/null || true)
    want=$(readlink -f "$HOOK_SCRIPT" 2>/dev/null || true)
    if [[ -n $have && -n $want && $have != "$want" ]]; then
      echo "  kept hooks/theme-set.d/$MARKER (owned by another install: $have)"
      return 0
    fi
  fi

  rm -f "$link"
  echo "  removed hooks/theme-set.d/$MARKER"
}

# ------------------------------------------------------- legacy (pre-rename) --

# Through 0.2.x this project was "omarchy-slack-theme". Clean up any wiring the
# old name left behind so an upgrade doesn't strand a dead host manifest, hook
# symlink, or --load-extension entry pointing at the old package path.
OLD_HOST_NAME="com.omarchy.slack_theme"
OLD_MARKER="omarchy-slack-theme"
OLD_SHARE_EXT="/usr/share/omarchy-slack-theme/extension"

strip_flag_path() {
  local file="$1" path="$2" escaped
  [[ -f $file ]] || return 1
  grep -qF -- "$path" "$file" || return 1
  escaped=$(sed_escape "$path")
  # Drop the path from the comma list; delete the line if it was the only one.
  sed -i --follow-symlinks \
    -e "s|^\(--load-extension=.*\),$escaped\$|\1|" \
    -e "s|^\(--load-extension=.*\),$escaped,|\1,|" \
    -e "s|^--load-extension=$escaped,|--load-extension=|" \
    -e "\|^--load-extension=$escaped\$|d" \
    "$file"
  # If we created this conf and our line was all it held, don't leave an empty
  # file behind.
  [[ -s $file ]] || rm -f "$file"
  return 0
}

# Match any --load-extension path belonging to an install of this extension
# (packaged, a git checkout — even one that has since been deleted — or a legacy
# omarchy-slack-theme checkout). Unrelated extensions are left alone.
is_our_ext_path() {
  local path="$1"
  [[ $path == "$EXT_DIR" || $path == "$SHARE_DIR/extension" || $path == "$OLD_SHARE_EXT" ]] && return 0
  [[ $path == */omarchy-webapp-theme/extension || $path == */omarchy-slack-theme/extension ]] && return 0
  if [[ -n ${PINNED_KEY:-} && -f "$path/manifest.json" ]] && grep -qF "\"$PINNED_KEY\"" "$path/manifest.json"; then
    return 0
  fi
  return 1
}

# Strip every --load-extension entry in $1 that belongs to us EXCEPT $2 (pass ""
# to strip all of them, e.g. for Google Chrome). Returns 0 if anything changed.
strip_other_ext_paths() {
  local file="$1" keep="${2:-}" line list path cleaned=1
  [[ -f $file ]] || return 1
  local -a stale=()
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == --load-extension=* ]] || continue
    list="${line#--load-extension=}"
    local -a parts=()
    IFS=, read -ra parts <<<"$list"
    for path in "${parts[@]}"; do
      [[ -n $path ]] || continue
      [[ -n $keep && $path == "$keep" ]] && continue
      if is_our_ext_path "$path"; then
        stale+=("$path")
      fi
    done
  done <"$file"
  for path in "${stale[@]}"; do
    if strip_flag_path "$file" "$path"; then
      cleaned=0
    fi
  done
  return "$cleaned"
}

remove_legacy() {
  local dir entry name file cleaned=0
  for dir in "${BROWSER_PROFILE_DIRS[@]}"; do
    [[ -f "$dir/NativeMessagingHosts/$OLD_HOST_NAME.json" ]] || continue
    rm -f "$dir/NativeMessagingHosts/$OLD_HOST_NAME.json"
    cleaned=1
  done
  if [[ -L "$HOOKS_DIR/theme-set.d/$OLD_MARKER" || -f "$HOOKS_DIR/theme-set.d/$OLD_MARKER" ]]; then
    rm -f "$HOOKS_DIR/theme-set.d/$OLD_MARKER"
    cleaned=1
  fi
  for entry in "${FLAGS_TARGETS[@]}"; do
    name="${entry%%:*}"
    strip_flag_path "$HOME/.config/$name-flags.conf" "$OLD_SHARE_EXT" && cleaned=1
  done
  for name in "${CHROME_STALE_FLAGS[@]}"; do
    strip_flag_path "$HOME/.config/$name-flags.conf" "$OLD_SHARE_EXT" && cleaned=1
  done
  ((cleaned)) && echo "  cleaned up old omarchy-slack-theme wiring"
  return 0
}

# ---------------------------------------------------------------- browser flags --

clean_chrome_flags() {
  local name file count=0
  for name in "${CHROME_STALE_FLAGS[@]}"; do
    file="$HOME/.config/$name-flags.conf"
    strip_other_ext_paths "$file" "" && count=$((count + 1))
  done
  ((count)) && echo "  removed obsolete --load-extension from $count Chrome flags file(s)"
  return 0
}

install_flags() {
  local entry name bins file count=0 cleaned=0
  clean_chrome_flags
  for entry in "${FLAGS_TARGETS[@]}"; do
    name="${entry%%:*}"
    bins="${entry#*:}"
    file="$HOME/.config/$name-flags.conf"
    # Only touch a conf that already exists, or one whose browser is installed.
    [[ -f $file ]] || browser_installed "$bins" || continue

    # Drop any --load-extension path left behind by another install (switching
    # between a git checkout and the AUR package, or restoring a backup from a
    # deleted clone). Two copies with the same pinned ID collide, and a missing
    # path pops an error dialog on every launch.
    strip_other_ext_paths "$file" "$EXT_DIR" && cleaned=$((cleaned + 1))

    # If the conf only existed because of a stale entry for a browser that
    # isn't installed here, don't recreate it.
    [[ -f $file ]] || browser_installed "$bins" || continue
    [[ -f $file ]] || : >"$file"

    grep -qF "$EXT_DIR" "$file" && continue
    if grep -q '^--load-extension=' "$file"; then
      sed -i --follow-symlinks "s|^--load-extension=\(.*\)\$|--load-extension=\1,$EXT_DIR|" "$file"
    else
      printf '%s\n' "--load-extension=$EXT_DIR" >>"$file"
    fi
    count=$((count + 1))
  done
  ((cleaned)) && echo "  removed stale --load-extension path from $cleaned browser flags file(s)"
  if ((count)) || ! browser_installed "$CHROME_BINS"; then
    echo "  --load-extension added to $count browser flags file(s)"
  fi
}

remove_flags() {
  local entry name file count=0
  for entry in "${FLAGS_TARGETS[@]}"; do
    name="${entry%%:*}"
    strip_flag_path "$HOME/.config/$name-flags.conf" "$EXT_DIR" && count=$((count + 1))
  done
  for name in "${CHROME_STALE_FLAGS[@]}"; do
    strip_flag_path "$HOME/.config/$name-flags.conf" "$EXT_DIR" && count=$((count + 1))
  done
  echo "  --load-extension removed from $count browser flags file(s)"
}

# ---------------------------------------------- Google Chrome (external_crx) --

# Branded Google Chrome ignores --load-extension, and on Linux it skips the
# per-user External Extensions dir (chromium-only in chrome_paths.cc). Instead
# it reads /usr/share/google-chrome/extensions/<id>.json pointing at a signed
# CRX. A packaged install owns that JSON file directly; a git checkout writes
# it here via sudo/pkexec.
crx_version() {
  local manifest=""
  if command -v bsdtar >/dev/null 2>&1 && [[ -f $CRX_FILE ]]; then
    manifest=$(bsdtar -xOf "$CRX_FILE" manifest.json 2>/dev/null || true)
  fi
  if [[ -z $manifest && -f "$EXT_DIR/manifest.json" ]]; then
    manifest=$(<"$EXT_DIR/manifest.json")
  fi
  printf '%s\n' "$manifest" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1
}

chrome_ext_dir_writable() {
  ((EUID == 0)) && return 0
  local d="$CHROME_EXT_DIR"
  while [[ ! -e $d && $d != "/" ]]; do
    d=$(dirname -- "$d")
  done
  [[ -w $d ]]
}

run_chrome_ext_cmd() {
  local reason="$1"
  shift
  if chrome_ext_dir_writable; then
    "$@"
  elif [[ -t 0 ]]; then
    sudo "$@"
  else
    if command -v omarchy-shell >/dev/null 2>&1; then
      omarchy-shell -q omarchy.polkit expect "$*" "$reason" || true
    fi
    pkexec "$@"
  fi
}

install_chrome_ext() {
  browser_installed "$CHROME_BINS" || return 0
  if ((PACKAGED)); then
    echo "  Google Chrome: registered via $CHROME_EXT_DIR (owned by the package)"
    return 0
  fi

  if [[ ! -f $CRX_FILE ]]; then
    echo "  Google Chrome: skipped — $CRX_FILE not found (run ./scripts/pack-crx.sh <key.pem>," >&2
    echo "                 or load $EXT_DIR unpacked via Developer mode in chrome://extensions)" >&2
    return 0
  fi

  local id ver escaped_crx dest tmp
  id=$(pinned_ext_id) || {
    echo "  Google Chrome: skipped — couldn't read pinned extension ID" >&2
    return 0
  }
  ver=$(crx_version)
  if [[ -z $ver ]]; then
    echo "  Google Chrome: skipped — couldn't read version from $CRX_FILE" >&2
    return 0
  fi

  escaped_crx=$(json_escape_str "$CRX_FILE")
  dest="$CHROME_EXT_DIR/$id.json"
  tmp=$(mktemp)
  printf '{\n  "external_crx": "%s",\n  "external_version": "%s"\n}\n' \
    "$escaped_crx" "$ver" >"$tmp"

  if [[ -f $dest ]] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    echo "  Google Chrome: $dest already up to date (v$ver)"
    return 0
  fi

  if run_chrome_ext_cmd "Register Omarchy Web App Theme for Google Chrome" install -Dm644 "$tmp" "$dest"; then
    echo "  Google Chrome: registered $dest (v$ver)"
  else
    echo "  Google Chrome: failed to write $dest (you can still load $EXT_DIR unpacked in Developer mode)" >&2
  fi
  rm -f "$tmp"
}

remove_chrome_ext() {
  local id dest escaped_crx
  id=$(pinned_ext_id) || return 0
  dest="$CHROME_EXT_DIR/$id.json"
  [[ -f $dest ]] || return 0

  # Same ownership guard as remove_hook(): a git checkout's --uninstall must
  # not delete the JSON owned by a packaged install (and vice versa).
  escaped_crx=$(json_escape_str "$CRX_FILE")
  if ! grep -qF "\"$escaped_crx\"" "$dest"; then
    echo "  kept $dest (owned by another install)"
    return 0
  fi

  if run_chrome_ext_cmd "Remove Omarchy Web App Theme from Google Chrome" rm -f "$dest"; then
    echo "  removed $dest"
  else
    echo "  failed to remove $dest" >&2
  fi
}

# --------------------------------------------------------------------- main --

if ((DO_UNINSTALL)); then
  echo "Uninstalling Omarchy Web App Theme..."
  ((PACKAGED)) || remove_host_manifests
  ((PACKAGED)) || remove_chrome_ext
  remove_hook
  remove_flags
  remove_legacy
  echo
  if ((PACKAGED)); then
    echo "Done. Fully restart your browser, then 'pacman -R omarchy-webapp-theme'"
    echo "to remove the package itself."
  else
    echo "Done. Fully restart your browser to finish."
  fi
  exit 0
fi

# Omarchy 4+ gate. The host reads ~/.local/state/omarchy/current/, which exists
# only on Omarchy 4+ (pre-4 kept it under ~/.config/omarchy/current). Without it
# the host would push a generic fallback instead of your theme and never update,
# so refuse up front rather than silently mis-theme.
if [[ ! -e "$HOME/.local/state/omarchy/current/theme" ]]; then
  echo "Error: this needs Omarchy 4+ — didn't find ~/.local/state/omarchy/current." >&2
  echo "Update Omarchy ('omarchy-update'), then re-run this setup." >&2
  echo "On older Omarchy, install the pre-0.3 release instead." >&2
  exit 1
fi

for f in "$HOST_SCRIPT" "$HOOK_SCRIPT" ${HOST_TEMPLATE:+"$HOST_TEMPLATE"}; do
  [[ -f $f ]] || {
    echo "Error: missing $f" >&2
    exit 1
  }
done
((PACKAGED)) || chmod +x "$HOST_SCRIPT" "$HOOK_SCRIPT" 2>/dev/null || true

echo "Setting up Omarchy Web App Theme..."
remove_legacy
if ((PACKAGED)); then
  clean_user_host_manifests
  echo "  native-messaging host: /etc/{chromium,opt/chrome,opt/edge}/native-messaging-hosts (owned by the package)"
else
  install_host_manifests
fi
install_hook
if ((DO_FLAGS)); then
  install_flags
  install_chrome_ext
else
  echo "  skipped browser registration (--no-flags)"
fi

echo
echo "Done. Now:"
echo "  1. Fully quit your browser (e.g. pkill chrome or pkill brave), don't just close the window."
if ((DO_FLAGS)); then
  echo "  2. If you previously loaded extension/ by hand via Developer mode,"
  echo "     remove it first — it shares the pinned ID $(ext_id)"
  echo "     and only one copy will load."
else
  echo "  2. Load $EXT_DIR unpacked via Developer mode."
fi
echo "  3. Open app.slack.com (or web.whatsapp.com, github.com) and switch omarchy themes."
