#!/usr/bin/env bash
#
# Cortex Code Agent — universal updater.
#
# Updates the version of an AGENT THAT IS ALREADY INSTALLED: it swaps the
# binary for the requested release and restarts the existing managed service.
# It does NOT install from scratch and does NOT remove anything:
#   - it requires an existing install (binary present in the install dir);
#   - it NEVER touches .env (your bind hash / backend config stays intact);
#   - it NEVER creates service accounts or rewrites the systemd/launchd/nssm
#     service definition — it only restarts whatever is already configured.
#
# If the agent is NOT installed yet, this script stops with a clear message and
# points you at install.sh. To install from scratch use install.sh; to remove
# it use uninstall.sh.
#
# Quick start (update to the newest stable release):
#   curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/update.sh | bash
#
# Update to a specific version:
#   curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/update.sh \
#     | AGENT_RELEASE_TAG=v1.2.3 bash
#
# Environment knobs (all optional):
#   AGENT_RELEASE_TAG   unset = newest STABLE release (default)
#                       vX.Y.Z = pin an exact version
#                       latest = the rolling prerelease built from main
#   AGENT_INSTALL_DIR   install directory to update
#                       (default: /opt/cortex-code-agent on Linux/macOS,
#                        C:\cortex-code-agent on Windows)
#   AGENT_NO_RESTART=1  swap the binary only, do not restart the service
set -euo pipefail

# --------------------------------------------------------------------------- #
# Constants (must match install.sh)
# --------------------------------------------------------------------------- #
REPO="cortex-ai-inc/cortex-agent-releases"
BASE_URL="https://github.com/${REPO}/releases"
BIN_NAME="cortex-code-agent"

LINUX_SERVICE="cortex-code-agent.service"
MACOS_LABEL="com.cortex-ai.code-agent"
WINDOWS_SERVICE="CortexCodeAgent"

DEFAULT_UNIX_DIR="/opt/cortex-code-agent"
DEFAULT_WIN_DIR="/c/cortex-code-agent"

# Populated by detect_platform / resolve_urls / download.
OS=""
ARCH=""
ASSET=""
ASSET_URL=""
SUMS_URL=""
WORKDIR=""

# --------------------------------------------------------------------------- #
# Logging helpers
# --------------------------------------------------------------------------- #
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# --------------------------------------------------------------------------- #
# OS / arch detection -> published asset name (mirrors install.sh)
# --------------------------------------------------------------------------- #
detect_platform() {
  local uname_s uname_m
  uname_s="$(uname -s)"
  uname_m="$(uname -m)"

  case "$uname_s" in
    Linux)                OS="linux" ;;
    Darwin)               OS="darwin" ;;
    MINGW*|MSYS*|CYGWIN*) OS="windows" ;;
    *) die "unsupported operating system: ${uname_s}" ;;
  esac

  case "$uname_m" in
    x86_64|amd64)  ARCH="amd64" ;;
    arm64|aarch64) ARCH="arm64" ;;
    *) die "unsupported architecture: ${uname_m}" ;;
  esac

  # Only these four combinations are published by the release workflow.
  case "${OS}-${ARCH}" in
    linux-amd64)   ASSET="cortex-code-agent-linux-amd64" ;;
    darwin-amd64)  ASSET="cortex-code-agent-darwin-amd64" ;;
    darwin-arm64)  ASSET="cortex-code-agent-darwin-arm64" ;;
    windows-amd64) ASSET="cortex-code-agent-windows-amd64.exe" ;;
    *)
      die "no published build for ${OS}/${ARCH}. Supported: linux-amd64, darwin-amd64, darwin-arm64, windows-amd64." ;;
  esac

  log "Platform: ${OS}/${ARCH} -> asset ${ASSET}"
}

# --------------------------------------------------------------------------- #
# Resolve download URLs (public repo: no auth, CDN-served, not rate limited)
# --------------------------------------------------------------------------- #
resolve_urls() {
  local tag="${AGENT_RELEASE_TAG:-}"
  if [ -z "$tag" ]; then
    # '/releases/latest/download' resolves the newest NON-prerelease.
    ASSET_URL="${BASE_URL}/latest/download/${ASSET}"
    SUMS_URL="${BASE_URL}/latest/download/checksums.txt"
    log "Target: newest stable release"
  else
    # Explicit tag path; also the only way to reach the rolling 'latest' prerelease.
    ASSET_URL="${BASE_URL}/download/${tag}/${ASSET}"
    SUMS_URL="${BASE_URL}/download/${tag}/checksums.txt"
    log "Target: release tag '${tag}'"
  fi
}

# --------------------------------------------------------------------------- #
# Download + checksum verification (mirrors install.sh)
# --------------------------------------------------------------------------- #
sha256_cmd() {
  if command -v sha256sum >/dev/null 2>&1; then
    echo "sha256sum"
  elif command -v shasum >/dev/null 2>&1; then
    echo "shasum -a 256"
  else
    echo ""
  fi
}

download() {
  command -v curl >/dev/null 2>&1 || die "curl is required but not found."

  WORKDIR="$(mktemp -d)"
  trap 'rm -rf "$WORKDIR"' EXIT

  log "Downloading ${ASSET} ..."
  curl -fSL --retry 3 --retry-delay 2 -o "${WORKDIR}/${ASSET}" "$ASSET_URL" \
    || die "download failed: ${ASSET_URL}"
  [ -s "${WORKDIR}/${ASSET}" ] || die "downloaded asset is empty."

  if curl -fSL --retry 3 --retry-delay 2 -o "${WORKDIR}/checksums.txt" "$SUMS_URL" 2>/dev/null; then
    local sha
    sha="$(sha256_cmd)"
    if [ -z "$sha" ]; then
      warn "no sha256 tool (sha256sum/shasum) found; skipping checksum verification."
    else
      log "Verifying checksum ..."
      local expected actual
      expected="$(grep " ${ASSET}\$" "${WORKDIR}/checksums.txt" | awk '{print $1}')"
      [ -n "$expected" ] || die "no checksum entry for ${ASSET} in checksums.txt."
      actual="$(cd "$WORKDIR" && $sha "$ASSET" | awk '{print $1}')"
      [ "$expected" = "$actual" ] || die "checksum mismatch for ${ASSET} (expected ${expected}, got ${actual})."
      log "Checksum OK."
    fi
  else
    warn "checksums.txt not available; skipping checksum verification."
  fi

  chmod +x "${WORKDIR}/${ASSET}" 2>/dev/null || true
}

# Atomic in-place binary swap that PRESERVES the existing file's owner and mode.
# Unlike install.sh's install_binary, this never changes ownership: an update
# must not silently re-home the binary under a different account.
#
#   swap_binary <dest> [sudo]
swap_binary() {
  local dest="$1" sudo="${2:-}"
  [ -f "$dest" ] || die "no existing binary at ${dest} — the agent is not installed here. Use install.sh to install it first."

  # Capture the current owner so we can restore it after the swap. `install
  # --reference` is not portable (GNU only), so we read+re-apply explicitly.
  # stat flags differ between GNU and BSD/macOS — try both.
  local owner=""
  owner="$(stat -c '%U:%G' "$dest" 2>/dev/null \
           || stat -f '%Su:%Sg' "$dest" 2>/dev/null \
           || true)"

  if command -v install >/dev/null 2>&1; then
    $sudo install -m 0755 "${WORKDIR}/${ASSET}" "$dest"
  else
    $sudo cp "${WORKDIR}/${ASSET}" "$dest"
    $sudo chmod 0755 "$dest" 2>/dev/null || true
  fi

  if [ -n "$owner" ] && [ "$owner" != ":" ]; then
    $sudo chown "$owner" "$dest" 2>/dev/null || true
  fi
  log "Updated binary -> ${dest} (owner preserved: ${owner:-unchanged})"
}

# --------------------------------------------------------------------------- #
# Linux: swap binary + restart existing systemd service
# --------------------------------------------------------------------------- #
update_linux() {
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then sudo="sudo"; else
      die "root privileges required: install 'sudo' or run as root."
    fi
  fi

  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_UNIX_DIR}"
  local dest="${dir}/${BIN_NAME}"

  swap_binary "$dest" "$sudo"

  if [ "${AGENT_NO_RESTART:-0}" = "1" ]; then
    warn "AGENT_NO_RESTART=1 — binary updated, service NOT restarted."
    return
  fi

  if ! command -v systemctl >/dev/null 2>&1; then
    warn "systemctl not found; binary updated but no service to restart."
    return
  fi

  local unit="/etc/systemd/system/${LINUX_SERVICE}"
  if [ ! -f "$unit" ]; then
    warn "systemd unit ${unit} not found — binary updated, but no managed service to restart."
    warn "If you run the agent another way, restart it manually. To set up the service, run install.sh."
    return
  fi

  if $sudo systemctl restart "$LINUX_SERVICE"; then
    log "Service '${LINUX_SERVICE}' restarted on the new binary."
  else
    warn "service restart failed — inspect: journalctl -u ${LINUX_SERVICE} -e"
  fi
  log "Status: sudo systemctl status ${LINUX_SERVICE}"
}

# --------------------------------------------------------------------------- #
# macOS: swap binary + restart existing launchd daemon
# --------------------------------------------------------------------------- #
update_macos() {
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then sudo="sudo"; else
      die "root privileges required: run with sudo."
    fi
  fi

  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_UNIX_DIR}"
  local dest="${dir}/${BIN_NAME}"

  swap_binary "$dest" "$sudo"

  if [ "${AGENT_NO_RESTART:-0}" = "1" ]; then
    warn "AGENT_NO_RESTART=1 — binary updated, service NOT restarted."
    return
  fi

  local plist="/Library/LaunchDaemons/${MACOS_LABEL}.plist"
  if [ ! -f "$plist" ]; then
    warn "launchd plist ${plist} not found — binary updated, but no managed service to restart."
    warn "Run it manually (${dest}) or run install.sh to set up the service."
    return
  fi

  # kickstart -k stops then restarts the already-loaded service on the new binary.
  if $sudo launchctl kickstart -k "system/${MACOS_LABEL}"; then
    log "Service '${MACOS_LABEL}' restarted on the new binary."
  else
    warn "could not restart ${MACOS_LABEL}; check: sudo launchctl print system/${MACOS_LABEL}"
  fi
  log "Status: sudo launchctl print system/${MACOS_LABEL}"
}

# --------------------------------------------------------------------------- #
# Windows (Git Bash / MSYS): swap binary + restart existing service
# --------------------------------------------------------------------------- #
win_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s' "$1" | sed -E 's#^/([a-zA-Z])/#\1:\\#; s#/#\\#g'
  fi
}

update_windows() {
  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_WIN_DIR}"
  local dest="${dir}/${BIN_NAME}.exe"
  local exe_win
  exe_win="$(win_path "$dest")"

  [ -f "$dest" ] || die "no existing binary at ${exe_win} — the agent is not installed here. Use install.sh to install it first."

  # On Windows a running service locks the .exe, so stop it before swapping.
  local svc_present=0
  if command -v nssm >/dev/null 2>&1 && nssm status "$WINDOWS_SERVICE" >/dev/null 2>&1; then
    svc_present=1
    log "Stopping '${WINDOWS_SERVICE}' (nssm) before swapping the binary ..."
    nssm stop "$WINDOWS_SERVICE" >/dev/null 2>&1 || warn "could not stop ${WINDOWS_SERVICE}; the swap may fail if the .exe is locked."
  elif command -v sc >/dev/null 2>&1 && sc query "$WINDOWS_SERVICE" >/dev/null 2>&1; then
    svc_present=1
    log "Stopping '${WINDOWS_SERVICE}' (sc.exe) before swapping the binary ..."
    sc stop "$WINDOWS_SERVICE" >/dev/null 2>&1 || warn "could not stop ${WINDOWS_SERVICE}; the swap may fail if the .exe is locked."
    sleep 2
  fi

  swap_binary "$dest"

  if [ "${AGENT_NO_RESTART:-0}" = "1" ]; then
    warn "AGENT_NO_RESTART=1 — binary updated, service NOT restarted."
    [ "$svc_present" -eq 1 ] && warn "the service '${WINDOWS_SERVICE}' was stopped and left stopped; start it when ready."
    return
  fi

  if [ "$svc_present" -eq 0 ]; then
    warn "service '${WINDOWS_SERVICE}' not found (nssm/sc) — binary updated, nothing to restart."
    log "Run it manually: ${exe_win} (or run install.sh to set up the service)."
    return
  fi

  if command -v nssm >/dev/null 2>&1 && nssm status "$WINDOWS_SERVICE" >/dev/null 2>&1; then
    nssm start "$WINDOWS_SERVICE" >/dev/null 2>&1 || warn "could not start ${WINDOWS_SERVICE}; check: nssm status ${WINDOWS_SERVICE}"
    log "Service '${WINDOWS_SERVICE}' started on the new binary. Status: nssm status ${WINDOWS_SERVICE}"
  elif command -v sc >/dev/null 2>&1; then
    sc start "$WINDOWS_SERVICE" >/dev/null 2>&1 || warn "could not start ${WINDOWS_SERVICE}; check: sc query ${WINDOWS_SERVICE}"
    log "Service '${WINDOWS_SERVICE}' started on the new binary. Status: sc query ${WINDOWS_SERVICE}"
  fi
}

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #
main() {
  detect_platform
  resolve_urls
  download
  case "$OS" in
    linux)   update_linux ;;
    darwin)  update_macos ;;
    windows) update_windows ;;
    *)       die "unhandled OS: ${OS}" ;;
  esac
  log "Update complete."
}

main "$@"
