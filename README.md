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
| `AGENT_SERVICE_USER` | `cortex-agent` (Linux), `root` (macOS) | Service account |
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

## Configuration

The installer seeds `<install-dir>/.env` (only if it doesn't already exist) with
sensible defaults. Edit it to point the agent at your backend, then restart the
service. The agent reads its configuration from environment variables; the
service manager loads them from this `.env`.

Common settings (see the agent docs for the full list):

```bash
IS_RELEASE=true
LOG_LEVEL=INFO
BACKEND_GRPC_ADDR=your-backend:50051
NODE_NAME=agent-prod-01
MAX_CONCURRENT_TASKS=1
```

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
