#!/usr/bin/env bash
# update-espanso.sh
# Installs/updates Espanso from the latest GitHub release .deb (not tracked by
# any apt repo), then re-applies the /dev/uinput capability and (re)starts the
# systemd user service.
#
# Re-run this after every upgrade: `setcap` is lost when the binary is replaced.

set -euo pipefail

FORCE=0
CHECK_ONLY=0
BACKEND=""   # wayland | x11

while [[ $# -gt 0 ]]; do
  case "$1" in
    -f|--force)   FORCE=1 ;;
    -c|--check)   CHECK_ONLY=1 ;;
    --wayland)    BACKEND=wayland ;;
    --x11)        BACKEND=x11 ;;
    -h|--help)
      echo "Usage: $(basename "$0") [-c|--check] [-f|--force] [--wayland|--x11]"
      echo "  -c, --check    Only report whether an update is available"
      echo "  -f, --force    Reinstall even if already up to date"
      echo "  --wayland      Install the Wayland build (default on Wayland sessions)"
      echo "  --x11          Install the X11 build (default on X11 sessions)"
      echo "Env: ESPANSO_BACKEND=wayland|x11 overrides session auto-detection."
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

case "$(dpkg --print-architecture)" in
  amd64) arch=amd64 ;;
  arm64) arch=arm64 ;;
  *) echo "Unsupported architecture: $(dpkg --print-architecture)" >&2; exit 1 ;;
esac

# Pick the build matching the session (Wayland needs the wayland .deb for
# clipboard-based fallback injection; X11 sessions use the x11 build).
if [[ -z "$BACKEND" ]]; then
  BACKEND="${ESPANSO_BACKEND:-}"
fi
if [[ -z "$BACKEND" ]]; then
  case "${XDG_SESSION_TYPE:-wayland}" in
    x11) BACKEND=x11 ;;
    *)   BACKEND=wayland ;;
  esac
fi

latest=$(curl -fsSL https://api.github.com/repos/espanso/espanso/releases/latest \
  | grep -Po '"tag_name":\s*"\K[^"]+' || true)
if [[ -z "$latest" ]]; then
  echo "Failed to fetch latest Espanso release." >&2
  exit 1
fi
latest_clean=${latest#v}   # dpkg versions have no leading "v"

# The .deb registers as espanso-wayland / espanso-x11 (older installs: espanso).
# Only count the package as installed if dpkg says so (not just config files left behind).
pkg="espanso-${BACKEND}"
current=""
if [[ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null)" == ii* ]]; then
  current=$(dpkg-query -W -f='${Version}' "$pkg")
elif [[ "$(dpkg-query -W -f='${db:Status-Abbrev}' espanso 2>/dev/null)" == ii* ]]; then
  current=$(dpkg-query -W -f='${Version}' espanso)
fi

up_to_date() {
  [[ -n "$current" ]] && { [[ "$current" == "$latest" || "$current" == "$latest_clean" ]] \
    || [[ "$current" == "$latest_clean"-* ]]; }
}

# Grants /dev/input + /dev/uinput access without root and (re)starts the daemon.
# Idempotent, so it also runs when the package is already current (e.g. after a
# manual setcap loss or a reboot).
ensure_runtime() {
  local bin
  bin=$(command -v espanso) || { echo "espanso binary not found in PATH." >&2; return 1; }

  sudo setcap "cap_dac_override+p" "$bin"
  if [[ "$(getcap "$bin")" != *"cap_dac_override"* ]]; then
    echo "setcap failed on $bin" >&2
    return 1
  fi
  echo "Capability set: $(getcap "$bin")"

  espanso service register 2>/dev/null || echo "(service already registered)"
  if espanso status 2>/dev/null | grep -q "running"; then
    espanso restart
  else
    espanso start
  fi
  espanso status
}

if up_to_date && [[ "$FORCE" -eq 0 ]]; then
  if [[ "$CHECK_ONLY" -eq 1 ]]; then
    echo "Espanso is already up to date ($current)."
    exit 0
  fi
  echo "Espanso is already up to date ($current); re-applying capability and service."
  ensure_runtime
  exit 0
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  echo "Update available: ${current:-none} -> $latest"
  exit 0
fi

echo "Updating Espanso: ${current:-none} -> $latest ($BACKEND build, $arch)"
tmp=$(mktemp -d -t espanso-update-XXXXXX)
trap 'rm -rf "$tmp"' EXIT

# Runtime dep for clipboard-based fallback injection on Wayland.
sudo apt-get update -qq
sudo apt-get install -y wl-clipboard

deb="$tmp/espanso-${latest_clean}-${BACKEND}-${arch}.deb"
curl -fL --progress-bar -o "$deb" \
  "https://github.com/espanso/espanso/releases/latest/download/espanso-debian-${BACKEND}-${arch}.deb"

# Guard against a GitHub error page being saved as the .deb.
if ! dpkg-deb --info "$deb" >/dev/null 2>&1; then
  echo "Downloaded file is not a valid .deb (size: $(stat -c%s "$deb") bytes)." >&2
  exit 1
fi
# _apt can't read a 0700 mktemp dir; let it see the file so apt doesn't warn about unsandboxed download.
chmod 755 "$tmp"
chmod 644 "$deb"

sudo apt install -y "$deb"

echo "Espanso is now at $(dpkg-query -W -f='${Version}' "$pkg"): $(espanso --version)"
ensure_runtime
