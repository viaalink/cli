#!/usr/bin/env bash
# Viaalink CLI Installer — installs the CLI as `via` and as `asd`
# Usage: curl -fsSL https://raw.githubusercontent.com/viaalink/cli/main/install.sh | bash
#
# Options (via environment variables):
#   INSTALL_DIR  - Custom install directory (default: ~/.local/bin)
#   VERSION      - Install a specific version tag (e.g. VERSION=v2.1.8-beta.1)
#                  Set VERSION=list to show available releases
#   VIA_INSTALL_BASE_URL (or ASD_INSTALL_BASE_URL) - Override download base URL (for CI testing with local files)
#                          Supports: file:///path/to/dir, http://..., or /absolute/path
#
# Examples:
#   curl -fsSL https://raw.githubusercontent.com/viaalink/cli/main/install.sh | bash                              # Latest
#   curl -fsSL https://raw.githubusercontent.com/viaalink/cli/main/install.sh | VERSION=v2.1.8-beta.1 bash        # Specific version
#   curl -fsSL https://raw.githubusercontent.com/viaalink/cli/main/install.sh | VERSION=list bash                 # List versions
#
# After installation, update with: via update

set -euo pipefail

# 3.2 names: VIA_X wins over ASD_X (the ASD_ names keep working).
for _v in HOME INSTALL_BASE_URL NO_MODIFY_PATH; do
  _via="VIA_${_v}"
  if [[ -n "${!_via:-}" ]]; then export "ASD_${_v}=${!_via}"; fi
done
unset _v _via

# Releases come only from the public viaalink/cli repo on GitHub.
REPO="viaalink/cli"
INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${VERSION:-}"
ASD_INSTALL_BASE_URL="${ASD_INSTALL_BASE_URL:-}"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

info() { echo -e "${GREEN}[INFO]${NC} $1"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1" >&2; exit 1; }

# Atomically place a file into its destination.
#
# `cp -f DEST` truncates the EXISTING inode in place (and, when DEST is a
# symlink, writes through to the real target). On macOS the kernel then
# SIGKILLs ("Killed: 9", instant, zero output) any process that is exec'ing
# or already running that image while it is being rewritten. Two self-hosted
# CI runners sharing one $HOME install to the same global asd/helper paths, so
# runner-A's install repeatedly clobbered runner-B's running `asd test`.
#
# Copy to a temp file in the SAME directory as DEST, then rename(2) over it.
# rename is atomic on a single filesystem: a concurrent exec sees either the
# old or the new complete image — never a half-written one — and a process
# already running keeps its original inode. Verified: in-place cp -f killed
# 195/200 concurrent launches; atomic install killed 0/200.
# Whether a real Bun (not our Termux shim) is on PATH or in ~/.bun.
has_real_bun() {
  local b
  for b in "$(command -v bun 2>/dev/null)" "$HOME/.bun/bin/bun"; do
    [[ -n "$b" && -x "$b" ]] || continue
    grep -q "This shim only supports ASD internal bun" "$b" 2>/dev/null && continue
    return 0
  done
  return 1
}

atomic_install_file() {
  local src="$1" dest="$2" dest_dir tmp
  dest_dir="$(dirname "$dest")"
  mkdir -p "$dest_dir"
  tmp="$(mktemp "$dest_dir/.asd-install.XXXXXX")" || error "mktemp failed in $dest_dir"
  cp -f "$src" "$tmp" || { rm -f "$tmp"; error "copy failed: $src"; }
  chmod +x "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; error "atomic move failed: $dest"; }
}

# Point the link DEST at TARGET the same way: build the link under a temp
# name in DEST's directory, then rename(2) it over DEST. `ln -sf` unlinks
# first, so a concurrent `asd`/`via` launch could find no file at all.
atomic_symlink() {
  local target="$1" dest="$2" dest_dir tmp
  dest_dir="$(dirname "$dest")"
  mkdir -p "$dest_dir"
  [[ -d "$dest" && ! -L "$dest" ]] && error "$dest is a directory, not a place for the CLI"
  tmp="$dest_dir/.asd-link.$$.$RANDOM"
  ln -s "$target" "$tmp" || error "symlink failed: $tmp"
  mv -f "$tmp" "$dest" || { rm -f "$tmp"; error "atomic move failed: $dest"; }
}

# Whether PID may be an installer or update that is still running. `kill -0`
# fails with "Operation not permitted" for another user's process, which
# exists; /proc is the fallback where the message is translated. Pid 1 says
# nothing (init, or a container's entrypoint) and counts as not running.
leftover_pid_alive() {
  local pid="$1" err
  [[ "$pid" =~ ^[0-9]+$ ]] && (( 10#$pid > 1 )) || return 1
  err="$(LC_ALL=C kill -0 "$pid" 2>&1)" && return 0
  [[ "$err" == *"not permitted"* ]] && return 0
  [[ -d "/proc/$pid" ]]
}

# Remove the `.NAME.old-*` and `.NAME.failed-*` trees next to PARENT/NAME that
# an earlier install or update could not remove, with the same rules as
# `via update` (modules/update/scripts/bundled-resources.ts):
#  - none while PARENT/NAME is missing: two failed renames in a row leave the
#    previous tree only in `.NAME.old-*`;
#  - none younger than 5 minutes, nor one whose pid (`<stamp>-<pid>` in the
#    name; the stamp is seconds here, milliseconds from an update) still
#    runs, for up to a day;
#  - a name without a stamp goes by its mtime.
# `.NAME.new-*` trees are never touched: another run may be copying into one.
sweep_leftover_trees() {
  local parent="$1" name="$2" stale id stamp pid now age
  [[ -e "$parent/$name" || -L "$parent/$name" ]] || return 0
  now="$(date +%s)"
  for stale in "$parent/.$name.old-"* "$parent/.$name.failed-"*; do
    [[ -e "$stale" || -L "$stale" ]] || continue
    id="${stale#"$parent/.$name."}"
    id="${id#old-}"
    id="${id#failed-}"
    if [[ "$id" =~ ^([0-9]+)-([0-9]+) ]]; then
      stamp="${BASH_REMATCH[1]}"
      pid="${BASH_REMATCH[2]}"
      (( ${#stamp} >= 13 )) && stamp="${stamp:0:${#stamp}-3}"
      age=$(( now - 10#$stamp ))
      (( age < 300 )) && continue
      (( age < 86400 )) && leftover_pid_alive "$pid" && continue
    else
      [[ -n "$(find "$stale" -maxdepth 0 -mmin +5 2>/dev/null)" ]] || continue
    fi
    rm -rf "$stale" 2>/dev/null || true
  done
}

# Replace the directory DEST with a copy of SRC without removing DEST in place.
#
# `rm -rf DEST` fails the whole install when the old tree is still in use:
# release v3.0.0's macOS e2e died on "Directory not empty" because a running
# code-server kept writing into its own lib/ while rm was walking it. Copy
# SRC to a sibling of DEST (same filesystem), rename DEST aside, rename the
# copy into place, then remove the old tree best-effort. A process still
# inside the old tree keeps it; the next install removes the leftover.
replace_dir() {
  local src="$1" dest="$2" parent name stage aside
  parent="$(dirname "$dest")"
  name="$(basename "$dest")"
  mkdir -p "$parent"
  # Trees an earlier install or update could not remove.
  sweep_leftover_trees "$parent" "$name"
  stage="$(mktemp -d "$parent/.$name.new-XXXXXX")" || error "mktemp failed in $parent"
  chmod 755 "$stage"
  cp -R "$src/." "$stage/" || { rm -rf "$stage"; error "copy failed: $src"; }
  aside=""
  if [[ -e "$dest" || -L "$dest" ]]; then
    aside="$parent/.$name.old-$(date +%s)-$$"
    mv "$dest" "$aside" || { rm -rf "$stage"; error "could not move the previous $dest aside"; }
  fi
  if ! mv "$stage" "$dest"; then
    rm -rf "$stage"
    if [[ -n "$aside" ]] && ! mv "$aside" "$dest"; then
      # The previous tree is now the only copy; the sweep keeps it while
      # $dest is missing.
      error "could not move the new $name into $dest, nor the previous one back: it is kept at $aside"
    fi
    error "could not move the new $name into $dest"
  fi
  if [[ -n "$aside" ]] && ! rm -rf "$aside" 2>/dev/null; then
    warn "Could not remove the previous $name (still in use?): $aside — the next install removes it"
  fi
}

# Resolve a path through any symlink chain. `readlink -f` is GNU-only in
# practice (BSD readlink lacked -f until macOS 12.3), so fall back to
# following links by hand, bounded so a symlink cycle can't hang the
# installer.
resolve_symlink() {
  local p="${1:-}"
  [[ -n "$p" ]] || { echo ""; return 0; }
  local out
  if out=$(readlink -f "$p" 2>/dev/null) && [[ -n "$out" ]]; then
    echo "$out"
    return 0
  fi
  local i=0 target
  while [[ -L "$p" && $i -lt 32 ]]; do
    target="$(readlink "$p")"
    case "$target" in
      /*) p="$target" ;;
      *)  p="$(dirname "$p")/$target" ;;
    esac
    i=$((i + 1))
  done
  echo "$p"
}

# The data directory is `via` since 3.2. An existing `asd` directory is moved
# there once and a symlink is left at the old name, so running daemons and
# stored paths keep working; when the move fails, `asd` stays in use. The CLI
# applies the same rule (modules/core/helpers/renamed-dir.ts).
migrate_home_dir() {
  local parent="$1" old="$1/asd" new="$1/via"
  if [[ -d "$new" ]]; then echo "$new"; return; fi
  if [[ -L "$old" ]]; then echo "$old"; return; fi
  if [[ -d "$old" ]]; then
    if mv "$old" "$new" 2>/dev/null; then
      if ln -s "$new" "$old" 2>/dev/null; then echo "$new"; return; fi
      mv "$new" "$old" 2>/dev/null || { echo "$new"; return; }
    fi
    echo "$old"; return
  fi
  echo "$new"
}

get_asd_home() {
  if [[ -n "${ASD_HOME:-}" ]]; then
    echo "$ASD_HOME"
    return
  fi
  if [[ "$(uname -s)" == "Darwin" ]]; then
    migrate_home_dir "$HOME/Library/Application Support"
  else
    migrate_home_dir "${XDG_DATA_HOME:-$HOME/.local/share}"
  fi
}

# The relay client was called asd-tunnel before v1.35.0. Remove the old copy
# once viaalink-relay is in place and runs; tunnels started from it keep
# running until they are restarted. A systemd unit that starts the old client
# by its path would fail at the next boot, so the copy stays while one of the
# given unit directories still names it, and the units are listed.
remove_old_relay_client() {
  local bin_dir="$1"
  shift
  local old="$bin_dir/asd-tunnel"
  [[ -f "$old" ]] || return 0
  "$bin_dir/viaalink-relay" --version >/dev/null 2>&1 || return 0
  # The data directory has two spellings (asd is a symlink to via).
  local alt="$old"
  case "$bin_dir" in
    */via/bin) alt="${bin_dir%/via/bin}/asd/bin/asd-tunnel" ;;
    */asd/bin) alt="${bin_dir%/asd/bin}/via/bin/asd-tunnel" ;;
  esac
  local users="" dir found
  for dir in "$@"; do
    [[ -d "$dir" ]] || continue
    found=$(grep -rlsF -e "$old" -e "$alt" "$dir" 2>/dev/null || true)
    [[ -n "$found" ]] && users+="$found"$'\n'
  done
  if [[ -n "$users" ]]; then
    warn "Kept the old asd-tunnel in $bin_dir/: these units still start it. Change them to $bin_dir/viaalink-relay, then delete it."
    printf '%s' "$users" | sed 's/^/         /'
    return 0
  fi
  rm -f "$old"
  info "Removed the old asd-tunnel from $bin_dir/ (running tunnels keep running until restarted)"
}

# Detect platform
detect_platform() {
  local os arch
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  arch=$(uname -m)

  case "$os" in
    linux)  os="linux" ;;
    darwin) os="darwin" ;;
    mingw*|msys*|cygwin*) os="windows" ;;
    *) error "Unsupported OS: $os" ;;
  esac

  case "$arch" in
    x86_64|amd64) arch="x64" ;;
    arm64|aarch64) arch="arm64" ;;
    *) error "Unsupported architecture: $arch" ;;
  esac

  # Only arm64 supported on macOS
  if [[ "$os" == "darwin" && "$arch" == "x64" ]]; then
    arch="x64"  # Intel Mac
  fi

  # Detect Termux on Android — standard Linux binaries won't work
  # (Android requires PIE + Bionic libc, not glibc)
  if [[ "$os" == "linux" && "$arch" == "arm64" && -n "${TERMUX_VERSION:-}" ]]; then
    echo "termux-arm64"
    return
  fi

  local result="${os}-${arch}"

  # Linux x64: check if CPU supports AVX2 instructions
  # Bun's default x64 binary requires AVX2 (Haswell/2013+ CPUs).
  # Older CPUs without AVX2 will segfault. Use the baseline build (SSE4.2/Nehalem).
  if [[ "$result" == "linux-x64" ]]; then
    if [[ -f /proc/cpuinfo ]] && ! grep -q ' avx2 ' /proc/cpuinfo 2>/dev/null; then
      # warn to stderr — this function returns via stdout echo
      warn "CPU does not support AVX2 instructions. Using baseline (compatible) build." >&2
      warn "Consider upgrading to a newer CPU for better performance." >&2
      result="linux-x64-baseline"
    fi
  fi

  echo "$result"
}

# GET a GitHub API URL. Writes the body to $2 and prints the HTTP status
# ("000" when no response arrived). curl runs without -f on purpose: with -f a
# 403 rate limit, a 404 and a dropped connection all look the same, and the
# caller could only guess which one it was.
github_api_get() {
  local url="$1" out="$2" token code
  token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  local args=(-sSL -o "$out" -w '%{http_code}' -H "Accept: application/vnd.github+json")
  [[ -n "$token" ]] && args+=(-H "Authorization: Bearer ${token}")
  code=$(curl "${args[@]}" "$url" 2>/dev/null) || code="000"
  printf '%s' "${code:-000}"
}

# Exit with the reason a GitHub API call failed. Removes the body file first,
# so no exit path leaves it behind.
# $1 = HTTP status ("000" = no response), $2 = what was looked up, $3 = body file
github_api_fail() {
  local code="$1" what="$2" body="$3"
  local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  local rate_limited=false
  if [[ "$code" == "429" ]] || { [[ "$code" == "403" ]] && grep -qi 'rate limit' "$body" 2>/dev/null; }; then
    rate_limited=true
  fi
  rm -f "$body"
  if [[ "$code" == "000" ]]; then
    error "Could not reach the GitHub API (api.github.com) while looking up ${what}. Check your internet connection."
  fi
  if $rate_limited; then
    if [[ -n "$token" ]]; then
      error "GitHub API rate limit reached for this token while looking up ${what} (HTTP ${code}). Try again later."
    fi
    error "GitHub API rate limit reached while looking up ${what} (HTTP ${code}). Requests without a token get 60 per hour per IP address, and CI runners share theirs. Set GITHUB_TOKEN (in GitHub Actions: GITHUB_TOKEN: \${{ github.token }}) and try again."
  fi
  if [[ "$code" == "401" ]]; then
    error "GitHub API rejected the token in GITHUB_TOKEN/GH_TOKEN (HTTP 401) while looking up ${what}. Fix or unset it and try again."
  fi
  error "GitHub API answered HTTP ${code} while looking up ${what}. Try again later."
}

# List available releases from GitHub
list_versions() {
  local body code
  body=$(mktemp)
  code=$(github_api_get "https://api.github.com/repos/${REPO}/releases?per_page=20" "$body")
  if [[ "$code" != "200" ]]; then
    github_api_fail "$code" "the releases of ${REPO}" "$body"
  fi

  local tags
  tags=$(grep -o '"tag_name": *"[^"]*"' "$body" | cut -d'"' -f4 || true)
  rm -f "$body"
  [[ -n "$tags" ]] || error "${REPO} has no published releases."

  echo ""
  info "Available versions (from $REPO):"
  echo ""
  local first=true
  local example_tag=""
  local tag=""
  while IFS= read -r tag; do
    if $first; then
      echo "  $tag  (latest)"
      first=false
    else
      echo "  $tag"
      [[ -z "$example_tag" ]] && example_tag="$tag"
    fi
  done <<< "$tags"
  echo ""
  info "Install a specific version:"
  echo "  curl -fsSL https://raw.githubusercontent.com/viaalink/cli/main/install.sh | VERSION=${example_tag:-$tag} bash"
  echo ""
}

# Get release tag — uses VERSION env var if set, otherwise fetches latest
# Outputs two lines: version\nrepo (to avoid subshell variable loss)
get_version() {
  local body code
  body=$(mktemp)

  # If VERSION is explicitly set, validate it exists and use it
  if [[ -n "$VERSION" ]]; then
    # Ensure it starts with 'v'
    [[ "$VERSION" != v* ]] && VERSION="v${VERSION}"

    code=$(github_api_get "https://api.github.com/repos/${REPO}/releases/tags/${VERSION}" "$body")
    case "$code" in
      200)
        rm -f "$body"
        echo "$VERSION"
        echo "$REPO"
        return 0
        ;;
      404)
        rm -f "$body"
        error "Version $VERSION not found. Use VERSION=list to see available versions."
        ;;
      *)
        github_api_fail "$code" "version ${VERSION}" "$body"
        ;;
    esac
  fi

  # No VERSION set — fetch latest
  code=$(github_api_get "https://api.github.com/repos/${REPO}/releases?per_page=1" "$body")
  if [[ "$code" != "200" ]]; then
    github_api_fail "$code" "the latest release of ${REPO}" "$body"
  fi

  local tag
  tag=$(grep -o '"tag_name": *"[^"]*"' "$body" | head -1 | cut -d'"' -f4 || true)
  rm -f "$body"
  [[ -n "$tag" ]] || error "${REPO} has no published releases."
  echo "$tag"
  echo "$REPO"
}

# Minimal Termux install when no pre-built Termux archive exists anywhere.
# Falls back to npm install which ships the JS source (no native compilation needed).
_install_minimal_termux() {
  local version="$1"
  local repo="$2"

  # npm install is the reliable fallback — the npm package contains JS source
  # that runs under Node.js without native compilation
  if command -v npm &>/dev/null; then
    info "Installing via npm (fallback for missing Termux archive)..."
    local npm_version="${version#v}"  # strip leading v
    if npm install -g "@viaalink/cli@$npm_version" 2>/dev/null || \
       npm install -g "@viaalink/cli@latest" 2>/dev/null; then
      info "✅ Viaalink CLI installed via npm (minimal — Node.js runtime)"
      info "   Version: $(via --version 2>/dev/null || echo "$version")"
      echo ""
      warn "Native binaries (caddy, ttyd, code-server) are not bundled."
      warn "Install them manually: pkg install caddy ttyd"
      echo ""
      warn "When a Termux build becomes available, re-run this installer"
      warn "to get the full package with all binaries."
      return 0
    fi
    warn "npm install failed — trying source clone fallback..."
  fi

  # Last resort: clone the public repo and create a Node.js entry point
  if command -v git &>/dev/null && command -v node &>/dev/null; then
    local asd_home
    asd_home="$(get_asd_home)"
    local asd_src="$asd_home/src"
    info "Cloning Viaalink CLI source for Node.js execution..."

    if git clone --depth 1 "https://github.com/${repo}.git" "$asd_src" 2>/dev/null; then
      mkdir -p "$INSTALL_DIR"
      local node_bin
      node_bin=$(command -v node)
      cat > "$INSTALL_DIR/asd" <<WRAPPER
#!/data/data/com.termux/files/usr/bin/bash
set -eu
exec "$node_bin" "$asd_src/cli.ts" "\$@"
WRAPPER
      chmod +x "$INSTALL_DIR/asd"
      atomic_symlink "$INSTALL_DIR/asd" "$INSTALL_DIR/via"

      info "✅ Viaalink CLI installed (source — Node.js runtime)"
      info "   Location: $INSTALL_DIR/via"
      echo ""
      warn "This is a source install without pre-built binaries."
      warn "Install helpers manually: pkg install caddy ttyd"
      return 0
    fi
  fi

  error "No Termux package found and fallback installation failed.
Ensure Node.js and npm are installed: pkg install nodejs-lts
Then try: npm install -g @viaalink/cli
Or check https://github.com/viaalink/cli/releases"
}

# Download and install
install_asd() {
  # Handle VERSION=list
  if [[ "$VERSION" == "list" ]]; then
    list_versions
    exit 0
  fi

  local platform version download_url archive_name tmp_dir

  platform=$(detect_platform)
  info "Detected platform: $platform"

  # Termux: install required packages
  if [[ "$platform" == "termux-arm64" ]]; then
    info "Installing Termux dependencies..."
    local termux_pkgs=()

    # Core requirement — Termux builds run under Node.js
    command -v node &>/dev/null || termux_pkgs+=(nodejs-lts)

    # Helper binaries (not in CI tarball)
    command -v caddy &>/dev/null || termux_pkgs+=(caddy)
    command -v ttyd &>/dev/null || termux_pkgs+=(ttyd)

    if [[ ${#termux_pkgs[@]} -gt 0 ]]; then
      info "Installing: ${termux_pkgs[*]}"
      pkg install -y "${termux_pkgs[@]}" || warn "Some packages failed to install"
    fi

    if ! command -v node &>/dev/null; then
      error "Node.js is required for Termux. Install it with: pkg install nodejs-lts"
    fi
    info "Node.js: $(node --version)"
  fi

  # Resolve version and download URL
  if [[ -n "$ASD_INSTALL_BASE_URL" ]]; then
    version="${VERSION:-local}"
    [[ "$version" != v* && "$version" != "local" ]] && version="v${version}"
    ACTIVE_REPO="local"
    info "Using local install source: $ASD_INSTALL_BASE_URL"
    info "Version: $version"
  else
    # get_version outputs two lines: version\nrepo
    local version_output
    version_output=$(get_version)
    version=$(echo "$version_output" | head -1)
    ACTIVE_REPO=$(echo "$version_output" | tail -1)
    [[ -z "$version" ]] && error "Could not determine version"
    if [[ -n "$VERSION" ]]; then
      info "Requested version: $version"
    else
      info "Latest version: $version"
    fi
    info "Source: ${ACTIVE_REPO:-$REPO}"
  fi

  # Construct archive name and download URL
  local repo_for_download="${ACTIVE_REPO:-$REPO}"
  if [[ "$platform" == "windows-x64" ]]; then
    archive_name="asd-windows-x64.zip"
  else
    archive_name="asd-${platform}.tar.gz"
  fi

  if [[ -n "$ASD_INSTALL_BASE_URL" ]]; then
    download_url="${ASD_INSTALL_BASE_URL%/}/${archive_name}"
  else
    download_url="https://github.com/${repo_for_download}/releases/download/${version}/${archive_name}"
  fi

  # Create install directory
  mkdir -p "$INSTALL_DIR"

  # Download and extract
  tmp_dir=$(mktemp -d)
  trap "rm -rf $tmp_dir" EXIT

  info "Downloading the Viaalink CLI (${platform})..."

  # Helper: download with optional auth
  # For private repos, GitHub browser URLs redirect to a CDN that strips auth headers.
  # Use the API asset endpoint instead when a token is available and the URL is a
  # github.com releases/download URL.
  _download() {
    local url="$1" dest="$2"

    # Local file path (absolute or file:// URI)
    local local_path=""
    if [[ "$url" == file://* ]]; then
      local_path="${url#file://}"
    elif [[ "$url" == /* && -f "$url" ]]; then
      local_path="$url"
    fi

    if [[ -n "$local_path" ]]; then
      if [[ -f "$local_path" ]]; then
        cp "$local_path" "$dest"
        return 0
      fi
      return 1
    fi

    local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"

    if [[ -n "$token" ]]; then
      # Try API-based download first for github.com release URLs
      # Pattern: https://github.com/OWNER/REPO/releases/download/TAG/ASSET
      if [[ "$url" =~ ^https://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/(.+)$ ]]; then
        local owner="${BASH_REMATCH[1]}" repo_name="${BASH_REMATCH[2]}" tag="${BASH_REMATCH[3]}" asset="${BASH_REMATCH[4]}"
        local api_url="https://api.github.com/repos/${owner}/${repo_name}/releases/tags/${tag}"
        local release_json
        release_json=$(curl -fsSL -H "Authorization: Bearer ${token}" -H "Accept: application/vnd.github+json" "$api_url" 2>/dev/null) || release_json=""
        if [[ -n "$release_json" ]]; then
          local asset_url
          asset_url=$(echo "$release_json" | grep -o "\"browser_download_url\": *\"[^\"]*/${asset}\"" | cut -d'"' -f4)
          if [[ -n "$asset_url" ]]; then
            # Download via API with octet-stream accept to get the binary directly
            local asset_id
            asset_id=$(echo "$release_json" | grep -B5 "\"name\": *\"${asset}\"" | grep -o '"id": *[0-9]*' | head -1 | grep -o '[0-9]*')
            if [[ -n "$asset_id" ]]; then
              curl -fsSL -H "Authorization: Bearer ${token}" -H "Accept: application/octet-stream" \
                "https://api.github.com/repos/${owner}/${repo_name}/releases/assets/${asset_id}" \
                -o "$dest" 2>/dev/null && return 0
            fi
          fi
        fi
      fi
      # Fallback to direct URL with auth
      curl -fsSL -H "Authorization: Bearer ${token}" -H "Accept: application/octet-stream" "$url" -o "$dest" 2>/dev/null
    else
      curl -fsSL "$url" -o "$dest" 2>/dev/null
    fi
  }

  if ! _download "$download_url" "$tmp_dir/$archive_name"; then
    if [[ "$platform" == "termux-arm64" ]]; then
      # Termux asset may be missing if phone was offline during release.
      # Search previous releases for the most recent one that has it.
      warn "Termux package not available in $version — searching previous releases..."
      local found_version=""
      local auth_header=""
      [[ -n "${GITHUB_TOKEN:-}" ]] && auth_header="Authorization: Bearer ${GITHUB_TOKEN}"
      [[ -n "${GH_TOKEN:-}" ]] && auth_header="Authorization: Bearer ${GH_TOKEN}"

      # Paginated search: check up to 300 releases (10 pages x 30 per page)
      local page=1
      local max_pages=10
      while [[ $page -le $max_pages && -z "$found_version" ]]; do
        local api_url="https://api.github.com/repos/${repo_for_download}/releases?per_page=30&page=$page"
        local releases_json
        if [[ -n "$auth_header" ]]; then
          releases_json=$(curl -fsSL -H "Accept: application/vnd.github+json" -H "$auth_header" "$api_url" 2>/dev/null) || releases_json=""
        else
          releases_json=$(curl -fsSL -H "Accept: application/vnd.github+json" "$api_url" 2>/dev/null) || releases_json=""
        fi

        [[ -z "$releases_json" ]] && break

        # Parse release tags and check each for the termux asset
        local tags
        tags=$(echo "$releases_json" | grep -o '"tag_name": *"[^"]*"' | cut -d'"' -f4)
        local tag_count=0
        while IFS= read -r prev_tag; do
          [[ -z "$prev_tag" ]] && continue
          tag_count=$((tag_count + 1))
          [[ "$prev_tag" == "$version" ]] && continue
          local prev_url="https://github.com/${repo_for_download}/releases/download/${prev_tag}/${archive_name}"
          if _download "$prev_url" "$tmp_dir/$archive_name"; then
            found_version="$prev_tag"
            version="$found_version"
            warn "Using Termux package from $found_version (latest available)"
            break
          fi
        done <<< "$tags"

        # If fewer than 30 results, no more pages
        [[ $tag_count -lt 30 ]] && break
        page=$((page + 1))
      done

      if [[ -z "$found_version" ]]; then
        warn "No Termux package found in any release."
        warn "Installing minimal Viaalink CLI (Node.js wrapper only)..."
        warn "Native binaries (caddy, ttyd, code-server) won't be pre-bundled."
        warn "Install them manually: pkg install caddy ttyd"
        echo ""
        _install_minimal_termux "$version" "$repo_for_download"
        return 0
      fi
    else
      error "Download failed. Binary may not be available for '${platform}'.
Available platforms: linux-x64, linux-arm64, darwin-x64, darwin-arm64, windows-x64, termux-arm64.
See https://github.com/viaalink/cli/releases"
    fi
  fi

  # Verify checksum against SHA256SUMS.txt
  local checksums_name="SHA256SUMS.txt"
  local checksums_url
  if [[ -n "${ASD_INSTALL_BASE_URL:-}" ]]; then
    checksums_url="${ASD_INSTALL_BASE_URL%/}/${checksums_name}"
  else
    checksums_url="https://github.com/${repo_for_download}/releases/download/${version}/${checksums_name}"
  fi

  info "Verifying archive checksum..."
  if ! _download "$checksums_url" "$tmp_dir/$checksums_name"; then
    error "Checksums file ($checksums_name) could not be downloaded for $version. Refusing install."
  fi

  local expected_hash
  expected_hash=$( (grep -E "[[:space:]]\*?${archive_name}$" "$tmp_dir/$checksums_name" || true) | awk '{print $1}' | head -1 | tr '[:upper:]' '[:lower:]')
  if [[ -z "$expected_hash" ]]; then
    error "Checksum for $archive_name not found in $checksums_name. Refusing install."
  fi

  local actual_hash
  if command -v sha256sum &>/dev/null; then
    actual_hash=$(sha256sum "$tmp_dir/$archive_name" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')
  elif command -v shasum &>/dev/null; then
    actual_hash=$(shasum -a 256 "$tmp_dir/$archive_name" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')
  else
    error "Neither sha256sum nor shasum is available to verify archive checksum. Refusing install."
  fi

  if [[ "$actual_hash" != "$expected_hash" ]]; then
    error "Checksum mismatch for $archive_name!
Expected: $expected_hash
Actual:   $actual_hash
Refusing install."
  fi
  info "Checksum verified: $actual_hash"

  info "Extracting to $INSTALL_DIR..."
  if [[ "$archive_name" == *.zip ]]; then
    unzip -q -o "$tmp_dir/$archive_name" -d "$tmp_dir/extracted"
    # Find top-level bin directory (exclude code-server/node_modules nested bin dirs)
    local bin_dir
    bin_dir=$(find "$tmp_dir/extracted" -maxdepth 3 -type d -name "bin" ! -path "*/code-server/*" ! -path "*/node_modules/*" | head -1)
    [[ -z "$bin_dir" ]] && error "No bin/ directory found in archive"
    for f in "$bin_dir/"*; do
      [[ -e "$f" ]] || continue
      # Links in the archive (via -> asd) are names, not binaries: copying
      # one would install a second full copy. The names are linked below.
      [[ -L "$f" ]] && continue
      atomic_install_file "$f" "$INSTALL_DIR/$(basename "$f")"
    done
  else
    tar -xzf "$tmp_dir/$archive_name" -C "$tmp_dir"
    # Find top-level bin directory (exclude code-server/node_modules nested bin dirs)
    local bin_dir
    bin_dir=$(find "$tmp_dir" -maxdepth 2 -type d -name "bin" ! -path "*/code-server/*" ! -path "*/node_modules/*" ! -path "$INSTALL_DIR/*" | head -1)
    [[ -z "$bin_dir" ]] && error "No bin/ directory found in archive"
    for f in "$bin_dir/"*; do
      [[ -e "$f" ]] || continue
      # Links in the archive (via -> asd) are names, not binaries: copying
      # one would install a second full copy. The names are linked below.
      [[ -L "$f" ]] && continue
      # The Termux archive carries a `bun` shim for runtimes without Bun. It
      # must never shadow a real bun: installed on a phone runner, it broke
      # every later `bun scripts/…` step there (Phone smoke, 2026-10-29).
      if [[ "$(basename "$f")" == "bun" ]] && has_real_bun; then
        # A shim an earlier install left here would still shadow it.
        if grep -q "This shim only supports ASD internal bun" "$INSTALL_DIR/bun" 2>/dev/null; then
          rm -f "$INSTALL_DIR/bun"
          info "Removed the bun shim from $INSTALL_DIR: your own bun is used"
        fi
        info "Keeping your bun; the bundled bun shim is not installed"
        continue
      fi
      atomic_install_file "$f" "$INSTALL_DIR/$(basename "$f")"
    done

    # Install bundled code-server runtime if present (Linux/macOS bundles)
    local code_server_root asd_home_cs
    code_server_root=$(find "$tmp_dir" -type d -path "*/code-server/bin" | head -1 | sed 's#/bin$##')
    if [[ -n "$code_server_root" ]]; then
      asd_home_cs=$(get_asd_home)
      replace_dir "$code_server_root" "$asd_home_cs/code-server"
      chmod +x "$asd_home_cs/code-server/bin/code-server" 2>/dev/null || true
      info "Installed bundled code-server to: $asd_home_cs/code-server"
    fi

    # Copy bundled helper binaries to ASD global bin dir
    local asd_bin_dir
    asd_bin_dir="$(get_asd_home)/bin"
    mkdir -p "$asd_bin_dir"
    for helper_bin in caddy ttyd viaalink-relay; do
      if [[ -f "$bin_dir/$helper_bin" ]]; then
        atomic_install_file "$bin_dir/$helper_bin" "$asd_bin_dir/$helper_bin"
        info "Installed $helper_bin to $asd_bin_dir/"
      fi
    done

    # Up to 3.1.5 the macOS archives carried the Linux ttyd (upstream has no
    # macOS build); it fails with ENOEXEC. Remove such a copy so `via
    # terminal` installs the macOS one with Homebrew.
    if [[ "$(uname -s)" == "Darwin" ]]; then
      for stale in "$asd_bin_dir/ttyd" "$INSTALL_DIR/ttyd"; do
        if [[ -f "$stale" ]] && [[ "$(head -c 4 "$stale" | od -An -c | tr -d ' ')" == "177ELF" ]]; then
          rm -f "$stale"
          info "Removed $stale: a Linux build that cannot run on macOS (via terminal installs ttyd with Homebrew)"
        fi
      done
    fi

    remove_old_relay_client "$asd_bin_dir" /etc/systemd/system "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  fi

  # Install assets to global ASD home (must match CLI's getAsdHome() logic)
  local asd_home
  asd_home="$(get_asd_home)"

  # Dashboard
  local dashboard_dir
  dashboard_dir=$(find "$tmp_dir" -type d -name "dist" -path "*/dashboard/dist" | head -1)
  if [[ -n "$dashboard_dir" ]]; then
    replace_dir "$dashboard_dir" "$asd_home/dashboard/dist"
    info "Dashboard installed to $asd_home/dashboard/dist"
  fi

  # Modules (manifests, configs, templates)
  local modules_dir
  modules_dir=$(find "$tmp_dir" -type d -name "modules" -maxdepth 3 | head -1)
  if [[ -n "$modules_dir" ]]; then
    replace_dir "$modules_dir" "$asd_home/modules"
    info "Modules installed to $asd_home/modules/"
  fi

  # Termux: verify Node.js is available (Termux builds run under Node.js, not Bun)
  if [[ "$platform" == "termux-arm64" ]]; then
    if ! command -v node &>/dev/null; then
      warn "Node.js is required but not installed. Install with: pkg install nodejs-lts"
    fi
  fi

  # Deduplicate: move asd binary to ASD_HOME/bin/ and symlink from INSTALL_DIR
  # This ensures `asd update` and `just global-install` always update the same file
  local asd_bin_home
  asd_bin_home="$(get_asd_home)/bin"
  mkdir -p "$asd_bin_home"
  if [[ -f "$INSTALL_DIR/asd" && ! -L "$INSTALL_DIR/asd" ]]; then
    mv -f "$INSTALL_DIR/asd" "$asd_bin_home/asd"
    chmod +x "$asd_bin_home/asd"
    atomic_symlink "$asd_bin_home/asd" "$INSTALL_DIR/asd"
    # Termux: move runtime files alongside the wrapper (it resolves symlinks to find them)
    for runtime_file in asd-bundle.js asd-node.js; do
      if [[ -f "$INSTALL_DIR/$runtime_file" ]]; then
        mv -f "$INSTALL_DIR/$runtime_file" "$asd_bin_home/$runtime_file"
      fi
    done
  fi

  # `via` is the same program under the product name (ADR 0003): a second
  # link to the one binary, so `via update` and `asd update` replace both.
  if [[ -x "$INSTALL_DIR/asd" ]]; then
    atomic_symlink "$(resolve_symlink "$INSTALL_DIR/asd")" "$INSTALL_DIR/via"
  fi

  # Verify installation
  if [[ -x "$INSTALL_DIR/asd" && -x "$INSTALL_DIR/via" ]]; then
    info "✅ Viaalink CLI installed successfully!"
    info "   Command: via"
    info "   Linked from: $INSTALL_DIR/via"
    info "   Version: $("$INSTALL_DIR/via" --version 2>/dev/null || echo "$version")"
    echo ""
    info "To update in the future, run:"
    echo "   via update"
    echo ""

    # Check if in PATH.
    #
    # `command -v asd` succeeding is NOT proof the install is reachable: an
    # older `asd` sitting in a directory that comes earlier in PATH (e.g.
    # $PREFIX/bin on Termux, /usr/local/bin elsewhere) keeps resolving and
    # the user silently keeps running the stale binary — including its
    # broken `asd update`. Compare the RESOLVED target instead. `via` is
    # checked the same way: another program may already use that name.
    local name on_path resolved_installed resolved_on_path missing_from_path=""
    for name in via asd; do
      on_path="$(command -v "$name" 2>/dev/null || true)"
      resolved_installed="$(resolve_symlink "$INSTALL_DIR/$name")"
      resolved_on_path="$(resolve_symlink "$on_path")"

      if [[ -n "$on_path" && "$resolved_on_path" != "$resolved_installed" ]]; then
        warn "Another '$name' shadows this install and will be used instead:"
        echo ""
        echo "    on PATH:   $on_path -> $resolved_on_path"
        echo "    installed: $INSTALL_DIR/$name -> $resolved_installed"
        echo ""
        warn "Point the shadowing entry at this install (recommended):"
        echo ""
        echo "  ln -sfn \"$resolved_installed\" \"$on_path\""
        echo ""
        warn "...or remove it and put $INSTALL_DIR ahead of it in PATH."
        echo ""
      elif [[ -z "$on_path" ]]; then
        missing_from_path=1
      fi
    done

    if [[ -n "$missing_from_path" ]]; then
      # Detect shell RC file
      local shell_rc="$HOME/.bashrc"
      case "${SHELL:-}" in
        */zsh)  shell_rc="$HOME/.zshrc" ;;
        */fish) shell_rc="" ;;
        */bash)
          if [[ "$(uname -s)" == "Darwin" ]]; then
            shell_rc="$HOME/.bash_profile"
          fi
          ;;
      esac

      if [[ -z "$shell_rc" ]]; then
        # fish shell
        warn "~/.local/bin is not in your PATH. Run this to fix it:"
        echo ""
        echo "  fish_add_path ~/.local/bin"
      else
        warn "~/.local/bin is not in your PATH. Run this to fix it:"
        echo ""
        echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> $shell_rc && source $shell_rc"
      fi
      echo ""
    fi
  else
    error "Installation failed - binary not found"
  fi
}

# Run installer
install_asd
