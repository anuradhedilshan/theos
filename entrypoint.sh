#!/usr/bin/env bash
set -euo pipefail

WEB_PORT="${PORT:-42617}"
HERMES_INTERNAL_PORT="${HERMES_INTERNAL_PORT:-8642}"
HERMES_WEBAPP_ENABLED="${HERMES_WEBAPP_ENABLED:-true}"
HERMES_WEBAPP_PORT="${HERMES_WEBAPP_PORT:-9120}"
HERMES_HOME="${HERMES_HOME:-/opt/data}"
HERMES_CMD="${HERMES_CMD:-gateway run}"
HERMES_MCP_TRANSPORT="${HERMES_MCP_TRANSPORT:-stdio}"

SYNCER_ADDR="0.0.0.0:${WEB_PORT}"
SYNCER_LOCAL="127.0.0.1:${WEB_PORT}"
SYNCER_CONFIG="${LIVESYNC_CONFIG_PATH:-/app/livesync/data/config.yaml}"
VAULT_DIR="${LIVESYNC_VAULT_DIR:-/opt/data/vault}"
DB_PATH="${LIVESYNC_DB_PATH:-/app/livesync/data/metadata.db}"

log_info()  { echo "[entrypoint] INFO  $(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
log_warn()  { echo "[entrypoint] WARN  $(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >&2; }
log_error() { echo "[entrypoint] ERROR $(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >&2; }

# Shared default auth for both Hermes Webapp (user: admin) and Obsidian /obsidian/ + /mcp
ADMIN_USER="${HERMES_ADMIN_USER:-admin}"
ADMIN_PASS="${LIVESYNC_MCP_AUTH_TOKEN:-${HERMES_ADMIN_PASS:-changeme}}"
export LIVESYNC_MCP_AUTH_TOKEN="${ADMIN_PASS}"
if [ "${ADMIN_PASS}" = "changeme" ]; then
  if [ -n "${DYNO:-}" ]; then
    log_error "Refusing to start on Heroku with default password 'changeme'. Set LIVESYNC_MCP_AUTH_TOKEN via heroku config:set."
    exit 1
  fi
  log_warn "Using default password 'changeme' (user=${ADMIN_USER}). Set LIVESYNC_MCP_AUTH_TOKEN before exposing publicly."
fi

mkdir -p "${VAULT_DIR}" "$(dirname "${DB_PATH}")" "$(dirname "${SYNCER_CONFIG}")" \
  "${HERMES_HOME}" "${HERMES_HOME}/cron" "${HERMES_HOME}/sessions" "${HERMES_HOME}/memories" "${HERMES_HOME}/logs"

if [ -n "${LIVESYNC_SETUP_URI:-}" ]; then
  if [ -s "${SYNCER_CONFIG}" ]; then
    log_info "Existing LiveSync config found at ${SYNCER_CONFIG}; skipping LIVESYNC_SETUP_URI import."
  else
    log_info "Importing LIVESYNC_SETUP_URI into ${SYNCER_CONFIG}..."
    setup_args=(--config "${SYNCER_CONFIG}" --vault "${VAULT_DIR}" --db "${DB_PATH}")
    if [ -n "${LIVESYNC_URI_PASSPHRASE:-}" ]; then
      setup_args+=(--uri-passphrase "${LIVESYNC_URI_PASSPHRASE}")
    fi
    if ! LIVESYNC_SETUP_URI="" obsidian-headless-syncer setup "${setup_args[@]}" "${LIVESYNC_SETUP_URI}"; then
      log_error "Failed to decode LIVESYNC_SETUP_URI (wrong LIVESYNC_URI_PASSPHRASE, or a 7-day Time-bound Setup URI has expired)."
      log_warn "Export a fresh Setup URI (use 'Compatible (no time limit)' for long-lived env vars) or configure LIVESYNC_S3_* directly."
    else
      log_info "Imported Setup URI into ${SYNCER_CONFIG}."
    fi
  fi
fi

# Once config.yaml exists, unset LIVESYNC_SETUP_URI so daemon uses the saved config.yaml
# and won't fail on future restarts after a 7-day Time-bound Setup URI expires.
if [ -s "${SYNCER_CONFIG}" ]; then
  unset LIVESYNC_SETUP_URI LIVESYNC_URI_PASSPHRASE
fi

# Cloudflare R2 secondary storage backup/restore for Hermes (/opt/data excluding /opt/data/vault)
# Always uses dedicated HERMES_R2_* credentials (never falls back to the Obsidian LiveSync bucket).
R2_BACKUP_ENABLED="${HERMES_R2_BACKUP_ENABLED:-true}"
R2_ENDPOINT="${HERMES_R2_ENDPOINT:-}"
R2_BUCKET="${HERMES_R2_BUCKET:-}"
R2_ACCESS_KEY="${HERMES_R2_ACCESS_KEY:-}"
R2_SECRET_KEY="${HERMES_R2_SECRET_KEY:-}"
R2_PREFIX="${HERMES_R2_PREFIX:-hermes-state}"
R2_BACKUP_INTERVAL="${HERMES_R2_BACKUP_INTERVAL:-300}"
R2_READY="false"

if [ "${R2_BACKUP_ENABLED}" = "true" ] && [ -n "${R2_ENDPOINT}" ] && [ -n "${R2_BUCKET}" ] && [ -n "${R2_ACCESS_KEY}" ] && [ -n "${R2_SECRET_KEY}" ]; then
  export RCLONE_CONFIG_R2_TYPE="s3"
  export RCLONE_CONFIG_R2_PROVIDER="Cloudflare"
  export RCLONE_CONFIG_R2_REGION="auto"
  export RCLONE_CONFIG_R2_ACCESS_KEY_ID="${R2_ACCESS_KEY}"
  export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="${R2_SECRET_KEY}"
  export RCLONE_CONFIG_R2_ENDPOINT="${R2_ENDPOINT%/}"
  export RCLONE_CONFIG_R2_NO_CHECK_BUCKET="true"
  R2_READY="true"
elif [ "${R2_BACKUP_ENABLED}" = "true" ]; then
  log_warn "HERMES_R2_BUCKET/ENDPOINT/ACCESS_KEY/SECRET_KEY not set; skipping Hermes R2 backup."
fi

R2_EXCLUDES=(
  --exclude "vault/**"
  --exclude ".env"
  --exclude ".env.*"
  --exclude "*.lock"
  --exclude "*.sock"
  --exclude "gateway.pid"
  --exclude "cache/**"
  --exclude "audio_cache/**"
  --exclude "image_cache/**"
  --exclude ".local/**"
)

R2_DEST="r2:${R2_BUCKET}"
if [ -n "${R2_PREFIX}" ]; then
  R2_DEST="r2:${R2_BUCKET}/${R2_PREFIX#/}"
fi

backup_hermes_to_r2() {
  if [ "${R2_READY}" = "true" ]; then
    if ! rclone sync "${HERMES_HOME}" "${R2_DEST}" "${R2_EXCLUDES[@]}" --fast-list --quiet; then
      log_warn "R2 backup sync to ${R2_DEST} failed."
    fi
  fi
}

if [ "${R2_READY}" = "true" ]; then
  log_info "Restoring Hermes state from ${R2_DEST}..."
  if ! rclone copy "${R2_DEST}" "${HERMES_HOME}" "${R2_EXCLUDES[@]}" --fast-list --quiet; then
    log_warn "R2 restore from ${R2_DEST} failed or bucket prefix is empty; starting with local state."
  fi
fi

chmod 0750 "${HERMES_HOME}" "${VAULT_DIR}" "$(dirname "${DB_PATH}")" 2>/dev/null || true
[ -f "${SYNCER_CONFIG}" ] && chmod 0600 "${SYNCER_CONFIG}" 2>/dev/null || true

export HERMES_HOME
export API_SERVER_ENABLED="${API_SERVER_ENABLED:-true}"
export API_SERVER_HOST="127.0.0.1"
export API_SERVER_PORT="${HERMES_INTERNAL_PORT}"
export API_SERVER_KEY="${API_SERVER_KEY:-${ADMIN_PASS}}"

PROXY_TARGET="http://127.0.0.1:${HERMES_WEBAPP_PORT}"
if [ "${HERMES_WEBAPP_ENABLED}" != "true" ] && [ "${HERMES_WEBAPP_ENABLED}" != "1" ]; then
  PROXY_TARGET="http://127.0.0.1:${HERMES_INTERNAL_PORT}"
fi

echo "[entrypoint] Starting obsidian-headless-syncer on ${SYNCER_ADDR} (proxying /* -> ${PROXY_TARGET})..."
obsidian-headless-syncer daemon \
  --config "${SYNCER_CONFIG}" \
  --vault "${VAULT_DIR}" \
  --db "${DB_PATH}" \
  --mcp \
  --mcp-addr "${SYNCER_ADDR}" \
  --mcp-proxy-upstream "${PROXY_TARGET}" &
SYNCER_PID=$!

cleanup() {
  echo "[entrypoint] Shutting down..."
  for pid in "${BACKUP_PID:-}" "${HERMES_PID:-}" "${SYNCER_PID:-}"; do
    [ -n "${pid}" ] && kill -TERM "${pid}" 2>/dev/null || true
  done
  wait "${HERMES_PID:-}" 2>/dev/null || true
  wait "${SYNCER_PID:-}" 2>/dev/null || true
  if [ "${R2_READY}" = "true" ]; then
    echo "[entrypoint] Flushing final Hermes state backup to R2..."
    backup_hermes_to_r2
  fi
}
trap cleanup SIGTERM SIGINT

for _ in $(seq 1 30); do
  curl -sf "http://${SYNCER_LOCAL}/healthz" >/dev/null 2>&1 && break
  sleep 1
done

# Register obsidian_syncer MCP server and Gateway Webapp in Hermes config.yaml
HERMES_CFG="${HERMES_HOME}/config.yaml"
touch "${HERMES_CFG}"

if ! grep -q "obsidian_syncer:" "${HERMES_CFG}"; then
  {
    echo ""
    grep -q "^mcp_servers:" "${HERMES_CFG}" || echo "mcp_servers:"
    echo "  obsidian_syncer:"
    if [ "${HERMES_MCP_TRANSPORT}" = "stdio" ]; then
      echo "    command: \"/usr/local/bin/obsidian-headless-syncer\""
      echo "    args: [\"mcp\", \"--config\", \"${SYNCER_CONFIG}\", \"--vault\", \"${VAULT_DIR}\", \"--db\", \"${DB_PATH}\"]"
    else
      echo "    url: \"http://${SYNCER_LOCAL}/mcp\""
      echo "    headers:"
      echo "      Authorization: \"Bearer ${LIVESYNC_MCP_AUTH_TOKEN}\""
    fi
  } >> "${HERMES_CFG}"
  echo "[entrypoint] Registered obsidian_syncer MCP (${HERMES_MCP_TRANSPORT}) in ${HERMES_CFG}."
fi

if [ "${HERMES_WEBAPP_ENABLED}" = "true" ] || [ "${HERMES_WEBAPP_ENABLED}" = "1" ]; then
  if ! grep -q "^webapp:" "${HERMES_CFG}"; then
    {
      echo ""
      echo "webapp:"
      echo "  enabled: true"
      echo "  host: 0.0.0.0"
      echo "  port: ${HERMES_WEBAPP_PORT}"
      if [ -n "${HERMES_WEBAPP_PUBLIC_URL:-}" ]; then
        echo "  public_url: \"${HERMES_WEBAPP_PUBLIC_URL}\""
      fi
    } >> "${HERMES_CFG}"
    echo "[entrypoint] Enabled Hermes Gateway Webapp on 0.0.0.0:${HERMES_WEBAPP_PORT}."
  fi
  if ! grep -q "basic_auth:" "${HERMES_CFG}"; then
    printf '%s\n' "${ADMIN_PASS}" | hermes webapp password --username "${ADMIN_USER}" --password-stdin >/dev/null || true
  fi
fi

chmod 0750 "${HERMES_HOME}" 2>/dev/null || true
[ -f "${HERMES_CFG}" ] && chmod 0600 "${HERMES_CFG}" 2>/dev/null || true

if [ "${R2_READY}" = "true" ] && [ "${R2_BACKUP_INTERVAL}" -gt 0 ] 2>/dev/null; then
  (
    while true; do
      sleep "${R2_BACKUP_INTERVAL}"
      backup_hermes_to_r2
    done
  ) &
  BACKUP_PID=$!
  echo "[entrypoint] R2 state backup enabled (every ${R2_BACKUP_INTERVAL}s -> ${R2_DEST})."
fi

echo "[entrypoint] Starting hermes (${HERMES_CMD})..."
# shellcheck disable=SC2086
hermes ${HERMES_CMD} &
HERMES_PID=$!

wait -n "${SYNCER_PID}" "${HERMES_PID}"
exit $?
