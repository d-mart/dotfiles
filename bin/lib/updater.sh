# bin/lib/updater.sh — shared plumbing for bin/update and the updater hooks.
# Sourced, never executed directly.

up_log()  { printf '==> %s\n' "$*"; }
up_info() { printf '    %s\n' "$*"; }
up_err()  { printf 'ERROR: %s\n' "$*" >&2; }
up_die()  { up_err "$*"; exit 1; }

# Standard arch vars. bin/update calls this before sourcing any conf, so conf
# values like asset_regex="...${ARCH}..." expand at source time.
up_set_arch() {
  case "$(uname -m)" in
    x86_64)        ARCH=x86_64;  DEB_ARCH=amd64 ;;
    aarch64|arm64) ARCH=aarch64; DEB_ARCH=arm64 ;;
    *) up_die "Unsupported architecture: $(uname -m)" ;;
  esac
  export ARCH DEB_ARCH
}

# Latest GitHub release asset whose name matches ERE $2 in repo $1.
# Prints "<tag>\t<url>"; returns 1 if no asset matches.
up_github_latest_asset() {
  local repo="$1" regex="$2"
  curl -fsSL --max-time 30 "https://api.github.com/repos/${repo}/releases/latest" | python3 -c '
import json, re, sys
regex = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
tag = data.get("tag_name", "")
for a in data.get("assets", []):
    name = a.get("name", "")
    url = a.get("browser_download_url", "")
    if re.search(regex, name) and not re.search(r"\.(sig|asc|sha256|sha512|json|txt)$", name, re.I):
        print(f"{tag}\t{url}")
        sys.exit(0)
sys.exit(1)
' "$regex"
}

# Installed dpkg version of package $1; empty if not in ii* state.
up_dpkg_current() {
  local pkg="$1"
  if [[ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null)" == ii* ]]; then
    dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null
  fi
  return 0
}

# Version equality. mode=exact: current == latest.
# mode=loose: also matches without a leading "v" or with a "-suffix" (dpkg revisions).
up_version_eq() {
  local current="$1" latest="$2" mode="${3:-exact}" clean
  clean="${latest#v}"
  case "$mode" in
    loose)
      [[ -n "$current" && ( "$current" == "$latest" || "$current" == "$clean" || "$current" == "$clean"-* ) ]]
      ;;
    *)
      [[ "$current" == "$latest" ]]
      ;;
  esac
}

# Basename of the file dir/link points at; empty if the link doesn't exist.
up_link_current() {
  local target
  target=$(readlink "$1/$2" 2>/dev/null) || return 0
  basename "$target"
}

# Version embedded in an AppImage filename: prefer a v-prefixed token
# (BambuStudio_...-v02.09.02.62-...), else the first dotted x.y token.
# Avoids grabbing the distro version in names like ..._ubuntu24.04-....
up_appimage_version() {
  local n="$1" v
  v=$(printf '%s' "$n" | grep -Po 'v[0-9]+(\.[0-9]+)+' | tail -n 1)
  if [[ -z "$v" ]]; then
    v=$(printf '%s' "$n" | grep -Po '[0-9]+(\.[0-9]+)+' | head -n 1)
  fi
  printf '%s' "${v#v}"
}

# True if filename $1 is strictly older than filename $2 (by embedded version).
up_appimage_older() {
  local cv nv
  cv=$(up_appimage_version "$1")
  nv=$(up_appimage_version "$2")
  [[ -z "$cv" || -z "$nv" ]] && return 1
  [[ "$cv" != "$nv" && "$(printf '%s\n%s\n' "$cv" "$nv" | sort -V | head -n 1)" == "$cv" ]]
}

up_download() { # url dest
  curl -fL --progress-bar --max-time 900 -o "$2" "$1"
}

# Resolve a vendor "latest" URL to a filename without downloading the body.
# Prefers Content-Disposition, else the basename of the final (post-redirect) URL.
up_resolve_url_filename() {
  local headers final base
  headers=$(curl -sIL --max-time 30 -D - -o /dev/null -w '\n%{url_effective}' "$1")
  final=$(printf '%s\n' "$headers" | tail -n 1)
  base=$(printf '%s\n' "$headers" | grep -i '^content-disposition:' | tail -n 1 \
         | grep -Po 'filename="?\K[^";]+' || true)
  [[ -z "$base" ]] && base=$(basename "$final")
  printf '%s' "${base%%\?*}"
}

# If $2 (a JSON key) is set, treat $1 as a JSON API URL and print the URL stored
# under that key (e.g. cursor's api/download returns {"downloadUrl": ...}).
up_resolve_json_url() {
  curl -fsSL --max-time 30 "$1" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin)[sys.argv[1]])
except Exception:
    sys.exit(1)
' "$2"
}

# Nested lookup in a JSON manifest: print "url<TAB>sha256" for targets[$2]
# of the JSON document at URL $1 (e.g. releases.herdr.dev/app/latest.json).
up_manifest_target() {
  curl -fsSL --max-time 30 "$1" | python3 -c '
import json, sys
try:
    t = json.load(sys.stdin)["targets"][sys.argv[1]]
    print(t["url"] + "\t" + t["sha256"])
except Exception:
    sys.exit(1)
' "$2"
}

# True if the sha256 of file $1 equals $2 (hex, lowercase).
up_verify_sha256() {
  local got
  if command -v sha256sum >/dev/null 2>&1; then
    got=$(sha256sum "$1" | cut -d' ' -f1)
  else
    got=$(shasum -a 256 "$1" | cut -d' ' -f1)
  fi
  [[ "$got" == "$2" ]]
}

up_looks_like_appimage() { # ELF magic check
  [[ -f "$1" && -s "$1" && "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" == "7f454c46" ]]
}

up_looks_like_deb() {
  [[ -f "$1" && -s "$1" ]] && dpkg-deb --info "$1" >/dev/null 2>&1
}

# mktemp dir registered for cleanup by bin/update's EXIT trap.
UP_TMPDIRS=()
up_mktmp() {
  local d
  d=$(mktemp -d -t "$1-XXXXXX")
  UP_TMPDIRS+=("$d")
  printf '%s' "$d"
}
