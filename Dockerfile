FROM nousresearch/hermes-agent:latest
USER root

ARG TARGETARCH
ARG SYNCER_VERSION=latest

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl tar unzip && rm -rf /var/lib/apt/lists/*

ADD https://api.github.com/repos/rclone/rclone/releases/latest /tmp/rclone-latest.json

RUN ARCH="${TARGETARCH:-amd64}" \
 && RCLONE_TAG="$(sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' /tmp/rclone-latest.json | head -n1)" \
 && curl -fsSL "https://github.com/rclone/rclone/releases/download/v${RCLONE_TAG}/rclone-v${RCLONE_TAG}-linux-${ARCH}.zip" -o /tmp/rclone.zip \
 && unzip -jq /tmp/rclone.zip "*/rclone" -d /usr/local/bin \
 && chmod 0755 /usr/local/bin/rclone \
 && rclone version \
 && rm -f /tmp/rclone.zip /tmp/rclone-latest.json

# Invalidates Docker cache automatically whenever a new GitHub Release is published
ADD https://api.github.com/repos/anuradhedilshan/obsidian-livesync-headless/releases/latest /tmp/latest-release.json

RUN ARCH="${TARGETARCH:-amd64}" \
 && if [ "${SYNCER_VERSION}" = "latest" ]; then \
      TAG="$(sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' /tmp/latest-release.json | head -n1)"; \
    else \
      TAG="${SYNCER_VERSION#v}"; \
    fi \
 && curl -fsSL "https://github.com/anuradhedilshan/obsidian-livesync-headless/releases/download/v${TAG}/obsidian-headless-syncer_${TAG}_linux_${ARCH}.tar.gz" \
    -o /tmp/syncer.tar.gz \
 && curl -fsSL "https://github.com/anuradhedilshan/obsidian-livesync-headless/releases/download/v${TAG}/checksums.txt" \
    -o /tmp/checksums.txt \
 && (cd /tmp && grep "obsidian-headless-syncer_${TAG}_linux_${ARCH}.tar.gz" checksums.txt | sed "s/obsidian-headless-syncer_${TAG}_linux_${ARCH}.tar.gz/syncer.tar.gz/" | sha256sum -c -) \
 && mkdir -p /tmp/syncer-unpack \
 && tar -xzf /tmp/syncer.tar.gz -C /tmp/syncer-unpack \
 && BIN_PATH="$(find /tmp/syncer-unpack -type f -name obsidian-headless-syncer | head -n1)" \
 && test -n "${BIN_PATH}" \
 && install -m 0755 "${BIN_PATH}" /usr/local/bin/obsidian-headless-syncer \
 && /usr/local/bin/obsidian-headless-syncer version \
 && rm -rf /tmp/syncer.tar.gz /tmp/checksums.txt /tmp/syncer-unpack /tmp/latest-release.json

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

WORKDIR /app
RUN mkdir -p /app/livesync/data /opt/data /opt/data/vault /opt/data/cron \
 && chmod 0750 /app/livesync /app/livesync/data /opt/data /opt/data/vault /opt/data/cron

ENV LIVESYNC_VAULT_DIR=/opt/data/vault \
    LIVESYNC_DB_PATH=/app/livesync/data/metadata.db \
    LIVESYNC_CONFIG_PATH=/app/livesync/data/config.yaml \
    LIVESYNC_MCP_ENABLED=true \
    HERMES_HOME=/opt/data \
    HERMES_CMD="gateway run" \
    HERMES_MCP_TRANSPORT=stdio \
    HERMES_WEBAPP_ENABLED=true \
    HERMES_WEBAPP_PORT=9120 \
    HERMES_INTERNAL_PORT=8642 \
    API_SERVER_ENABLED=true \
    API_SERVER_HOST=127.0.0.1 \
    API_SERVER_PORT=8642 \
    PORT=42617

EXPOSE 42617
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD curl -sf "http://127.0.0.1:${PORT:-42617}/healthz" || exit 1
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
