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
VAULT_DIR="${LIVESYNC_VAULT_DIR:-/app/livesync/vault}"
DB_PATH="${LIVESYNC_DB_PATH:-/app/livesync/data/metadata.db}"

# Shared default auth for both Hermes Webapp (user: admin) and Obsidian /obsidian/ + /mcp
ADMIN_USER="${HERMES_ADMIN_USER:-admin}"
ADMIN_PASS="${LIVESYNC_MCP_AUTH_TOKEN:-${HERMES_ADMIN_PASS:-changeme}}"
export LIVESYNC_MCP_AUTH_TOKEN="${ADMIN_PASS}"
if [ "${ADMIN_PASS}" = "changeme" ]; then
  echo "[entrypoint] WARNING: Using default password 'changeme' (user=${ADMIN_USER}). Set LIVESYNC_MCP_AUTH_TOKEN in production."
fi

# Isolate LiveSync (/app/livesync) and Hermes (/opt/data) storage with container-writable perms
mkdir -p "${VAULT_DIR}" "$(dirname "${DB_PATH}")" "$(dirname "${SYNCER_CONFIG}")" \
  "${HERMES_HOME}" "${HERMES_HOME}/cron" "${HERMES_HOME}/sessions" "${HERMES_HOME}/memories" "${HERMES_HOME}/logs"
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

if [ -n "${LIVESYNC_SETUP_URI:-}" ] && [ ! -s "${SYNCER_CONFIG}" ]; then
  echo "[entrypoint] Importing LIVESYNC_SETUP_URI into ${SYNCER_CONFIG}..."
  if [ -n "${LIVESYNC_URI_PASSPHRASE:-}" ]; then
    obsidian-headless-syncer setup --config "${SYNCER_CONFIG}" --vault "${VAULT_DIR}" --db "${DB_PATH}" --uri-passphrase "${LIVESYNC_URI_PASSPHRASE}" "${LIVESYNC_SETUP_URI}" || true
  else
    obsidian-headless-syncer setup --config "${SYNCER_CONFIG}" --vault "${VAULT_DIR}" --db "${DB_PATH}" "${LIVESYNC_SETUP_URI}" || true
  fi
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
  for pid in "${HERMES_PID:-}" "${SYNCER_PID:-}"; do
    [ -n "${pid}" ] && kill -TERM "${pid}" 2>/dev/null || true
  done
  wait 2>/dev/null || true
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

echo "[entrypoint] Starting hermes (${HERMES_CMD})..."
# shellcheck disable=SC2086
hermes ${HERMES_CMD} &
HERMES_PID=$!

wait -n "${SYNCER_PID}" "${HERMES_PID}"
exit $?
