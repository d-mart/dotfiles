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

# --- herdr-app (GUI) -------------------------------------------------------
# herdr-app ships no GitHub releases; releases.herdr.dev/app/latest.json holds
# {version, core_min, targets: {"linux-x86_64": {url, sha256}, ...}} and the
# tarball contains a herdr-app/ dir that replaces ~/.local/share/herdr-app
# (official layout from releases.herdr.dev/app/install.sh). TUI/core are not
# covered here: herdr and hc self-update (herdr update / hc update).

# Installed version from the bundle binary at this conf's install_dir.
# Always returns 0 and prints empty when the app is not installed —
# bin/update runs this under set -e for --list/--status.
herdr_app_current() {
  local bin="${install_dir:-}/herdr-app" v
  [[ -x "$bin" ]] || return 0
  v=$(timeout 5 "$bin" --version </dev/null 2>/dev/null \
      | grep -Po '[0-9]+(\.[0-9]+)+' | head -n 1) || true
  printf '%s' "$v"
  return 0
}

# Resolve the manifest once: prints "version<TAB>url<TAB>sha256<TAB>core_min".
herdr_app_resolve() {
  local target="linux-$ARCH" entry version core_min
  entry=$(up_manifest_target "$latest_url" "$target") \
    || { up_err "herdr-app: no build for $target in $latest_url"; return 1; }
  version=$(up_resolve_json_url "$latest_url" version) || return 1
  core_min=$(up_resolve_json_url "$latest_url" core_min) || core_min=""
  printf '%s\t%s\t%s' "$version" "$entry" "$core_min"
}

herdr_app_latest() { herdr_app_resolve | cut -f1; }

herdr_app_update() {
  local current resolved version url want core_min cur_core data bin confirm tmp archive newver
  current=$(herdr_app_current)
  resolved=$(herdr_app_resolve) || return 1
  version=$(printf '%s' "$resolved" | cut -f1)
  url=$(printf '%s' "$resolved" | cut -f2)
  want=$(printf '%s' "$resolved" | cut -f3)
  core_min=$(printf '%s' "$resolved" | cut -f4)
  up_log "$name: current=${current:-none} latest=$version"

  # core_min: the app must not move ahead of an older installed herdr-core.
  if [[ -n "$core_min" ]]; then
    cur_core=$(timeout 5 hc --version </dev/null 2>/dev/null | grep -Po '[0-9]+(\.[0-9]+)+' | head -n 1) || true
    if [[ -n "$cur_core" ]] && [[ "$cur_core" != "$core_min" ]] \
       && [[ "$(printf '%s\n%s\n' "$cur_core" "$core_min" | sort -V | head -n 1)" == "$cur_core" ]] \
       && [[ "$UP_FORCE" -eq 0 ]]; then
      up_err "herdr-app $version needs herdr-core >= $core_min (installed: $cur_core); run 'hc update' first (or --force to override)"
      return 1
    fi
  fi

  if [[ "$UP_CHECK" -eq 1 ]]; then
    if [[ -z "$current" ]]; then
      up_log "Not installed; would install $version"
    elif [[ "$current" == "$version" ]] \
         || [[ "$current" != "$version" && "$(printf '%s\n%s\n' "$version" "$current" | sort -V | head -n 1)" == "$version" ]]; then
      up_log "$name is up to date ($current)."
    else
      up_log "Update available: $current -> $version"
    fi
    return 0
  fi
  if [[ -n "$current" ]] && { [[ "$current" == "$version" ]] \
       || [[ "$(printf '%s\n%s\n' "$version" "$current" | sort -V | head -n 1)" == "$version" ]]; } \
     && [[ "$UP_FORCE" -eq 0 ]]; then
    up_log "$name is already up to date ($current). Use --force to reinstall."
    return 0
  fi

  # Block only when the exact binary being replaced is running.
  if pgrep -f "$install_dir/herdr-app" >/dev/null 2>&1; then
    if [[ -t 0 ]]; then
      read -r -p "herdr-app is currently running. Continue? [y/N] " confirm
      [[ "$confirm" =~ ^[Yy]$ ]] || { up_log "Update aborted."; return 0; }
    else
      up_log "$name: herdr-app is running; skipping (non-interactive)."
      return 0
    fi
  fi

  up_log "Updating $name: ${current:-none} -> $version"
  tmp=$(up_mktmp "update-${name}")
  archive="$tmp/app.tar.gz"
  up_download "$url" "$archive" || { up_err "$name: download failed"; return 1; }
  up_verify_sha256 "$archive" "$want" \
    || { up_err "$name: checksum mismatch (want $want); download is damaged, try again"; return 1; }
  tar -xzf "$archive" -C "$tmp" || { up_err "$name: cannot extract $url"; return 1; }
  [[ -x "$tmp/herdr-app/herdr-app" ]] \
    || { up_err "$name: tarball has no executable herdr-app/herdr-app"; return 1; }

  # Stage next to the target (same filesystem) so the swap is a rename, with
  # rollback: .new -> install_dir, old -> .bak, remove .bak only on success.
  mkdir -p "$(dirname "$install_dir")"
  rm -rf "${install_dir}.new" "${install_dir}.bak"
  cp -a "$tmp/herdr-app" "${install_dir}.new" || { up_err "$name: cannot stage into ${install_dir}.new"; return 1; }
  if [[ -d "$install_dir" ]]; then mv "$install_dir" "${install_dir}.bak"; fi
  if ! mv "${install_dir}.new" "$install_dir"; then
    [[ -d "${install_dir}.bak" ]] && mv "${install_dir}.bak" "$install_dir"
    up_err "$name: swap failed; previous install restored"
    return 1
  fi
  rm -rf "${install_dir}.bak"

  # Launcher symlink + desktop entry, same layout as the official install.sh.
  bin="$dir/$link"
  mkdir -p "$dir"
  ln -sfn "$install_dir/herdr-app" "$bin"
  data=${XDG_DATA_HOME:-$HOME/.local/share}
  mkdir -p "$data/applications" "$data/icons/hicolor/scalable/apps"
  if [[ -f "$install_dir/herdr-app.svg" ]]; then
    cp "$install_dir/herdr-app.svg" "$data/icons/hicolor/scalable/apps/herdr-app.svg"
  fi
  cat > "$data/applications/herdr-app.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Herdr
Comment=Terminals and coding agents that keep running
Exec=$bin
Icon=herdr-app
Terminal=false
Categories=Development;
StartupWMClass=herdr-app
EOF
  command -v update-desktop-database >/dev/null 2>&1 \
    && update-desktop-database "$data/applications" 2>/dev/null || true

  newver=$(herdr_app_current)
  if [[ "$newver" != "$version" ]]; then
    up_err "$name: post-install version is '${newver:-none}', expected $version"
    return 1
  fi
  up_log "$name is now at $newver ($install_dir)"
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
