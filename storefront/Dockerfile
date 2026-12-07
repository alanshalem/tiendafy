# syntax=docker/dockerfile:1
# Storefront (Next.js) en workspace pnpm. Contexto de build: RAÍZ del repo.
#   docker build -f storefront/Dockerfile -t tiendafy-store .
#
# Optimizaciones:
# - pnpm sale del packageManager de package.json — una sola versión de la verdad.
# - Node: la misma major que .node-version (CI y desarrollo).
# - Capa de deps separada: `pnpm fetch` baja el store SOLO desde el lockfile →
#   cambiar código no re-descarga dependencias. Cache mount del store pnpm:
#   ni siquiera un cambio de lockfile parte de cero.
# - `--frozen-lockfile --offline` (el equivalente estricto de `npm ci`).
# - Runtime = output STANDALONE de Next: server.js + node_modules podados por
#   file-tracing. Antes se copiaba el repo entero (~GB); ahora ~200MB.
FROM node:26-alpine AS base
WORKDIR /repo
# Node 25+ ya no trae corepack: se instala con npm el pnpm PINNEADO en
# package.json (packageManager), que sigue siendo la única versión de la verdad.
COPY package.json ./
RUN npm install -g --allow-scripts=pnpm "$(node -p "require('./package.json').packageManager.split('+')[0]")" \
    && npm cache clean --force

# --- deps: solo lockfile + manifests → máxima estabilidad de caché ---
FROM base AS deps
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN --mount=type=cache,id=pnpm-store,target=/pnpm/store \
    pnpm fetch --store-dir /pnpm/store

# --- build ---
FROM deps AS build
COPY . .
# Install del workspace completo (sin --filter): el install filtrado deja a tsc
# sin los @types compartidos. El costo extra es mínimo: todo sale del store cacheado.
RUN --mount=type=cache,id=pnpm-store,target=/pnpm/store \
    pnpm install --frozen-lockfile --offline --store-dir /pnpm/store
# Sin NEXT_PUBLIC_* a propósito: Next las hornearía en el bundle (del cliente
# y del servidor) y la imagen quedaría atada a un ambiente. La config entra al
# arrancar como PUBLIC_* (ver storefront/src/lib/runtime.ts).
ENV NEXT_TELEMETRY_DISABLED=1
RUN pnpm --filter ./storefront build

# --- runtime mínimo (standalone) ---
FROM node:26-alpine AS run
# El runtime solo corre `node storefront/server.js`: sin npm, npx, corepack ni
# yarn (el npm de la imagen trae node-tar con sus CVE). Y los parches de Alpine
# se toman al construir, porque la base sale atrasada.
RUN apk upgrade --no-cache \
  && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack /opt/yarn-* \
    /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack /usr/local/bin/yarn /usr/local/bin/yarnpkg
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    HOSTNAME=0.0.0.0 \
    PORT=3000
WORKDIR /app
# El standalone reproduce el layout del monorepo (outputFileTracingRoot = raíz):
# /app/storefront/server.js + /app/node_modules podados.
COPY --from=build --chown=node:node /repo/storefront/.next/standalone ./
COPY --from=build --chown=node:node /repo/storefront/.next/static ./storefront/.next/static
COPY --from=build --chown=node:node /repo/storefront/public ./storefront/public
USER node
EXPOSE 3000
CMD ["node", "storefront/server.js"]
