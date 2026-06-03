# Cortex Agent — Releases

Prebuilt release binaries for the **Cortex Code Agent**. This repository hosts
**only the compiled artifacts and the installer** — no source code. Binaries are
published automatically by the agent's CI on every push to `main` and on every
`v*` tag.

## Install / update

One line, on Linux, macOS, or Windows (Git Bash / MSYS):

```bash
curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/install.sh | bash
```

> **To bind the agent to a node**, copy the ready-to-run command from the
> **"Add Node"** screen in the Cortex UI. It's the same script with the node's
> bind credential and config already filled in, e.g.:
>
> ```bash
> curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/install.sh \
>   | AGENT_BIND_HASH=<hash> BACKEND_GRPC_ADDR=your-backend:443 GRPC_USE_TLS=true MAX_CONCURRENT_TASKS=1 bash
> ```
>
> Those four values are written to `<install-dir>/.env` (and re-synced on every
> re-run). Without `AGENT_BIND_HASH` the agent installs but cannot register.

The installer downloads the right binary for your platform, verifies its
checksum, installs it, and sets up (or updates) a managed service:

| OS | Service manager | Service name |
|----|-----------------|--------------|
| Linux | systemd | `cortex-code-agent.service` |
| macOS | launchd | `com.cortex-ai.code-agent` |
| Windows | Windows service (via [`nssm`](https://nssm.cc); `sc.exe` fallback) | `CortexCodeAgent` |

Re-running the installer is safe and idempotent: the service is created only if
it doesn't already exist, the binary is always updated, and the service is
restarted so the new version takes effect.

> **Just want to bump the version of an agent that's already installed?** Use
> [`update.sh`](#update-an-existing-install) instead — it only swaps the binary
> and restarts the service, without touching your `.env`, service account, or
> service definition.

## Supported platforms

| Asset | OS / arch |
|-------|-----------|
| `cortex-code-agent-linux-amd64` | Linux x86-64 |
| `cortex-code-agent-darwin-amd64` | macOS Intel |
| `cortex-code-agent-darwin-arm64` | macOS Apple Silicon |
| `cortex-code-agent-windows-amd64.exe` | Windows x86-64 |

> There is currently **no `linux-arm64`** build; the installer exits with a clear
> message on that platform.

Each release also ships a `checksums.txt` (sha256) used by the installer to
verify the download.

## Options

All optional, set as environment variables before running the installer:

| Variable | Default | Purpose |
|----------|---------|---------|
| `AGENT_RELEASE_TAG` | newest **stable** release | `vX.Y.Z` pins a version; `latest` installs the rolling prerelease built from `main` |
| `AGENT_INSTALL_DIR` | `/opt/cortex-code-agent` (Linux/macOS), `C:\cortex-code-agent` (Windows) | Install directory |
| `AGENT_SERVICE_USER` | the user running the installer — the logged-in user (Linux), `root` (macOS) | Service account the agent runs as |
| `AGENT_NO_SERVICE` | unset | Set to `1` to install/update the binary only and skip service setup |

Examples:

```bash
# Pin an exact version
AGENT_RELEASE_TAG=v1.2.3 bash -c "$(curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/install.sh)"

# Track the rolling 'latest' (main) prerelease
AGENT_RELEASE_TAG=latest bash -c "$(curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/install.sh)"

# Just drop the binary, no service
AGENT_NO_SERVICE=1 bash -c "$(curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/install.sh)"
```

## Update an existing install

Already have the agent running and just want to move it to a newer version?
[`update.sh`](update.sh) does exactly that — and **nothing else**. It downloads
the requested release, verifies its checksum, swaps the binary in place
(preserving its owner/permissions), and restarts the existing service.

It does **not** reinstall from scratch and does **not** remove anything:

- it **requires** an existing install — if the binary isn't there it stops with
  a clear message pointing you at `install.sh`;
- it **never touches `.env`** — your `AGENT_BIND_HASH`, backend address and other
  config stay exactly as they are;
- it **never** creates service accounts or rewrites the systemd/launchd/nssm
  service definition — it only restarts whatever is already configured.

One line, on Linux, macOS, or Windows (Git Bash / MSYS):

```bash
curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/update.sh | bash
```

By default it updates to the newest **stable** release. To target a specific
version, set `AGENT_RELEASE_TAG`:

```bash
# Update to an exact version
AGENT_RELEASE_TAG=v1.2.3 bash -c "$(curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/update.sh)"

# Move to the rolling 'latest' (main) prerelease
AGENT_RELEASE_TAG=latest bash -c "$(curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/update.sh)"
```

Options (environment variables):

| Variable | Default | Purpose |
|----------|---------|---------|
| `AGENT_RELEASE_TAG` | newest **stable** release | `vX.Y.Z` pins a version; `latest` is the rolling prerelease built from `main` |
| `AGENT_INSTALL_DIR` | `/opt/cortex-code-agent` (Linux/macOS), `C:\cortex-code-agent` (Windows) | Install directory to update |
| `AGENT_NO_RESTART` | unset | Set to `1` to swap the binary only and leave the service for you to restart |

> Runs as root where needed (uses `sudo` automatically on Linux/macOS). On
> Windows the service is stopped before the swap (the running `.exe` is locked)
> and started again afterwards.

## Uninstall

One line, same platforms (Linux, macOS, Windows / Git Bash):

```bash
curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/uninstall.sh | bash
```

This stops and removes the managed service, deletes the binary, removes the
install directory (`.env`, `logs/`, `repos/`), and — on Linux — removes the
service account. It's safe and idempotent: it won't error if the agent isn't
installed.

| OS | What it removes |
|----|-----------------|
| Linux | `cortex-code-agent.service` (stop + disable + delete unit), `daemon-reload`, install dir, and any *synthetic* service account (never the logged-in / regular user) |
| macOS | `com.cortex-ai.code-agent` launchd daemon (`bootout`), plist, wrapper, install dir |
| Windows | `CortexCodeAgent` service (via `nssm remove`, `sc delete` fallback), install dir |

Options (environment variables):

| Variable | Default | Purpose |
|----------|---------|---------|
| `AGENT_INSTALL_DIR` | `/opt/cortex-code-agent` (Linux/macOS), `C:\cortex-code-agent` (Windows) | Install directory to remove |
| `AGENT_SERVICE_USER` | `cortex-agent` | Linux service account to remove — only removed if it's a synthetic system account; the logged-in / regular user is always kept |
| `AGENT_KEEP_DATA` | unset | Set to `1` to keep the install directory and service account — only stop/remove the service and delete the binary |

Examples:

```bash
# Keep .env / logs / repos, just remove the service + binary
AGENT_KEEP_DATA=1 bash -c "$(curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/uninstall.sh)"

# Custom install directory
AGENT_INSTALL_DIR=/srv/cortex bash -c "$(curl -fsSL https://raw.githubusercontent.com/cortex-ai-inc/cortex-agent-releases/main/uninstall.sh)"
```

> Runs as root where needed (uses `sudo` automatically on Linux/macOS). Reinstall
> any time by re-running the install command from the "Add Node" screen.

## Configuration

The agent reads its configuration from environment variables; the service
manager loads them from `<install-dir>/.env`. The recommended path is to use the
command from the **"Add Node"** screen — the installer writes (and re-syncs on
every run) `AGENT_BIND_HASH`, `BACKEND_GRPC_ADDR`, `GRPC_USE_TLS` and
`MAX_CONCURRENT_TASKS` into that `.env` for you.

If you configure manually, set these and restart the service:

```bash
IS_RELEASE=true
LOG_LEVEL=INFO
BACKEND_GRPC_ADDR=your-backend:443
GRPC_USE_TLS=true            # when the backend gRPC terminates TLS (e.g. Nginx :443)
AGENT_BIND_HASH=<hash from the Add Node screen>
MAX_CONCURRENT_TASKS=1
```

> The agent identifies itself by its **bind hash** (not a name): on first connect
> the backend resolves the node and the node's name becomes this machine's
> hostname. There is no `NODE_NAME`.

## Managing the service

**Linux (systemd)**
```bash
sudo systemctl status  cortex-code-agent
sudo systemctl restart cortex-code-agent
sudo journalctl -u cortex-code-agent -f
```

**macOS (launchd)**
```bash
sudo launchctl print     system/com.cortex-ai.code-agent
sudo launchctl kickstart -k system/com.cortex-ai.code-agent   # restart
tail -f /opt/cortex-code-agent/logs/agent.err.log
```

**Windows (nssm)**
```bash
nssm status  CortexCodeAgent
nssm restart CortexCodeAgent
# logs: C:\cortex-code-agent\logs\agent.out.log / agent.err.log
```

## Prerequisite: Docker

By default the agent runs each task inside an isolated Docker (DinD) sandbox, so
the host needs a working Docker engine. On Linux, ensure the service account can
reach the Docker socket (e.g. add it to the `docker` group), or run with
`DOCKER_ENABLED=false` in `.env` to execute tasks directly on the host.
