#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_FILE="$ROOT_DIR/infra/docker-compose.yml"
ENV_FILE="$ROOT_DIR/infra/.env"
ENV_EXAMPLE="$ROOT_DIR/infra/.env.example"

read_env_var() {
  local key="$1"
  local file="$2"
  [[ -f "$file" ]] || return 0
  awk -F= -v k="$key" '
    $0 ~ "^[[:space:]]*" k "=" {
      sub("^[[:space:]]*" k "=", "", $0)
      gsub(/^[[:space:]]*"?|"?[[:space:]]*$/, "", $0)
      val = $0
    }
    END { print val }
  ' "$file"
}

resolve_host_ids() {
  local target_user
  target_user="${HOST_USER:-$(read_env_var HOST_USER "$ENV_FILE")}"
  target_user="${target_user:-$(id -un)}"

  if ! id "$target_user" >/dev/null 2>&1; then
    echo "Error: HOST_USER '$target_user' does not exist on this host." >&2
    exit 1
  fi

  HOST_UID="$(id -u "$target_user")"
  HOST_GID="$(id -g "$target_user")"
  export HOST_UID HOST_GID
  echo "Using host owner: ${target_user} (${HOST_UID}:${HOST_GID})"
}

ensure_data_dirs() {
  umask 0022
  mkdir -p \
    "$ROOT_DIR/data/gatus" \
    "$ROOT_DIR/data/geoip" \
    "$ROOT_DIR/data/rybbit/postgres" \
    "$ROOT_DIR/data/rybbit/redis" \
    "$ROOT_DIR/data/rybbit/clickhouse" \
    "$ROOT_DIR/data/rybbit/clickhouse-logs" \
    "$ROOT_DIR/data/nginx/logs" \
    "$ROOT_DIR/data/nginx/cache"
  chmod 700 "$ROOT_DIR/data/rybbit/postgres" 2>/dev/null || true
}

require_env() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "Error: $ENV_FILE not found. Copy infra/.env.example to infra/.env and fill in secrets." >&2
    exit 1
  fi
}

cmd="${1:-help}"
case "$cmd" in
  up)
    require_env
    resolve_host_ids
    ensure_data_dirs
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d
    ;;
  down)
    require_env
    resolve_host_ids
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" down
    ;;
  status)
    docker ps --filter "name=nibmg-" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
    echo "---"
    curl -s -o /dev/null -w "Gatus (8090): HTTP %{http_code}\n" http://127.0.0.1:8090/ || true
    curl -s -o /dev/null -w "Rybbit Backend (8010): HTTP %{http_code}\n" http://127.0.0.1:8010/api/health || true
    curl -s -o /dev/null -w "Rybbit Client (3010): HTTP %{http_code}\n" http://127.0.0.1:3010/ || true
    ;;
  sync-owner)
    require_env
    resolve_host_ids
    ensure_data_dirs
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" down
    docker run --rm -v "$ROOT_DIR/data:/target" redis:7.4-alpine \
      sh -c "chown -R ${HOST_UID}:${HOST_GID} /target && chmod 700 /target/rybbit/postgres"
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d
    ;;
  validate)
    docker compose --env-file "$ENV_EXAMPLE" -f "$COMPOSE_FILE" config --quiet
    echo "Docker Compose config: OK"
    ;;
  *)
    echo "Usage: $0 {up|down|status|sync-owner|validate}" >&2
    exit 1
    ;;
esac
