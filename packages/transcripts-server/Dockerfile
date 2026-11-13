# The Last Naming's transcripts service (packages/transcripts-server): plain
# HTTP, Node, Postgres. The same shape as packages/lhoraire-server/Dockerfile:
# build context MUST be the repo root, every workspace's package.json copied
# so `npm ci` trusts package-lock.json, only this and packages/db installed.
#
#   docker build -f packages/transcripts-server/Dockerfile -t service-transcripts:local .

FROM node:24-alpine AS deps
WORKDIR /app

COPY package.json package-lock.json ./
COPY packages/db/package.json packages/db/package.json
COPY packages/lhoraire-server/package.json packages/lhoraire-server/package.json
COPY packages/transcripts-server/package.json packages/transcripts-server/package.json
COPY packages/server/package.json packages/server/package.json
COPY packages/auth-node/package.json packages/auth-node/package.json
COPY packages/auth-web/package.json packages/auth-web/package.json
COPY packages/feature-flags/package.json packages/feature-flags/package.json
COPY packages/feature-registry/package.json packages/feature-registry/package.json
COPY packages/proto-gen-web/package.json packages/proto-gen-web/package.json
COPY packages/static-server/package.json packages/static-server/package.json
COPY packages/vite-widget-lib/package.json packages/vite-widget-lib/package.json
COPY packages/web-app/package.json packages/web-app/package.json
COPY widgets/richtext/package.json widgets/richtext/package.json
COPY widgets/table/package.json widgets/table/package.json
COPY widgets/splash/package.json widgets/splash/package.json
COPY widgets/topbar/package.json widgets/topbar/package.json
COPY widgets/rightrail/package.json widgets/rightrail/package.json
COPY widgets/blog/package.json widgets/blog/package.json
COPY widgets/chat/package.json widgets/chat/package.json
COPY widgets/login/package.json widgets/login/package.json
COPY widgets/main/package.json widgets/main/package.json
COPY widgets/solitaire/package.json widgets/solitaire/package.json
COPY widgets/embuscade/package.json widgets/embuscade/package.json
COPY widgets/lastnaming/package.json widgets/lastnaming/package.json
COPY widgets/lhoraire/package.json widgets/lhoraire/package.json
COPY infra/cdk/package.json infra/cdk/package.json

RUN npm ci --omit=dev --ignore-scripts --workspace packages/transcripts-server --workspace packages/db --include-workspace-root


FROM node:24-alpine
WORKDIR /app
ENV NODE_ENV=production

COPY --from=deps --chown=node:node /app/node_modules ./node_modules
COPY --from=deps --chown=node:node /app/package.json ./package.json
COPY --chown=node:node packages/db/package.json packages/db/package.json
COPY --chown=node:node packages/db/src packages/db/src
COPY --chown=node:node packages/transcripts-server/package.json packages/transcripts-server/package.json
COPY --chown=node:node packages/transcripts-server/src packages/transcripts-server/src

USER node
EXPOSE 5195

CMD ["node", "packages/transcripts-server/src/index.js"]
