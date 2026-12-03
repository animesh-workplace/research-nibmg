#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_FILE="$ROOT_DIR/infra/docker-compose.yml"
ENV_FILE="$ROOT_DIR/infra/.env"
ENV_EXAMPLE="$ROOT_DIR/infra/.env.example"
OUTER_NGINX_CONTAINER="${OUTER_NGINX_CONTAINER:-nibmg-nginx}"
PORTALS_D_DIR="$ROOT_DIR/infra/nginx/portals.d"
MAINTENANCE_DIR="$ROOT_DIR/infra/nginx/maintenance"

# Static shared-infra snippets preserved even when --prune is passed
PROTECTED_CONFS=("gatus.conf" "rybbit.conf" "insacog-datahub.conf")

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
    "$ROOT_DIR/data/nginx/cache" \
    "$PORTALS_D_DIR" \
    "$MAINTENANCE_DIR"
  chmod 755 "$PORTALS_D_DIR" "$MAINTENANCE_DIR"
  chmod 700 "$ROOT_DIR/data/rybbit/postgres" 2>/dev/null || true
}

require_env() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "Error: $ENV_FILE not found. Copy infra/.env.example to infra/.env and fill in secrets." >&2
    exit 1
  fi
}

is_protected_conf() {
  local name="$1"
  for p in "${PROTECTED_CONFS[@]}"; do
    [[ "$p" == "$name" ]] && return 0
  done
  return 1
}

sync_portals() {
  local prune=false
  for arg in "$@"; do
    case "$arg" in
      --prune) prune=true ;;
      *)
        echo "Unknown option for sync-portals: $arg" >&2
        exit 1
        ;;
    esac
  done

  umask 0022
  mkdir -p "$PORTALS_D_DIR" "$MAINTENANCE_DIR"
  chmod 755 "$ROOT_DIR/infra/nginx" "$PORTALS_D_DIR" "$MAINTENANCE_DIR"

  local marker_file
  marker_file="$(mktemp)"
  trap 'rm -f "$marker_file"' RETURN

  local synced_count=0

  if [[ -d "$ROOT_DIR/portals" ]]; then
    for portal_dir in "$ROOT_DIR"/portals/*/; do
      [[ -d "$portal_dir" ]] || continue
      local portal_name
      portal_name="$(basename "$portal_dir")"

      if [[ -f "$portal_dir/scripts/sync-host-nginx.sh" ]]; then
        echo "Running sync script for portal '$portal_name'..."
        bash "$portal_dir/scripts/sync-host-nginx.sh" "$PORTALS_D_DIR" "$MAINTENANCE_DIR"
        synced_count=$((synced_count + 1))
      elif [[ -f "$portal_dir/docker/nginx/host-nginx-snippet.conf" ]]; then
        echo "Rendering host-nginx-snippet.conf for portal '$portal_name'..."
        (
          if [[ -f "$portal_dir/.env" ]]; then
            set -a
            # shellcheck disable=SC1091
            . "$portal_dir/.env"
            set +a
          fi
          export HTTP_PORT="${HTTP_PORT:-8080}"
          tmp_conf="$(mktemp)"
          envsubst '${HTTP_PORT}' \
            < "$portal_dir/docker/nginx/host-nginx-snippet.conf" \
            > "$tmp_conf"
          install -m 0644 "$tmp_conf" "$PORTALS_D_DIR/${portal_name}.conf"
          rm -f "$tmp_conf"
        )
        if [[ -f "$portal_dir/docker/nginx/maintenance.html" ]]; then
          install -m 0644 "$portal_dir/docker/nginx/maintenance.html" "$MAINTENANCE_DIR/${portal_name}.html"
        fi
        synced_count=$((synced_count + 1))
      else
        echo "Skipping portal '$portal_name' (no sync-host-nginx.sh or host-nginx-snippet.conf)."
      fi
    done
  fi

  # Ensure all synced files are regular files with 0644 permissions
  find "$PORTALS_D_DIR" -maxdepth 1 -type f -name '*.conf' -exec chmod 644 {} +
  find "$MAINTENANCE_DIR" -maxdepth 1 -type f -name '*.html' -exec chmod 644 {} +

  if [[ "$prune" == true ]]; then
    echo "Pruning stale portal .conf files in $PORTALS_D_DIR..."
    for conf in "$PORTALS_D_DIR"/*.conf; do
      [[ -e "$conf" ]] || continue
      local base
      base="$(basename "$conf")"
      if is_protected_conf "$base"; then
        continue
      fi
      if [[ "$conf" -ot "$marker_file" ]]; then
        echo "  Removing stale snippet: $base"
        rm -f "$conf"
      fi
    done
  fi

  echo "Synced $synced_count portal(s). Testing outer Nginx configuration..."

  if ! docker ps --format '{{.Names}}' | grep -qx "$OUTER_NGINX_CONTAINER"; then
    echo "Error: outer Nginx container '$OUTER_NGINX_CONTAINER' is not running. Start it with: pixi run infra-up" >&2
    exit 1
  fi

  # Validate syntax inside outer Nginx container; exit non-zero without reloading on failure
  docker exec "$OUTER_NGINX_CONTAINER" nginx -t

  # Reload outer Nginx (fall back to restart if reload is unsupported)
  if ! docker exec "$OUTER_NGINX_CONTAINER" nginx -s reload; then
    echo "nginx -s reload failed; restarting $OUTER_NGINX_CONTAINER..."
    docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" restart nginx
  fi

  echo "Outer Nginx ($OUTER_NGINX_CONTAINER) validated and reloaded successfully."
}

cmd="${1:-help}"
shift || true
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
    curl -s -o /dev/null -w "Outer Nginx (80): HTTP %{http_code}\n" http://127.0.0.1/ || true
    curl -s -o /dev/null -w "Outer Nginx /analytics (80): HTTP %{http_code}\n" http://127.0.0.1/analytics || true
    curl -s -o /dev/null -w "Gatus (8090): HTTP %{http_code}\n" http://127.0.0.1:8090/ || true
    curl -s -o /dev/null -w "Rybbit Backend (8010): HTTP %{http_code}\n" http://127.0.0.1:8010/api/health || true
    curl -s -o /dev/null -w "Rybbit Client (3010): HTTP %{http_code}\n" http://127.0.0.1:3010/analytics || true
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
  sync-portals)
    sync_portals "$@"
    ;;
  validate)
    docker compose --env-file "$ENV_EXAMPLE" -f "$COMPOSE_FILE" config --quiet
    echo "Docker Compose config: OK"
    ;;
  *)
    echo "Usage: $0 {up|down|status|sync-owner|sync-portals [--prune]|validate}" >&2
    exit 1
    ;;
esac
