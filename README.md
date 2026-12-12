# theos

Single-image Docker stack combining **[Hermes Agent](https://hermesagent.com/docs/user-guide/docker)** (`nousresearch/hermes-agent:latest`) with **[obsidian-livesync-headless](https://github.com/anuradhedilshan/obsidian-livesync-headless)** on a single HTTP port (`$PORT` / `42617`).

## Quick Start

```bash
export LIVESYNC_SETUP_URI='obsidian://setuplivesync?settings=...'
export LIVESYNC_MCP_AUTH_TOKEN='your-strong-password'
export OPENROUTER_API_KEY='sk-or-...'

docker compose up -d --build
```

## Endpoints & Credentials

| Service | URL | Login |
|---|---|---|
| **Hermes Web Dashboard** | `http://localhost:42617/` | User: `admin`, Password: `$LIVESYNC_MCP_AUTH_TOKEN` (default `changeme`) |
| **Obsidian Vault Board** | `http://localhost:42617/obsidian/` | Password: `$LIVESYNC_MCP_AUTH_TOKEN` (default `changeme`) |
| **MCP + OAuth 2.1** | `http://localhost:42617/mcp` | Bearer / OAuth 2.1 PKCE |
| **Health Check** | `http://localhost:42617/healthz` | Public |

## Storage Layout

| Purpose | Host Volume | Container Path |
|---|---|---|
| **Hermes State & Config** | `./hermes-data` | `/opt/data` (`config.yaml`, `cron/`, `sessions/`, `memories/`) |
| **Obsidian Plain Vault** | `./livesync-vault` | `/app/livesync/vault` |
| **Obsidian Config & DB** | `./livesync-data` | `/app/livesync/data` (`config.yaml`, `metadata.db`) |

## How It Works
- `obsidian-headless-syncer daemon` listens on `0.0.0.0:$PORT` (`42617`), syncs `/app/livesync/vault` with S3/R2, serves `/obsidian/` + `/mcp` + `/oauth/*`, and reverse-proxies `/*` to `hermes dashboard` (`127.0.0.1:9119`, enabled via `HERMES_DASHBOARD=1`).
- `hermes gateway run` runs alongside it and connects to `obsidian_syncer` MCP over `stdio` (configured automatically in `/opt/data/config.yaml`).
