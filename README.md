# theos

Single-image Docker stack combining **[Hermes Agent](https://hermes-agent.nousresearch.com/docs/user-guide/docker)** (`nousresearch/hermes-agent:latest`) with **[obsidian-livesync-headless](https://github.com/anuradhedilshan/obsidian-livesync-headless)** on a single HTTP port (`$PORT` / `42617`).

## Architecture

- **`obsidian-headless-syncer daemon`** listens on `0.0.0.0:$PORT` (`42617`):
  - Syncs `/app/livesync/vault` bi-directionally with Cloudflare R2 / S3 using Obsidian LiveSync E2EE.
  - Serves `/obsidian/` (Vault Board: Markdown viewer/editor, live sync status & logs, token manager), `/mcp`, `/sse`, `/oauth/*`, and `/healthz`.
  - Reverse-proxies all other routes (`/*`) to **Hermes Web Dashboard** on `http://127.0.0.1:9119` (controlled by `HERMES_DASHBOARD=1` / `HERMES_DASHBOARD_PORT`).
- **`hermes gateway run`** stores persistent state/memory in `/opt/data` and is automatically configured in `/opt/data/config.yaml` to connect to `obsidian_syncer` MCP (`stdio` by default, or `http` via `HERMES_MCP_TRANSPORT=http`).

## Quick Start

```bash
export LIVESYNC_SETUP_URI='obsidian://setuplivesync?settings=...'
export LIVESYNC_MCP_AUTH_TOKEN='your-secret-token'
export OPENROUTER_API_KEY='sk-or-...'

docker compose up -d --build
```

- **Hermes Web Dashboard:** `http://localhost:42617/` (Username: `admin`, Password: your `LIVESYNC_MCP_AUTH_TOKEN` or `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`, defaults to `changeme`)
- **Obsidian Vault Board:** `http://localhost:42617/obsidian/` (Password: your `LIVESYNC_MCP_AUTH_TOKEN`, defaults to `changeme`)
- **MCP Endpoint:** `http://localhost:42617/mcp`
- **Health Check:** `http://localhost:42617/healthz`
- **Hermes State:** `./hermes-data` -> `/opt/data` (`config.yaml` for Hermes)
- **Plain Vault:** `./livesync-vault` -> `/app/livesync/vault`
- **LiveSync Data:** `./livesync-data` -> `/app/livesync/data` (`config.yaml` and `metadata.db` for LiveSync)

## Pinning Syncer Version

By default, `Dockerfile` installs the `latest` release from `anuradhedilshan/obsidian-livesync-headless`. To pin a specific version:

```bash
docker compose build --build-arg SYNCER_VERSION=v1.0.1
```

## Heroku Container Deployment

```bash
heroku create your-app-name
heroku stack:set container -a your-app-name
heroku config:set -a your-app-name \
  LIVESYNC_SETUP_URI='obsidian://setuplivesync?settings=...' \
  LIVESYNC_MCP_AUTH_TOKEN='your-secret-token' \
  OPENROUTER_API_KEY='sk-or-...'
git push heroku main
```
