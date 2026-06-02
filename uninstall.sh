#!/usr/bin/env bash
#
# Cortex Code Agent — universal uninstaller.
#
# Removes the managed service installed by install.sh and (optionally) the
# install directory:
#   - Linux   -> systemd unit       'cortex-code-agent.service'
#   - macOS   -> launchd daemon      'com.cortex-ai.code-agent'
#   - Windows -> Windows service     'CortexCodeAgent' (nssm, sc.exe fallback)
#
# Safe to run even if the agent is not installed: every step is best-effort and
# idempotent.
#
# Quick start:
#   curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/uninstall.sh | bash
#
# By default the service, the binary AND the install directory (incl. .env,
# logs, repos) are removed, plus the Linux service account.
#
# Environment knobs (all optional):
#   AGENT_INSTALL_DIR   install directory to remove
#                       (default: /opt/cortex-code-agent on Linux/macOS,
#                        C:\cortex-code-agent on Windows)
#   AGENT_SERVICE_USER  Linux service account to remove (default: cortex-agent)
#   AGENT_KEEP_DATA=1   keep the install directory and the service user — only
#                       stop/remove the service and delete the binary
set -euo pipefail

# --------------------------------------------------------------------------- #
# Constants (must match install.sh)
# --------------------------------------------------------------------------- #
BIN_NAME="cortex-code-agent"

LINUX_SERVICE="cortex-code-agent.service"
MACOS_LABEL="com.cortex-ai.code-agent"
WINDOWS_SERVICE="CortexCodeAgent"

DEFAULT_UNIX_DIR="/opt/cortex-code-agent"
DEFAULT_WIN_DIR="/c/cortex-code-agent"

OS=""

# --------------------------------------------------------------------------- #
# Logging helpers
# --------------------------------------------------------------------------- #
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# Resolve the human running this uninstaller, even under sudo (mirrors
# install.sh). Used to make sure we never delete the logged-in user's account.
login_user() {
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    printf '%s' "${SUDO_USER}"
    return
  fi
  local ln
  ln="$(logname 2>/dev/null || true)"
  if [ -n "$ln" ] && [ "$ln" != "root" ]; then
    printf '%s' "$ln"
    return
  fi
  id -un
}

# --------------------------------------------------------------------------- #
# OS detection
# --------------------------------------------------------------------------- #
detect_platform() {
  local uname_s
  uname_s="$(uname -s)"
  case "$uname_s" in
    Linux)                OS="linux" ;;
    Darwin)               OS="darwin" ;;
    MINGW*|MSYS*|CYGWIN*) OS="windows" ;;
    *) die "unsupported operating system: ${uname_s}" ;;
  esac
  log "Platform: ${OS}"
}

# Remove an install directory, guarding against empty/root paths.
remove_dir() {
  local dir="$1" sudo="${2:-}"
  if [ "${AGENT_KEEP_DATA:-0}" = "1" ]; then
    log "AGENT_KEEP_DATA=1 — keeping ${dir} (binary removed, data preserved)."
    return
  fi
  if [ -z "$dir" ] || [ "$dir" = "/" ]; then
    warn "refusing to remove suspicious directory path: '${dir}'"
    return
  fi
  if [ -d "$dir" ]; then
    $sudo rm -rf "$dir"
    log "Removed ${dir}"
  fi
}

# --------------------------------------------------------------------------- #
# Linux: systemd service
# --------------------------------------------------------------------------- #
uninstall_linux() {
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then sudo="sudo"; else
      die "root privileges required: install 'sudo' or run as root."
    fi
  fi

  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_UNIX_DIR}"
  local user="${AGENT_SERVICE_USER:-cortex-agent}"
  local unit="/etc/systemd/system/${LINUX_SERVICE}"

  if command -v systemctl >/dev/null 2>&1; then
    log "Stopping and disabling ${LINUX_SERVICE} ..."
    $sudo systemctl stop "$LINUX_SERVICE" 2>/dev/null || true
    $sudo systemctl disable "$LINUX_SERVICE" 2>/dev/null || true
    if [ -f "$unit" ]; then
      $sudo rm -f "$unit"
      log "Removed ${unit}"
    fi
    $sudo systemctl daemon-reload 2>/dev/null || true
    $sudo systemctl reset-failed "$LINUX_SERVICE" 2>/dev/null || true
  else
    warn "systemctl not found; skipping service removal."
  fi

  # Remove just the binary if data is being kept; otherwise the whole dir.
  if [ "${AGENT_KEEP_DATA:-0}" = "1" ]; then
    $sudo rm -f "${dir}/${BIN_NAME}" 2>/dev/null || true
    log "Removed binary ${dir}/${BIN_NAME}"
  else
    remove_dir "$dir" "$sudo"
    # Only remove synthetic service accounts the installer created. The agent
    # now defaults to running as the logged-in user, so never delete that user
    # (or any regular, non-system account / root).
    if id "$user" >/dev/null 2>&1; then
      local uid
      uid="$(id -u "$user" 2>/dev/null || echo 0)"
      if [ "$user" = "$(login_user)" ] || [ "$user" = "root" ] || [ "${uid:-0}" -ge 1000 ]; then
        log "Keeping account '${user}' (logged-in / regular user, not a synthetic service account)."
      else
        log "Removing service user '${user}' ..."
        $sudo userdel "$user" 2>/dev/null || warn "could not remove user '${user}' (in use?); remove manually if desired."
      fi
    fi
  fi

  log "Linux uninstall complete."
}

# --------------------------------------------------------------------------- #
# macOS: launchd LaunchDaemon
# --------------------------------------------------------------------------- #
uninstall_macos() {
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then sudo="sudo"; else
      die "root privileges required: run with sudo."
    fi
  fi

  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_UNIX_DIR}"
  local plist="/Library/LaunchDaemons/${MACOS_LABEL}.plist"

  log "Stopping launchd daemon ${MACOS_LABEL} ..."
  $sudo launchctl bootout "system/${MACOS_LABEL}" 2>/dev/null || true
  $sudo launchctl bootout system "$plist" 2>/dev/null || true
  if [ -f "$plist" ]; then
    $sudo rm -f "$plist"
    log "Removed ${plist}"
  fi

  if [ "${AGENT_KEEP_DATA:-0}" = "1" ]; then
    $sudo rm -f "${dir}/${BIN_NAME}" "${dir}/run.sh" 2>/dev/null || true
    log "Removed binary and wrapper in ${dir}"
  else
    remove_dir "$dir" "$sudo"
  fi

  log "macOS uninstall complete."
}

# --------------------------------------------------------------------------- #
# Windows (Git Bash / MSYS): Windows service via nssm, sc.exe fallback
# --------------------------------------------------------------------------- #
uninstall_windows() {
  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_WIN_DIR}"

  if command -v nssm >/dev/null 2>&1 && nssm status "$WINDOWS_SERVICE" >/dev/null 2>&1; then
    log "Removing Windows service '${WINDOWS_SERVICE}' via nssm ..."
    nssm stop "$WINDOWS_SERVICE" >/dev/null 2>&1 || true
    nssm remove "$WINDOWS_SERVICE" confirm >/dev/null 2>&1 || \
      warn "nssm remove failed; remove manually: nssm remove ${WINDOWS_SERVICE} confirm"
  elif command -v sc >/dev/null 2>&1 && sc query "$WINDOWS_SERVICE" >/dev/null 2>&1; then
    log "Removing Windows service '${WINDOWS_SERVICE}' via sc.exe ..."
    sc stop "$WINDOWS_SERVICE" >/dev/null 2>&1 || true
    sc delete "$WINDOWS_SERVICE" >/dev/null 2>&1 || \
      warn "sc delete failed (admin rights required?); remove manually."
  else
    warn "service '${WINDOWS_SERVICE}' not found (nssm/sc); skipping service removal."
  fi

  if [ "${AGENT_KEEP_DATA:-0}" = "1" ]; then
    rm -f "${dir}/${BIN_NAME}.exe" 2>/dev/null || true
    log "Removed binary ${dir}/${BIN_NAME}.exe"
  else
    remove_dir "$dir"
  fi

  log "Windows uninstall complete."
}

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #
main() {
  detect_platform
  case "$OS" in
    linux)   uninstall_linux ;;
    darwin)  uninstall_macos ;;
    windows) uninstall_windows ;;
    *)       die "unhandled OS: ${OS}" ;;
  esac
  log "Done."
}

main "$@"
