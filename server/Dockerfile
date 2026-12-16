# Build stage: dev dependencies (~136 MB) exist only here. Pruning inside the runtime stage would
# not shrink the image, because the `npm ci` layer that installed them would still be shipped.
FROM node:24-bookworm AS build

WORKDIR /opt/server

COPY server/package.json server/package-lock.json ./
RUN npm ci --no-audit --no-fund --ignore-scripts

COPY server/ ./
# The build bundles the Oppi docs into dist/docs/oppi from ../docs (copy-oppi-docs.mjs); the
# runtime stage inherits dist/. Without them sessions in the container lose the docs hint.
COPY docs/ /opt/docs/
# `oppi render`'s checker reads the native subset, the live document grammar and the Vega engine
# (found through libraries.json), and file serving reads the format table; the build copies them
# into dist/view-check (copy-view-check.mjs) and fails without them.
COPY protocol/vega-lite-subset.json protocol/live-documents.json protocol/libraries.json \
     protocol/formats.json /opt/protocol/
COPY clients/apple/Oppi/Resources/VegaEngine/ /opt/clients/apple/Oppi/Resources/VegaEngine/
# The built-in plugins are real files under server/plugins.
RUN npm run build \
    && npm prune --omit=dev --no-audit --no-fund

FROM node:24-bookworm

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

WORKDIR /opt/server
RUN ln -s /opt/server /opt/oppi-server

# Tooling for skill compatibility in container runtime.
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    docker-compose \
    docker.io \
    ffmpeg \
    git \
    jq \
    openssl \
    python3 \
    python3-pip \
    python3-venv \
    ripgrep \
    sqlite3 \
    tmux \
    && mkdir -p /usr/local/lib/docker/cli-plugins \
    && printf '#!/bin/sh\nexec /usr/bin/docker-compose "$@"\n' > /usr/local/lib/docker/cli-plugins/docker-compose \
    && chmod +x /usr/local/lib/docker/cli-plugins/docker-compose \
    && rm -rf /var/lib/apt/lists/*

# uv is required by many skill scripts (#!/usr/bin/env -S uv run ...).
RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
    && ln -sf /root/.local/bin/uv /usr/local/bin/uv

COPY --from=build /opt/server/ ./
RUN ln -sf /opt/server/dist/src/cli.js /usr/local/bin/oppi

COPY server/docker/entrypoint.sh /usr/local/bin/oppi-entrypoint.sh
RUN chmod +x /usr/local/bin/oppi-entrypoint.sh

ENV OPPI_DATA_DIR=/data/oppi
ENV PI_CODING_AGENT_DIR=/data/pi-agent
ENV PI_AGENT_SEED_DIR=/seed/pi-agent
ENV PI_AGENT_SYNC_MODE=copy-once
ENV SEARXNG_URL=http://host.docker.internal:8888

EXPOSE 7750

ENTRYPOINT ["/usr/local/bin/oppi-entrypoint.sh"]
