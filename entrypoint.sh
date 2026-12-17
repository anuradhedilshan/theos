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

# Shared default auth for both Hermes Webapp (user: admin) and Obsidian /obsidian/ + /mcp
ADMIN_USER="${HERMES_ADMIN_USER:-admin}"
ADMIN_PASS="${LIVESYNC_MCP_AUTH_TOKEN:-${HERMES_ADMIN_PASS:-changeme}}"
export LIVESYNC_MCP_AUTH_TOKEN="${ADMIN_PASS}"
if [ "${ADMIN_PASS}" = "changeme" ]; then
  echo "[entrypoint] WARNING: Using default password 'changeme' (user=${ADMIN_USER}). Set LIVESYNC_MCP_AUTH_TOKEN in production."
fi

mkdir -p "${VAULT_DIR}" "$(dirname "${DB_PATH}")" "$(dirname "${SYNCER_CONFIG}")" \
  "${HERMES_HOME}" "${HERMES_HOME}/cron" "${HERMES_HOME}/sessions" "${HERMES_HOME}/memories" "${HERMES_HOME}/logs"

if [ -n "${LIVESYNC_SETUP_URI:-}" ] && [ ! -s "${SYNCER_CONFIG}" ]; then
  echo "[entrypoint] Importing LIVESYNC_SETUP_URI into ${SYNCER_CONFIG}..."
  if [ -n "${LIVESYNC_URI_PASSPHRASE:-}" ]; then
    obsidian-headless-syncer setup --config "${SYNCER_CONFIG}" --vault "${VAULT_DIR}" --db "${DB_PATH}" --uri-passphrase "${LIVESYNC_URI_PASSPHRASE}" "${LIVESYNC_SETUP_URI}" || true
  else
    obsidian-headless-syncer setup --config "${SYNCER_CONFIG}" --vault "${VAULT_DIR}" --db "${DB_PATH}" "${LIVESYNC_SETUP_URI}" || true
  fi
fi

# Cloudflare R2 state backup/restore for Hermes (/opt/data excluding /opt/data/vault)
yaml_s3_val() {
  awk -v k="$1" '
    /^s3:/ { in_s3=1; next }
    /^[^ ]/ { in_s3=0 }
    in_s3 && $1 == k":" {
      sub(/^[^:]+:[[:space:]]*/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit
    }
  ' "${SYNCER_CONFIG}" 2>/dev/null || true
}

R2_BACKUP_ENABLED="${HERMES_R2_BACKUP_ENABLED:-true}"
R2_ENDPOINT="${HERMES_R2_ENDPOINT:-${LIVESYNC_S3_ENDPOINT:-$(yaml_s3_val endpoint)}}"
R2_BUCKET="${HERMES_R2_BUCKET:-${LIVESYNC_S3_BUCKET:-$(yaml_s3_val bucket)}}"
R2_ACCESS_KEY="${HERMES_R2_ACCESS_KEY:-${LIVESYNC_S3_ACCESS_KEY:-$(yaml_s3_val access_key)}}"
R2_SECRET_KEY="${HERMES_R2_SECRET_KEY:-${LIVESYNC_S3_SECRET_KEY:-$(yaml_s3_val secret_key)}}"
R2_PREFIX="${HERMES_R2_PREFIX:-_hermes_state}"
R2_BACKUP_INTERVAL="${HERMES_R2_BACKUP_INTERVAL:-300}"
R2_READY="false"

if [ "${R2_BACKUP_ENABLED}" = "true" ] && [ -n "${R2_ENDPOINT}" ] && [ -n "${R2_BUCKET}" ] && [ -n "${R2_ACCESS_KEY}" ] && [ -n "${R2_SECRET_KEY}" ]; then
  export RCLONE_CONFIG_R2_TYPE="s3"
  export RCLONE_CONFIG_R2_PROVIDER="Cloudflare"
  export RCLONE_CONFIG_R2_ACCESS_KEY_ID="${R2_ACCESS_KEY}"
  export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="${R2_SECRET_KEY}"
  export RCLONE_CONFIG_R2_ENDPOINT="${R2_ENDPOINT}"
  export RCLONE_CONFIG_R2_ACL="private"
  R2_READY="true"
fi

R2_EXCLUDES=(
  --exclude "vault/**"
  --exclude "*.lock"
  --exclude "*.sock"
  --exclude "gateway.pid"
  --exclude "cache/**"
  --exclude "audio_cache/**"
  --exclude "image_cache/**"
  --exclude ".local/**"
)

backup_hermes_to_r2() {
  if [ "${R2_READY}" = "true" ]; then
    rclone sync "${HERMES_HOME}" "r2:${R2_BUCKET}/${R2_PREFIX}/hermes" "${R2_EXCLUDES[@]}" --fast-list --quiet || true
  fi
}

if [ "${R2_READY}" = "true" ]; then
  echo "[entrypoint] Restoring Hermes state from r2:${R2_BUCKET}/${R2_PREFIX}/hermes..."
  rclone copy "r2:${R2_BUCKET}/${R2_PREFIX}/hermes" "${HERMES_HOME}" "${R2_EXCLUDES[@]}" --fast-list --quiet || true
fi

chown -R 10000:10000 "${HERMES_HOME}" 2>/dev/null || true
chmod -R 0777 "${HERMES_HOME}" "${VAULT_DIR}" "$(dirname "${DB_PATH}")" 2>/dev/null || true

export HERMES_HOME
export API_SERVER_ENABLED="${API_SERVER_ENABLED:-true}"
export API_SERVER_HOST="127.0.0.1"
export API_SERVER_PORT="${HERMES_INTERNAL_PORT}"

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

chmod -R 0777 "${HERMES_HOME}" 2>/dev/null || true

if [ "${R2_READY}" = "true" ] && [ "${R2_BACKUP_INTERVAL}" -gt 0 ] 2>/dev/null; then
  (
    while true; do
      sleep "${R2_BACKUP_INTERVAL}"
      backup_hermes_to_r2
    done
  ) &
  BACKUP_PID=$!
  echo "[entrypoint] R2 state backup enabled (every ${R2_BACKUP_INTERVAL}s -> r2:${R2_BUCKET}/${R2_PREFIX}/hermes)."
fi

echo "[entrypoint] Starting hermes (${HERMES_CMD})..."
# shellcheck disable=SC2086
hermes ${HERMES_CMD} &
HERMES_PID=$!

wait -n "${SYNCER_PID}" "${HERMES_PID}"
exit $?
