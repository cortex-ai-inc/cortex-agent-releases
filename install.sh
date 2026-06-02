#!/usr/bin/env bash
#
# Cortex Code Agent — universal installer.
#
# Downloads a prebuilt release binary from this PUBLIC releases repo and installs
# it, then sets up (or updates) a managed service on the host:
#   - Linux   -> systemd unit       'cortex-code-agent.service'
#   - macOS   -> launchd daemon      'com.cortex-ai.code-agent'
#   - Windows -> Windows service     'CortexCodeAgent' (via nssm, sc.exe fallback)
#
# The repo is public, so no token is needed — assets are pulled straight from the
# GitHub release CDN.
#
# Quick start (bind the agent to a node — the command shown in the UI after
# "Add Node" already fills in the hash and backend address for you):
#   curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/install.sh \
#     | AGENT_BIND_HASH=<hash> BACKEND_GRPC_ADDR=<host:port> bash
#
# Re-running is safe and idempotent: the service is created only if missing; the
# binary is always updated and the service restarted. AGENT_BIND_HASH and
# BACKEND_GRPC_ADDR are re-synced into the .env on every run (without clobbering
# the rest of the file).
#
# Environment knobs (all optional):
#   AGENT_BIND_HASH     bind credential issued by the backend when the node was
#                       added in the UI. Written to .env; the agent authenticates
#                       with it and registers under this machine's hostname.
#   BACKEND_GRPC_ADDR   host:port of the backend gRPC server (written to .env).
#   GRPC_USE_TLS        "true"/"false" — TLS to the backend (written to .env).
#                       Use true when the gRPC endpoint terminates TLS (e.g. 443).
#   MAX_CONCURRENT_TASKS  max simultaneous tasks the agent runs (written to .env).
#   AGENT_RELEASE_TAG   unset = newest STABLE release (default)
#                       vX.Y.Z = pin an exact version
#                       latest = the rolling prerelease built from main
#   AGENT_INSTALL_DIR   install directory
#                       (default: /opt/cortex-code-agent on Linux/macOS,
#                        C:\cortex-code-agent on Windows)
#   AGENT_SERVICE_USER  Linux/macOS service account (default: the user running
#                       the installer — the logged-in user, resolved through
#                       sudo; root on macOS)
#   AGENT_NO_SERVICE=1  install/update the binary only, skip all service setup
set -euo pipefail

# --------------------------------------------------------------------------- #
# Constants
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
# Resolve the human running this installer, even under `sudo` / `curl | sudo
# bash` (where `id -un` would report root). Used as the default service account
# so the agent runs as the logged-in user rather than a synthetic one.
# --------------------------------------------------------------------------- #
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
# OS / arch detection -> published asset name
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
# Download + checksum verification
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

# Atomic install: install_binary <dest> [sudo]
install_binary() {
  local dest="$1" sudo="${2:-}"
  $sudo mkdir -p "$(dirname "$dest")"
  if command -v install >/dev/null 2>&1; then
    $sudo install -m 0755 "${WORKDIR}/${ASSET}" "$dest"
  else
    $sudo cp "${WORKDIR}/${ASSET}" "$dest"
    $sudo chmod 0755 "$dest" 2>/dev/null || true
  fi
  log "Installed binary -> ${dest}"
}

# Write the .env config file: write_env <path> <home_value> [sudo]
write_env() {
  local path="$1" home_value="$2" sudo="${3:-}"
  $sudo tee "$path" >/dev/null <<ENVEOF
IS_RELEASE=true
LOG_LEVEL=INFO
GIN_MODE=release
GORM_LOG_LEVEL=WARN
HOME=${home_value}
ENVEOF
  log "Wrote ${path}"
}

# Upsert KEY=VALUE into an env file (replace an existing line or append a new
# one). No-op when value is empty. Works on GNU/BSD without relying on sed -i.
upsert_env_var() {
  local path="$1" key="$2" value="$3" sudo="${4:-}"
  [ -n "$value" ] || return 0
  $sudo touch "$path"
  local tmp
  tmp="$(mktemp)"
  $sudo grep -vE "^${key}=" "$path" > "$tmp" 2>/dev/null || true
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  $sudo cp "$tmp" "$path"
  rm -f "$tmp"
}

# Ensure the bind credential and backend address are present in the .env. Runs
# on every invocation (including re-installs) so a freshly issued AGENT_BIND_HASH
# always lands in the config — without clobbering the rest of the file.
ensure_bind_config() {
  local path="$1" sudo="${2:-}"
  upsert_env_var "$path" "AGENT_BIND_HASH" "${AGENT_BIND_HASH:-}" "$sudo"
  upsert_env_var "$path" "BACKEND_GRPC_ADDR" "${BACKEND_GRPC_ADDR:-}" "$sudo"
  upsert_env_var "$path" "GRPC_USE_TLS" "${GRPC_USE_TLS:-}" "$sudo"
  upsert_env_var "$path" "MAX_CONCURRENT_TASKS" "${MAX_CONCURRENT_TASKS:-}" "$sudo"
  if [ -n "${AGENT_BIND_HASH:-}" ]; then
    log "Bind credential written to ${path}"
  else
    warn "AGENT_BIND_HASH not provided — set it in ${path} (or re-run with the command shown in the UI) before the agent can register."
  fi
}

# --------------------------------------------------------------------------- #
# Linux: systemd service (idempotent)
# --------------------------------------------------------------------------- #
install_linux() {
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then sudo="sudo"; else
      die "root privileges required: install 'sudo' or run as root."
    fi
  fi

  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_UNIX_DIR}"
  local user="${AGENT_SERVICE_USER:-$(login_user)}"
  local dest="${dir}/${BIN_NAME}"

  # Service account. Defaults to the user running the installer (the logged-in
  # user, resolved through sudo) so the agent runs under a real account instead
  # of a synthetic 'cortex-agent' system user. Only created when it does not
  # already exist — i.e. an explicit AGENT_SERVICE_USER naming a new account.
  if ! id "$user" >/dev/null 2>&1; then
    log "Creating service user '${user}' ..."
    $sudo useradd --system --no-create-home --shell /usr/sbin/nologin "$user"
  fi
  # Use the account's actual primary group (a logged-in user may not have a
  # same-named group, unlike a freshly-created system user).
  local group
  group="$(id -gn "$user" 2>/dev/null || echo "$user")"
  log "Service will run as ${user}:${group}"

  log "Preparing ${dir} ..."
  $sudo mkdir -p "${dir}/repos" "${dir}/logs"

  install_binary "$dest" "$sudo"

  # Seed .env only when absent (never clobber operator config).
  if [ ! -f "${dir}/.env" ]; then
    write_env "${dir}/.env" "${dir}" "$sudo"
    warn "Review ${dir}/.env (backend address, bind hash, etc.) before relying on the service."
  fi
  # Always sync the bind credential + backend address (idempotent).
  ensure_bind_config "${dir}/.env" "$sudo"

  $sudo chown -R "${user}:${group}" "$dir"
  $sudo chmod 750 "$dest"

  if [ "${AGENT_NO_SERVICE:-0}" = "1" ]; then
    warn "AGENT_NO_SERVICE=1 — binary installed, systemd service skipped."
    return
  fi

  command -v systemctl >/dev/null 2>&1 || {
    warn "systemctl not found; binary installed but service not configured."
    return
  }

  local unit="/etc/systemd/system/${LINUX_SERVICE}"
  if [ ! -f "$unit" ]; then
    log "Installing systemd unit ${unit} ..."
    $sudo tee "$unit" >/dev/null <<UNITEOF
[Unit]
Description=Cortex Code Agent - automated coding agent via Claude Code CLI
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=simple
User=${user}
Group=${group}
ExecStart=${dest}
WorkingDirectory=${dir}

# Environment
EnvironmentFile=${dir}/.env

# Restart policy
Restart=on-failure
RestartSec=5
StartLimitIntervalSec=60
StartLimitBurst=3

# Security hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=true
ReadWritePaths=${dir}

# Resource limits
LimitNOFILE=65536
TasksMax=4096

# Logging
StandardOutput=journal
StandardError=journal
SyslogIdentifier=cortex-code-agent

[Install]
WantedBy=multi-user.target
UNITEOF
    $sudo systemctl daemon-reload
    $sudo systemctl enable "$LINUX_SERVICE"
    log "Service installed and enabled at boot."
  else
    log "systemd unit already present; reloading."
    $sudo systemctl daemon-reload
  fi

  # Update path: (re)start so the freshly installed binary takes effect.
  if $sudo systemctl restart "$LINUX_SERVICE"; then
    log "Service '${LINUX_SERVICE}' (re)started."
  else
    warn "service restart failed — inspect: journalctl -u ${LINUX_SERVICE} -e"
  fi
  log "Status: sudo systemctl status ${LINUX_SERVICE}"
}

# --------------------------------------------------------------------------- #
# macOS: launchd LaunchDaemon (idempotent)
# --------------------------------------------------------------------------- #
install_macos() {
  local sudo=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1; then sudo="sudo"; else
      die "root privileges required: run with sudo."
    fi
  fi

  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_UNIX_DIR}"
  local dest="${dir}/${BIN_NAME}"
  local wrapper="${dir}/run.sh"

  log "Preparing ${dir} ..."
  $sudo mkdir -p "${dir}/repos" "${dir}/logs"

  install_binary "$dest" "$sudo"

  if [ ! -f "${dir}/.env" ]; then
    write_env "${dir}/.env" "${dir}" "$sudo"
    warn "Review ${dir}/.env (backend address, bind hash, etc.) before relying on the service."
  fi
  # Always sync the bind credential + backend address (idempotent).
  ensure_bind_config "${dir}/.env" "$sudo"

  if [ "${AGENT_NO_SERVICE:-0}" = "1" ]; then
    warn "AGENT_NO_SERVICE=1 — binary installed, launchd service skipped."
    log "Run manually: ${dest}"
    return
  fi

  # launchd has no EnvironmentFile; a tiny wrapper sources .env so it stays the
  # single source of config (parity with the Linux unit).
  $sudo tee "$wrapper" >/dev/null <<WRAPEOF
#!/bin/sh
set -a
. "${dir}/.env"
set +a
exec "${dest}"
WRAPEOF
  $sudo chmod 0755 "$wrapper"

  local user_block=""
  if [ -n "${AGENT_SERVICE_USER:-}" ]; then
    user_block="
  <key>UserName</key>
  <string>${AGENT_SERVICE_USER}</string>"
  fi

  local plist="/Library/LaunchDaemons/${MACOS_LABEL}.plist"
  if [ ! -f "$plist" ]; then
    log "Installing launchd daemon ${plist} ..."
    $sudo tee "$plist" >/dev/null <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${MACOS_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${wrapper}</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${dir}</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${dir}/logs/agent.out.log</string>
  <key>StandardErrorPath</key>
  <string>${dir}/logs/agent.err.log</string>${user_block}
</dict>
</plist>
PLISTEOF
    $sudo chmod 0644 "$plist"
  else
    log "launchd plist already present; reloading."
  fi

  # Reload + restart (modern launchctl, macOS 10.11+).
  $sudo launchctl bootout system "$plist" 2>/dev/null || true
  $sudo launchctl bootstrap system "$plist"
  $sudo launchctl enable "system/${MACOS_LABEL}"
  $sudo launchctl kickstart -k "system/${MACOS_LABEL}"
  log "Service '${MACOS_LABEL}' (re)started."
  log "Status: sudo launchctl print system/${MACOS_LABEL}"
}

# --------------------------------------------------------------------------- #
# Windows (Git Bash / MSYS): Windows service via nssm, sc.exe fallback
# --------------------------------------------------------------------------- #
win_path() {
  # /c/foo/bar -> C:\foo\bar (prefers cygpath; the sed fallback yields a valid
  # lowercase-drive path like c:\foo\bar, which Windows accepts just the same).
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s' "$1" | sed -E 's#^/([a-zA-Z])/#\1:\\#; s#/#\\#g'
  fi
}

install_windows() {
  local dir="${AGENT_INSTALL_DIR:-$DEFAULT_WIN_DIR}"
  local dest="${dir}/${BIN_NAME}.exe"

  log "Preparing ${dir} ..."
  mkdir -p "${dir}/repos" "${dir}/logs"

  install_binary "$dest"

  if [ ! -f "${dir}/.env" ]; then
    write_env "${dir}/.env" "$(win_path "$dir")"
    warn "Review ${dir}/.env (backend address, bind hash, etc.) before relying on the service."
  fi
  # Always sync the bind credential + backend address (idempotent).
  ensure_bind_config "${dir}/.env"

  local exe_win dir_win out_win err_win
  exe_win="$(win_path "$dest")"
  dir_win="$(win_path "$dir")"
  out_win="$(win_path "${dir}/logs/agent.out.log")"
  err_win="$(win_path "${dir}/logs/agent.err.log")"

  if [ "${AGENT_NO_SERVICE:-0}" = "1" ]; then
    warn "AGENT_NO_SERVICE=1 — binary installed, Windows service skipped."
    log "Run manually: ${exe_win}"
    return
  fi

  if command -v nssm >/dev/null 2>&1; then
    log "Configuring Windows service '${WINDOWS_SERVICE}' via nssm ..."
    if ! sc query "$WINDOWS_SERVICE" >/dev/null 2>&1; then
      nssm install "$WINDOWS_SERVICE" "$exe_win"
    fi
    nssm set "$WINDOWS_SERVICE" AppDirectory "$dir_win"
    nssm set "$WINDOWS_SERVICE" AppStdout "$out_win"
    nssm set "$WINDOWS_SERVICE" AppStderr "$err_win"
    nssm set "$WINDOWS_SERVICE" Start SERVICE_AUTO_START

    # Pass .env (minus comments/blanks) as extra service environment.
    local env_args=()
    while IFS= read -r line; do
      env_args+=("$line")
    done < <(grep -vE '^[[:space:]]*(#|$)' "${dir}/.env" || true)
    if [ "${#env_args[@]}" -gt 0 ]; then
      nssm set "$WINDOWS_SERVICE" AppEnvironmentExtra "${env_args[@]}"
    fi

    nssm restart "$WINDOWS_SERVICE" || nssm start "$WINDOWS_SERVICE" || \
      warn "could not start ${WINDOWS_SERVICE}; check: nssm status ${WINDOWS_SERVICE}"
    log "Service '${WINDOWS_SERVICE}' configured. Status: nssm status ${WINDOWS_SERVICE}"
  else
    warn "nssm not found. nssm is strongly recommended — the agent binary is not"
    warn "SCM-aware, so a raw sc.exe service typically exits with error 1053."
    warn "Install it (e.g. 'choco install nssm' or https://nssm.cc) and re-run."
    if command -v sc >/dev/null 2>&1; then
      log "Attempting best-effort sc.exe service (may not stay running) ..."
      sc create "$WINDOWS_SERVICE" binPath= "$exe_win" start= auto || \
        warn "sc create failed (service may already exist or admin rights are required)."
      sc start "$WINDOWS_SERVICE" || \
        warn "sc start failed — install nssm for a reliable service."
    fi
    log "Binary is installed at ${exe_win}; add ${dir_win} to PATH to run it directly."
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
    linux)   install_linux ;;
    darwin)  install_macos ;;
    windows) install_windows ;;
    *)       die "unhandled OS: ${OS}" ;;
  esac
  log "Done."
}

main "$@"
