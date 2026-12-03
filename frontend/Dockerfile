# syntax=docker/dockerfile:1
# Poll & Quick Vote — frontend static site server (Express)
# Multi-stage build: dependencies are installed in a throwaway stage, and only
# production node_modules + source are copied into a minimal, non-root runtime.

# ---- Stage 1: install production dependencies --------------------------------
FROM node:24.23.0-alpine3.24 AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund \
 && npm cache clean --force

# ---- Stage 2: minimal runtime --------------------------------------------------
FROM node:24.23.0-alpine3.24 AS runtime

LABEL org.opencontainers.image.title="poll-frontend" \
      org.opencontainers.image.description="Poll & Quick Vote frontend" \
      org.opencontainers.image.source="https://github.com/AbubakarMajid/devops-project"

ENV NODE_ENV=production \
    PORT=3000

# Patch OS packages and remove package managers that are not needed at runtime
# (smaller attack surface and fewer findings for the Trivy image scan).
RUN apk upgrade --no-cache \
 && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
           /usr/local/bin/yarn /usr/local/bin/yarnpkg /opt/yarn-*

WORKDIR /app

# Files stay owned by root (read-only for the app user); the process runs as
# the unprivileged "node" user (uid/gid 1000) from the official image, set
# numerically so runtimes can verify it is non-root.
COPY --from=deps /app/node_modules ./node_modules
COPY package.json ./
COPY src ./src

USER 1000:1000

EXPOSE 3000

HEALTHCHECK --interval=15s --timeout=3s --start-period=20s --retries=3 \
  CMD ["node", "-e", "require('http').get('http://127.0.0.1:' + (process.env.PORT || 3000) + '/health', (r) => process.exit(r.statusCode === 200 ? 0 : 1)).on('error', () => process.exit(1))"]

CMD ["node", "src/server.js"]
