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
| **Hermes Webapp (New UI)** | `http://localhost:42617/` | User: `admin`, Password: `$LIVESYNC_MCP_AUTH_TOKEN` (default `changeme`) |
| **Obsidian Vault Board** | `http://localhost:42617/obsidian/` | Password: `$LIVESYNC_MCP_AUTH_TOKEN` (default `changeme`) |
| **MCP + OAuth 2.1** | `http://localhost:42617/mcp` | Bearer / OAuth 2.1 PKCE |
| **Health Check** | `http://localhost:42617/healthz` | Public |

## Storage Layout

| Purpose | Host Volume | Container Path |
|---|---|---|
| **Hermes State & Config** | `./hermes-data` | `/opt/data` (`config.yaml`, `cron/`, `sessions/`, `memories/`) |
| **Obsidian Plain Vault** | `./hermes-data/vault` | `/opt/data/vault` |
| **Obsidian Config & DB** | `./livesync-data` | `/app/livesync/data` (`config.yaml`, `metadata.db`) |

## How It Works
- `obsidian-headless-syncer daemon` listens on `0.0.0.0:$PORT` (`42617`), syncs `/opt/data/vault` with S3/R2, serves `/obsidian/` + `/mcp` + `/oauth/*`, and reverse-proxies `/*` to the **Hermes Gateway Webapp** (`127.0.0.1:9120`).
- `hermes gateway run` serves the new Webapp directly (`webapp.enabled: true` in `/opt/data/config.yaml`) and connects to `obsidian_syncer` MCP over `stdio`.

## Heroku Deployment (Lowest Cost: 1× Basic `web` Dyno + R2 Persistence)

On Heroku, a single **Basic `web` dyno ($7/mo)** stays awake 24/7 and runs both `obsidian-headless-syncer` and `hermes`. When `HERMES_R2_BACKUP_ENABLED=true` (enabled by default in `heroku.yml`), `entrypoint.sh` automatically restores `/opt/data` from Cloudflare R2 on boot, backs it up every 5 minutes, and flushes on `SIGTERM` (surviving Heroku's 24h dyno restarts without data loss).

```bash
heroku create your-app-name
heroku stack:set container -a your-app-name
heroku ps:type web=basic -a your-app-name

heroku config:set -a your-app-name \
  LIVESYNC_SETUP_URI='obsidian://setuplivesync?settings=...' \
  LIVESYNC_MCP_AUTH_TOKEN='your-strong-password' \
  OPENROUTER_API_KEY='sk-or-...' \
  HERMES_R2_BUCKET='your-hermes-bucket' \
  HERMES_R2_ENDPOINT='https://<account-id>.r2.cloudflarestorage.com' \
  HERMES_R2_ACCESS_KEY='...' \
  HERMES_R2_SECRET_KEY='...'

git push heroku main
```

Hermes state is stored only in your dedicated secondary R2 bucket (`HERMES_R2_BUCKET` under `HERMES_R2_PREFIX/`, default `hermes-state/`), completely separate from your Obsidian LiveSync bucket.
