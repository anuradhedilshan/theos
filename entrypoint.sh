#!/usr/bin/env bash
set -euo pipefail

WEB_PORT="${PORT:-42617}"
HERMES_INTERNAL_PORT="${HERMES_INTERNAL_PORT:-8642}"
HERMES_DASHBOARD="${HERMES_DASHBOARD:-1}"
HERMES_DASHBOARD_PORT="${HERMES_DASHBOARD_PORT:-9119}"
HERMES_HOME="${HERMES_HOME:-/opt/data}"
HERMES_CMD="${HERMES_CMD:-gateway run}"
HERMES_MCP_TRANSPORT="${HERMES_MCP_TRANSPORT:-stdio}"

SYNCER_ADDR="0.0.0.0:${WEB_PORT}"
SYNCER_LOCAL="127.0.0.1:${WEB_PORT}"
SYNCER_CONFIG="${LIVESYNC_CONFIG_PATH:-/app/livesync/data/config.yaml}"
VAULT_DIR="${LIVESYNC_VAULT_DIR:-/app/livesync/vault}"
DB_PATH="${LIVESYNC_DB_PATH:-/app/livesync/data/metadata.db}"

echo "[entrypoint] Running as $(id)"
mkdir -p "${VAULT_DIR}" "$(dirname "${DB_PATH}")" "$(dirname "${SYNCER_CONFIG}")" \
  "${HERMES_HOME}" "${HERMES_HOME}/cron" "${HERMES_HOME}/sessions" "${HERMES_HOME}/memories" "${HERMES_HOME}/logs"

if id hermes >/dev/null 2>&1; then
  chown -R hermes:hermes "${HERMES_HOME}" "${VAULT_DIR}" "$(dirname "${DB_PATH}")" "$(dirname "${SYNCER_CONFIG}")" 2>/dev/null || true
else
  chown -R 10000:10000 "${HERMES_HOME}" 2>/dev/null || true
fi
chmod -R 0777 "${HERMES_HOME}" "${VAULT_DIR}" "$(dirname "${DB_PATH}")" 2>/dev/null || true

export HERMES_HOME
export API_SERVER_ENABLED="${API_SERVER_ENABLED:-true}"
export API_SERVER_HOST="127.0.0.1"
export API_SERVER_PORT="${HERMES_INTERNAL_PORT}"

DEFAULT_PASS="${LIVESYNC_MCP_AUTH_TOKEN:-${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD:-changeme}}"
export LIVESYNC_MCP_AUTH_TOKEN="${LIVESYNC_MCP_AUTH_TOKEN:-$DEFAULT_PASS}"
export HERMES_DASHBOARD_BASIC_AUTH_USERNAME="${HERMES_DASHBOARD_BASIC_AUTH_USERNAME:-admin}"
export HERMES_DASHBOARD_BASIC_AUTH_PASSWORD="${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD:-$DEFAULT_PASS}"

if [ "${LIVESYNC_MCP_AUTH_TOKEN}" = "changeme" ] || [ "${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD}" = "changeme" ]; then
  echo "[entrypoint] WARNING: Using default password 'changeme' (user=${HERMES_DASHBOARD_BASIC_AUTH_USERNAME}). Set LIVESYNC_MCP_AUTH_TOKEN or HERMES_DASHBOARD_BASIC_AUTH_PASSWORD for production."
fi

PROXY_TARGET="http://127.0.0.1:${HERMES_DASHBOARD_PORT}"
if [ "${HERMES_DASHBOARD}" != "1" ] && [ "${HERMES_DASHBOARD}" != "true" ]; then
  PROXY_TARGET="http://127.0.0.1:${HERMES_INTERNAL_PORT}"
fi

echo "[entrypoint] Starting obsidian-headless-syncer daemon on ${SYNCER_ADDR} (vault=${VAULT_DIR}, proxying non-MCP traffic to ${PROXY_TARGET})..."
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
  if [ -n "${DASHBOARD_PID:-}" ]; then
    kill -TERM "${DASHBOARD_PID}" 2>/dev/null || true
    wait "${DASHBOARD_PID}" 2>/dev/null || true
  fi
  if [ -n "${HERMES_PID:-}" ]; then
    kill -TERM "${HERMES_PID}" 2>/dev/null || true
    wait "${HERMES_PID}" 2>/dev/null || true
  fi
  kill -TERM "${SYNCER_PID}" 2>/dev/null || true
  wait "${SYNCER_PID}" 2>/dev/null || true
}
trap cleanup SIGTERM SIGINT

for i in $(seq 1 30); do
  if curl -sf "http://${SYNCER_LOCAL}/healthz" >/dev/null 2>&1; then
    echo "[entrypoint] obsidian-headless-syncer is healthy."
    break
  fi
  sleep 1
done

HERMES_CFG="${HERMES_HOME}/config.yaml"
touch "${HERMES_CFG}"
if ! grep -q "obsidian_syncer:" "${HERMES_CFG}"; then
  {
    echo ""
    if ! grep -q "^mcp_servers:" "${HERMES_CFG}"; then
      echo "mcp_servers:"
    fi
    echo "  obsidian_syncer:"
    if [ "${HERMES_MCP_TRANSPORT}" = "stdio" ]; then
      echo "    command: \"/usr/local/bin/obsidian-headless-syncer\""
      echo "    args:"
      echo "      - \"mcp\""
      echo "      - \"--config\""
      echo "      - \"${SYNCER_CONFIG}\""
      echo "      - \"--vault\""
      echo "      - \"${VAULT_DIR}\""
      echo "      - \"--db\""
      echo "      - \"${DB_PATH}\""
    else
      echo "    url: \"http://${SYNCER_LOCAL}/mcp\""
      if [ -n "${LIVESYNC_MCP_AUTH_TOKEN:-}" ]; then
        echo "    headers:"
        echo "      Authorization: \"Bearer ${LIVESYNC_MCP_AUTH_TOKEN}\""
      fi
    fi
  } >> "${HERMES_CFG}"
  echo "[entrypoint] Added obsidian_syncer MCP (${HERMES_MCP_TRANSPORT}) to ${HERMES_CFG}."
fi

HERMES_ENV="${HERMES_HOME}/.env"
touch "${HERMES_ENV}"
grep -q "^API_SERVER_ENABLED=" "${HERMES_ENV}" || echo "API_SERVER_ENABLED=${API_SERVER_ENABLED}" >> "${HERMES_ENV}"
grep -q "^API_SERVER_HOST=" "${HERMES_ENV}" || echo "API_SERVER_HOST=127.0.0.1" >> "${HERMES_ENV}"
grep -q "^API_SERVER_PORT=" "${HERMES_ENV}" || echo "API_SERVER_PORT=${HERMES_INTERNAL_PORT}" >> "${HERMES_ENV}"
if [ -n "${API_SERVER_KEY:-}" ] && ! grep -q "^API_SERVER_KEY=" "${HERMES_ENV}"; then
  echo "API_SERVER_KEY=${API_SERVER_KEY}" >> "${HERMES_ENV}"
fi
if [ -z "${HERMES_DASHBOARD_BASIC_AUTH_SECRET:-}" ]; then
  if grep -q "^HERMES_DASHBOARD_BASIC_AUTH_SECRET=" "${HERMES_ENV}"; then
    HERMES_DASHBOARD_BASIC_AUTH_SECRET="$(grep "^HERMES_DASHBOARD_BASIC_AUTH_SECRET=" "${HERMES_ENV}" | head -n1 | cut -d= -f2-)"
  else
    HERMES_DASHBOARD_BASIC_AUTH_SECRET="$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')"
    echo "HERMES_DASHBOARD_BASIC_AUTH_SECRET=${HERMES_DASHBOARD_BASIC_AUTH_SECRET}" >> "${HERMES_ENV}"
  fi
fi
export HERMES_DASHBOARD_BASIC_AUTH_SECRET
grep -q "^HERMES_DASHBOARD_BASIC_AUTH_USERNAME=" "${HERMES_ENV}" || echo "HERMES_DASHBOARD_BASIC_AUTH_USERNAME=${HERMES_DASHBOARD_BASIC_AUTH_USERNAME}" >> "${HERMES_ENV}"
grep -q "^HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=" "${HERMES_ENV}" || echo "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD}" >> "${HERMES_ENV}"

if id hermes >/dev/null 2>&1; then
  chown -R hermes:hermes "${HERMES_HOME}" 2>/dev/null || true
else
  chown -R 10000:10000 "${HERMES_HOME}" 2>/dev/null || true
fi
chmod -R 0777 "${HERMES_HOME}" 2>/dev/null || true

if [ "${HERMES_DASHBOARD}" = "1" ] || [ "${HERMES_DASHBOARD}" = "true" ]; then
  if ! grep -q "basic_auth:" "${HERMES_CFG}"; then
    echo "[entrypoint] Configuring Hermes Dashboard password for user '${HERMES_DASHBOARD_BASIC_AUTH_USERNAME}'..."
    printf '%s\n' "${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD}" | \
      hermes dashboard password --username "${HERMES_DASHBOARD_BASIC_AUTH_USERNAME}" --password-stdin >/dev/null || true
  fi
  echo "[entrypoint] Starting hermes dashboard (HERMES_DASHBOARD=${HERMES_DASHBOARD}) on 127.0.0.1:${HERMES_DASHBOARD_PORT}..."
  hermes dashboard --host 127.0.0.1 --port "${HERMES_DASHBOARD_PORT}" &
  DASHBOARD_PID=$!
fi

echo "[entrypoint] Starting hermes (${HERMES_CMD}) on 127.0.0.1:${HERMES_INTERNAL_PORT}..."
# shellcheck disable=SC2086
hermes ${HERMES_CMD} &
HERMES_PID=$!

wait -n "${SYNCER_PID}" "${HERMES_PID}"
exit $?
