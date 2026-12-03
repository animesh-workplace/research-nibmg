FROM node:24.22.1-alpine AS base

FROM base AS source
ARG RYBBIT_VERSION=v2.9.2
ARG RYBBIT_BASE_PATH=/analytics
RUN apk add --no-cache curl tar
WORKDIR /src
RUN curl -fsSL "https://github.com/rybbit-io/rybbit/archive/refs/tags/${RYBBIT_VERSION}.tar.gz" \
    | tar -xz --strip-components=1

# 1. Inject Next.js basePath into client/next.config.ts
RUN RYBBIT_BASE_PATH="${RYBBIT_BASE_PATH}" node -e 'const fs=require("fs"),p="/src/client/next.config.ts",b=process.env.RYBBIT_BASE_PATH;let s=fs.readFileSync(p,"utf8");if(!s.includes("output: \"standalone\","))throw new Error("Expected output: standalone");s=s.replace("output: \"standalone\",",`output: "standalone",\n  basePath: "${b}",`);fs.writeFileSync(p,s);' \
 && grep -q "basePath: \"${RYBBIT_BASE_PATH}\"" /src/client/next.config.ts

# 2. Configure Better Auth client to use relative basePath (<basePath>/api/auth) on window.location.origin
RUN RYBBIT_BASE_PATH="${RYBBIT_BASE_PATH}" node -e 'const fs=require("fs"),p="/src/client/src/lib/auth.ts",b=process.env.RYBBIT_BASE_PATH,t="baseURL: process.env.NEXT_PUBLIC_BACKEND_URL,";let s=fs.readFileSync(p,"utf8");if(!s.includes(t))throw new Error("Expected baseURL line");s=s.replace(t,`basePath: "${b}/api/auth",`);fs.writeFileSync(p,s);' \
 && grep -q "basePath: \"${RYBBIT_BASE_PATH}/api/auth\"" /src/client/src/lib/auth.ts

FROM base AS deps
RUN apk add --no-cache libc6-compat
WORKDIR /app
COPY --from=source /src/shared ./shared
WORKDIR /app/shared
RUN npm install && npm run build

WORKDIR /app/client
COPY --from=source /src/client/package.json /src/client/package-lock.json* ./
RUN npm ci --legacy-peer-deps

FROM base AS builder
WORKDIR /app
COPY --from=deps /app/shared ./shared
COPY --from=deps /app/client/node_modules ./client/node_modules
COPY --from=source /src/client ./client

ENV NEXT_TELEMETRY_DISABLED=1
ARG RYBBIT_BASE_PATH=/analytics
ARG NEXT_PUBLIC_DISABLE_SIGNUP=true
ARG NEXT_PUBLIC_MAPBOX_TOKEN=
ENV NEXT_PUBLIC_BACKEND_URL=${RYBBIT_BASE_PATH}
ENV NEXT_PUBLIC_DISABLE_SIGNUP=${NEXT_PUBLIC_DISABLE_SIGNUP}
ENV NEXT_PUBLIC_MAPBOX_TOKEN=${NEXT_PUBLIC_MAPBOX_TOKEN}

WORKDIR /app/client

# Materialize file:../shared symlink into a real directory (matches upstream client/Dockerfile)
RUN rm -rf node_modules/@rybbit/shared \
 && mkdir -p node_modules/@rybbit/shared \
 && cp -r /app/shared/package.json /app/shared/dist node_modules/@rybbit/shared/

RUN npm run build

FROM base AS runner
WORKDIR /app
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1

RUN addgroup --system --gid 1001 nodejs \
 && adduser --system --uid 1001 nextjs

COPY --from=builder /app/client/public ./public
RUN mkdir .next && chown nextjs:nodejs .next

COPY --from=builder --chown=nextjs:nodejs /app/client/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/client/.next/static ./.next/static

USER nextjs
EXPOSE 3002
ENV PORT=3002
ENV HOSTNAME="0.0.0.0"

CMD ["node", "server.js"]
