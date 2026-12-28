# Obsidian tool radar: research watcher + Claude Code (headless) + Self-hosted LiveSync CLI
# Versions are pinned here and bumped by Renovate PRs (renovate.json).

# LiveSync CLI: copied from the official image (literal tag so Renovate can bump it).
# Match it to the LiveSync plugin version on your Obsidian devices.
FROM ghcr.io/vrtmrz/livesync-cli:1.0.59-cli@sha256:3d14dd0581804d832bcc86e55e7fa6dc6f85ea3460f9df0da5b39632de51cb42 AS livesync

# Same base as the upstream CLI image, so its prebuilt native modules fit.
FROM node:22-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e

RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 ca-certificates tini gosu \
 && rm -rf /var/lib/apt/lists/*

# renovate: datasource=npm depName=@anthropic-ai/claude-code
ARG CLAUDE_CODE_VERSION=2.1.353
RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
 && npm cache clean --force

COPY --from=livesync /app /opt/livesync
COPY vault_research_watcher.py /app/vault_research_watcher.py
COPY skills/deepscope /opt/deepscope
COPY --chmod=755 docker/livesync /usr/local/bin/livesync
COPY --chmod=755 docker/entrypoint.sh /usr/local/bin/entrypoint
# /opt/livesync is left out: upstream's files are already world-readable, and chmod -R would copy all
# 46 MB of them into a new layer. Smoke test A checks they run as a non-root user.
RUN chmod -R a+rX /app /opt/deepscope

# Updates come from rebuilding the image, not from inside the container.
ENV DISABLE_AUTOUPDATER=1 \
    HOME=/data \
    STATE_DIR=/data/state \
    VAULT_PATH=/vault \
    DEEPSCOPE_DIR=/opt/deepscope \
    PUID=1000 \
    PGID=1000

VOLUME ["/data"]
# -g: signals go to the whole process group, so `docker stop` reaches LiveSync and the watcher.
ENTRYPOINT ["tini", "-g", "--", "entrypoint"]
CMD ["python3", "-u", "/app/vault_research_watcher.py"]
