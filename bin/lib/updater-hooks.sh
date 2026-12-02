# bin/lib/updater-hooks.sh — per-app custom logic referenced from updaters.d/*.conf
# via pre_resolve / current_hook / post_install / hook keys.
# Sourced by bin/update after lib/updater.sh. UP_CHECK, UP_FORCE and UP_EXTRA
# are set by the dispatcher before any hook runs.

# --- espanso ---------------------------------------------------------------

# Picks the wayland/x11 build (--wayland/--x11 in UP_EXTRA, env ESPANSO_BACKEND,
# else the session type) and sets pkg / asset_regex / version_match from it.
espanso_pre_resolve() {
  local a
  BACKEND=""
  for a in ${UP_EXTRA[@]+"${UP_EXTRA[@]}"}; do
    case "$a" in
      --wayland) BACKEND=wayland ;;
      --x11)     BACKEND=x11 ;;
    esac
  done
  [[ -z "$BACKEND" ]] && BACKEND="${ESPANSO_BACKEND:-}"
  if [[ -z "$BACKEND" ]]; then
    case "${XDG_SESSION_TYPE:-wayland}" in
      x11) BACKEND=x11 ;;
      *)   BACKEND=wayland ;;
    esac
  fi
  pkg="espanso-${BACKEND}"
  asset_regex="^espanso-debian-${BACKEND}-${DEB_ARCH}\\.deb$"
  version_match=loose
  up_log "Espanso backend: ${BACKEND} (package: ${pkg})"
}

# dpkg version of espanso-<backend>, falling back to the legacy "espanso" pkg.
espanso_current() {
  local v
  v=$(up_dpkg_current "espanso-${BACKEND}")
  [[ -z "$v" ]] && v=$(up_dpkg_current espanso)
  printf '%s' "$v"
}

# setcap is lost when the binary is replaced, so re-apply on every real run.
espanso_ensure_runtime() {
  local bin
  bin=$(command -v espanso) || { up_err "espanso binary not found in PATH"; return 1; }

  # Runtime dep for clipboard-based fallback injection on Wayland.
  sudo apt-get update -qq
  sudo apt-get install -y wl-clipboard

  sudo setcap "cap_dac_override+p" "$bin"
  if [[ "$(getcap "$bin")" != *cap_dac_override* ]]; then
    up_err "setcap failed on $bin"
    return 1
  fi
  up_info "Capability set: $(getcap "$bin")"

  espanso service register 2>/dev/null || up_info "(service already registered)"
  if espanso status 2>/dev/null | grep -q running; then
    espanso restart
  else
    espanso start
  fi
  espanso status
}

# --- antigravity -----------------------------------------------------------
# Full custom updater for the /opt/antigravity tarball install. Uses conf vars
# install_dir, product_json, download_page. Honors UP_CHECK / UP_FORCE.

antigravity_current_version() {
  if [[ -f "$product_json" ]]; then
    python3 -c "import json; print(json.load(open('$product_json')).get('ideVersion', 'unknown'))" 2>/dev/null || echo unknown
  else
    echo none
  fi
}

# Scrape the official download page; prints "<version>\t<url>".
antigravity_resolve() {
  local arch_key
  case "$ARCH" in
    x86_64)  arch_key=linux-x64 ;;
    aarch64) arch_key=linux-arm ;;
  esac
  python3 - "$download_page" "$arch_key" <<'PY'
import re, sys, urllib.request
url, arch_key = sys.argv[1], sys.argv[2]
req = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
html = urllib.request.urlopen(req, timeout=15).read().decode('utf-8', 'replace')
pattern = rf'https://[^\s"\'<>]+/{re.escape(arch_key)}/Antigravity(?:%20|\+)IDE\.tar\.gz'
matches = list(set(re.findall(pattern, html)))
if not matches:
    sys.stderr.write("Could not find Antigravity IDE download URL on page.\n")
    sys.exit(1)
download_url = matches[0]
m = re.search(r'/stable/([^/]+)/', download_url) or re.search(r'/([^/]+)/' + re.escape(arch_key), download_url)
print(f"{m.group(1) if m else 'latest'}\t{download_url}")
PY
}

antigravity_latest() { antigravity_resolve | cut -f1; }

antigravity_update() {
  local current latest_ver latest_short url resolved tmp archive extracted newver confirm
  current=$(antigravity_current_version)
  up_log "Currently installed Antigravity version: $current"

  up_log "Checking latest release on $download_page..."
  resolved=$(antigravity_resolve) || { up_err "Failed to resolve latest Antigravity download."; return 1; }
  latest_ver=$(printf '%s' "$resolved" | cut -f1)
  url=$(printf '%s' "$resolved" | cut -f2)
  latest_short=${latest_ver%%-*}
  up_log "Latest available version: $latest_ver"

  if [[ "$UP_CHECK" -eq 1 ]]; then
    if [[ "$current" == "$latest_short"* || "$current" == "$latest_ver" ]]; then
      up_log "Antigravity is already up to date ($current)."
    else
      up_log "Update available: $current -> $latest_ver"
    fi
    return 0
  fi
  if [[ "$UP_FORCE" -eq 0 ]] && { [[ "$current" == "$latest_short"* || "$current" == "$latest_ver" ]]; }; then
    up_log "Antigravity is already up to date ($current). Use --force to reinstall."
    return 0
  fi

  if pgrep -f antigravity-ide >/dev/null 2>&1; then
    read -r -p "Antigravity is currently running. Continue? [y/N] " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { up_log "Update aborted."; return 0; }
  fi

  tmp=$(up_mktmp antigravity-update)
  archive="$tmp/Antigravity-IDE.tar.gz"
  up_log "Downloading $url..."
  up_download "$url" "$archive" || { up_err "Download failed."; return 1; }
  tar -xzf "$archive" -C "$tmp"

  if [[ -d "$tmp/Antigravity IDE" ]]; then
    extracted="$tmp/Antigravity IDE"
  elif [[ -d "$tmp/Antigravity-x64" ]]; then
    extracted="$tmp/Antigravity-x64"
  else
    extracted=$(find "$tmp" -mindepth 1 -maxdepth 2 -type f \( -name antigravity-ide -o -name chrome-sandbox \) -printf '%h\n' | head -n 1)
  fi
  [[ -n "$extracted" && -d "$extracted" ]] || { up_err "Could not locate extracted Antigravity directory."; return 1; }

  up_log "Installing to $install_dir..."
  sudo mkdir -p "$(dirname "$install_dir")"
  if [[ -d "$install_dir" ]]; then
    sudo rm -rf "${install_dir}.bak"
    sudo mv "$install_dir" "${install_dir}.bak"
  fi
  sudo mv "$extracted" "$install_dir"
  sudo chown -R "$(id -u -n):$(id -g -n)" "$install_dir"
  if [[ -f "$install_dir/chrome-sandbox" ]]; then
    sudo chown root:root "$install_dir/chrome-sandbox"
    sudo chmod 4755 "$install_dir/chrome-sandbox"
  fi
  if [[ -f "$install_dir/antigravity-ide" && ! -e "$install_dir/antigravity" ]]; then
    ln -s "$install_dir/antigravity-ide" "$install_dir/antigravity"
  fi
  if [[ -f "$install_dir/bin/antigravity-ide" && ! -e "$install_dir/bin/antigravity" ]]; then
    ln -s "$install_dir/bin/antigravity-ide" "$install_dir/bin/antigravity"
  fi
  [[ -d "${install_dir}.bak" ]] && sudo rm -rf "${install_dir}.bak"

  newver=$(antigravity_current_version)
  up_log "Successfully updated Antigravity to version $newver ($install_dir/antigravity-ide)"
}
