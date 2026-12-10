#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE_BASE="$ROOT_DIR/infra/docker-compose.yml"
COMPOSE_DEV="$ROOT_DIR/infra/docker-compose.dev.yml"
COMPOSE_PROD="$ROOT_DIR/infra/docker-compose.prod.yml"
COMPOSE_PODMAN="$ROOT_DIR/infra/docker-compose.podman.yml"
ENV_FILE="$ROOT_DIR/infra/.env"
ENV_EXAMPLE="$ROOT_DIR/infra/.env.example"
OUTER_NGINX_CONTAINER="${OUTER_NGINX_CONTAINER:-nibmg-nginx}"
PORTALS_D_DIR="$ROOT_DIR/infra/nginx/portals.d"
BUCKETS_D_DIR="$ROOT_DIR/infra/nginx/buckets.d"
BUCKETS_DIR="$ROOT_DIR/buckets"
MAINTENANCE_DIR="$ROOT_DIR/infra/nginx/maintenance"

# Static shared-infra snippets preserved even when --prune is passed
PROTECTED_CONFS=("gatus.conf" "rybbit.conf" "insacog-datahub.conf")

# Runtime globals populated by detect_runtime / detect_compose / resolve_env_mode
RUNTIME=""
CONTAINER_CLI=""
RUNTIME_REASON=""
IS_ROOTLESS_PODMAN=false
COMPOSE_CMD=()
COMPOSE_ARGS=()
INFRA_ENV_MODE=""
DOMAIN=""
CERTBOT_WEBROOT=""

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

resolve_env_mode() {
  local cli_env="${1:-}"
  local env_src="$ENV_FILE"
  [[ -f "$env_src" ]] || env_src="$ENV_EXAMPLE"

  if [[ -n "$cli_env" ]]; then
    INFRA_ENV_MODE="$cli_env"
  elif [[ -n "${INFRA_ENV:-}" ]]; then
    INFRA_ENV_MODE="$INFRA_ENV"
  else
    INFRA_ENV_MODE="$(read_env_var INFRA_ENV "$env_src")"
    INFRA_ENV_MODE="${INFRA_ENV_MODE:-dev}"
  fi

  case "$INFRA_ENV_MODE" in
    dev|prod) ;;
    *)
      echo "Error: invalid environment '$INFRA_ENV_MODE'. Expected 'dev' or 'prod'." >&2
      exit 1
      ;;
  esac

  DOMAIN="${DOMAIN:-$(read_env_var DOMAIN "$env_src")}"
  DOMAIN="${DOMAIN:-research.nibmg.ac.in}"

  CERTBOT_WEBROOT="${CERTBOT_WEBROOT:-$(read_env_var CERTBOT_WEBROOT "$env_src")}"
  CERTBOT_WEBROOT="${CERTBOT_WEBROOT:-/var/www/certbot}"
  export DOMAIN CERTBOT_WEBROOT
}

detect_runtime() {
  local env_src="$ENV_FILE"
  [[ -f "$env_src" ]] || env_src="$ENV_EXAMPLE"
  local forced="${CONTAINER_RUNTIME:-$(read_env_var CONTAINER_RUNTIME "$env_src")}"

  if [[ "$forced" == "podman" ]]; then
    if ! command -v podman >/dev/null 2>&1; then
      echo "Error: CONTAINER_RUNTIME=podman set, but 'podman' was not found in PATH." >&2
      exit 1
    fi
    RUNTIME="podman"
    CONTAINER_CLI="podman"
    RUNTIME_REASON="forced via CONTAINER_RUNTIME in .env"
  elif [[ "$forced" == "docker" ]]; then
    if ! command -v docker >/dev/null 2>&1; then
      echo "Error: CONTAINER_RUNTIME=docker set, but 'docker' was not found in PATH." >&2
      exit 1
    fi
    RUNTIME="docker"
    CONTAINER_CLI="docker"
    RUNTIME_REASON="forced via CONTAINER_RUNTIME in .env"
  elif [[ "${DOCKER_HOST:-}" == *podman* ]] && command -v podman >/dev/null 2>&1; then
    RUNTIME="podman"
    CONTAINER_CLI="podman"
    RUNTIME_REASON="DOCKER_HOST points at a podman socket"
  elif command -v docker >/dev/null 2>&1; then
    if docker --version 2>&1 | grep -qi "podman"; then
      RUNTIME="podman"
      CONTAINER_CLI="$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)"
      RUNTIME_REASON="docker CLI is the podman-docker alias shim"
    elif command -v podman >/dev/null 2>&1 && [[ ! -S /var/run/docker.sock ]]; then
      # Docker CLI (e.g. installed alongside docker-compose-v2) with no Docker daemon -> use Podman
      RUNTIME="podman"
      CONTAINER_CLI="podman"
      RUNTIME_REASON="docker CLI present but no /var/run/docker.sock daemon"
    elif docker info 2>&1 | grep -qi "podman"; then
      RUNTIME="podman"
      CONTAINER_CLI="$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)"
      RUNTIME_REASON="docker daemon is actually podman (podman system service)"
    else
      RUNTIME="docker"
      CONTAINER_CLI="docker"
      RUNTIME_REASON="real Docker daemon responds"
    fi
  elif command -v podman >/dev/null 2>&1; then
    RUNTIME="podman"
    CONTAINER_CLI="podman"
    RUNTIME_REASON="only podman found in PATH"
  else
    echo "Error: neither 'docker' nor 'podman' was found in PATH." >&2
    exit 1
  fi

  if [[ "$RUNTIME" == "podman" && "$(id -u)" -ne 0 ]]; then
    IS_ROOTLESS_PODMAN=true
  else
    IS_ROOTLESS_PODMAN=false
  fi
}

ensure_podman_socket() {
  local sock
  if [[ "$IS_ROOTLESS_PODMAN" == true ]]; then
    sock="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"
    if [[ ! -S "$sock" ]] && command -v systemctl >/dev/null 2>&1; then
      echo "Enabling rootless Podman socket (podman.socket)..."
      systemctl --user enable --now podman.socket >/dev/null 2>&1 || true
    fi
  else
    sock="/run/podman/podman.sock"
    if [[ ! -S "$sock" ]] && command -v systemctl >/dev/null 2>&1; then
      echo "Enabling system Podman socket (podman.socket)..."
      systemctl enable --now podman.socket >/dev/null 2>&1 || true
    fi
  fi

  if [[ ! -S "$sock" ]]; then
    echo "Error: Podman socket not found at $sock." >&2
    if [[ "$IS_ROOTLESS_PODMAN" == true ]]; then
      echo "Run: systemctl --user enable --now podman.socket" >&2
    else
      echo "Run: sudo systemctl enable --now podman.socket" >&2
    fi
    exit 1
  fi

  export DOCKER_HOST="unix://${sock}"
}

find_docker_compose_v2() {
  local candidate
  for candidate in \
    /usr/libexec/docker/cli-plugins/docker-compose \
    /usr/local/lib/docker/cli-plugins/docker-compose \
    /usr/lib/docker/cli-plugins/docker-compose \
    "$(command -v docker-compose 2>/dev/null || true)"; do
    [[ -n "$candidate" && -x "$candidate" ]] || continue
    if "$candidate" version 2>&1 | grep -qiE "Docker Compose version v?2\."; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

detect_compose() {
  if [[ "$RUNTIME" == "docker" ]]; then
    if docker compose version >/dev/null 2>&1; then
      COMPOSE_CMD=(docker compose)
      return 0
    fi
    local dc_v2
    if dc_v2="$(find_docker_compose_v2)"; then
      COMPOSE_CMD=("$dc_v2")
      return 0
    fi
    echo "Error: Docker Compose v2 is required." >&2
    echo "Install it with: sudo apt update && sudo apt install -y docker-compose-v2" >&2
    exit 1
  fi

  # Podman: require Docker Compose v2 over Podman's Docker-compatible socket
  # (avoids broken legacy python docker-compose v1 and buggy podman-compose 1.0.x)
  local dc_v2
  if dc_v2="$(find_docker_compose_v2)"; then
    ensure_podman_socket
    COMPOSE_CMD=("$dc_v2")
    return 0
  fi

  if podman compose version 2>&1 | grep -qiE "Docker Compose version v?2\."; then
    ensure_podman_socket
    COMPOSE_CMD=(podman compose)
    return 0
  fi

  echo "Error: Docker Compose v2 is required when running on Podman." >&2
  echo "Legacy python 'docker-compose' (v1) and 'podman-compose 1.0.x' are incompatible with this stack." >&2
  echo "Install Docker Compose v2:" >&2
  echo "  sudo apt update && sudo apt install -y docker-compose-v2" >&2
  exit 1
}

build_compose_args() {
  local env_file_path="$1"
  COMPOSE_ARGS=(--env-file "$env_file_path" -f "$COMPOSE_BASE")
  if [[ "$INFRA_ENV_MODE" == "prod" ]]; then
    COMPOSE_ARGS+=(-f "$COMPOSE_PROD")
  else
    COMPOSE_ARGS+=(-f "$COMPOSE_DEV")
  fi
  if [[ "$IS_ROOTLESS_PODMAN" == true ]]; then
    COMPOSE_ARGS+=(-f "$COMPOSE_PODMAN")
  fi
}

print_runtime_banner() {
  local mode_label="$RUNTIME"
  if [[ "$IS_ROOTLESS_PODMAN" == true ]]; then
    mode_label="podman (rootless, userns=keep-id)"
  elif [[ "$RUNTIME" == "podman" ]]; then
    mode_label="podman (rootful)"
  fi
  echo "Environment: ${INFRA_ENV_MODE} | Runtime: ${mode_label} | Compose: ${COMPOSE_CMD[*]}"
  [[ -n "$RUNTIME_REASON" ]] && echo "  (runtime chosen because: $RUNTIME_REASON)"
  if [[ "$mode_label" == podman* && "$RUNTIME_REASON" == *shim* ]]; then
    echo "  NOTE: with the podman-docker shim, plain 'docker ...' commands work everywhere too."
  fi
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

  # Dual-runtime rule: portal/container UIDs default to the deploy user's
  # IDs. Docker maps them onto the bind mounts; rootless Podman (keep-id)
  # runs the container AS this UID, so a mismatch would make the one-shot
  # init containers' chown fail in prod while working in dev.
  if [[ -z "${NGINX_UID:-}" ]]; then
    NGINX_UID="$(read_env_var NGINX_UID "$ENV_FILE")"
    NGINX_UID="${NGINX_UID:-$HOST_UID}"
  fi
  if [[ -z "${NGINX_GID:-}" ]]; then
    NGINX_GID="$(read_env_var NGINX_GID "$ENV_FILE")"
    NGINX_GID="${NGINX_GID:-$HOST_GID}"
  fi
  if [[ "$IS_ROOTLESS_PODMAN" == true && ( "$NGINX_UID" != "$HOST_UID" || "$NGINX_GID" != "$HOST_GID" ) ]]; then
    echo "Error: NGINX_UID/NGINX_GID (${NGINX_UID}:${NGINX_GID}) must match HOST_UID/HOST_GID (${HOST_UID}:${HOST_GID}) on rootless Podman (userns_mode: keep-id)." >&2
    exit 1
  fi
  export NGINX_UID NGINX_GID
  echo "Using host owner: ${target_user} (${HOST_UID}:${HOST_GID})"
}

ensure_data_dirs() {
  umask 0022
  mkdir -p \
    "$ROOT_DIR/data/gatus" \
    "$ROOT_DIR/data/geoip" \
    "$ROOT_DIR/data/certs" \
    "$ROOT_DIR/data/rustfs" \
    "$ROOT_DIR/data/rustfs-logs" \
    "$ROOT_DIR/data/rybbit/postgres" \
    "$ROOT_DIR/data/rybbit/redis" \
    "$ROOT_DIR/data/rybbit/clickhouse" \
    "$ROOT_DIR/data/rybbit/clickhouse-logs" \
    "$ROOT_DIR/data/nginx/logs" \
    "$ROOT_DIR/data/nginx/cache" \
    "$PORTALS_D_DIR" \
    "$BUCKETS_D_DIR" \
    "$BUCKETS_DIR" \
    "$MAINTENANCE_DIR"
  chmod 755 "$PORTALS_D_DIR" "$BUCKETS_D_DIR" "$MAINTENANCE_DIR"
  chmod 700 "$ROOT_DIR/data/rybbit/postgres" 2>/dev/null || true
}

require_env() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "Error: $ENV_FILE not found. Copy infra/.env.example to infra/.env and fill in secrets." >&2
    exit 1
  fi
}

preflight_checks() {
  # 1. Rootless Podman unprivileged port check (nibmg-nginx binds 80 / 443)
  if [[ "$IS_ROOTLESS_PODMAN" == true && -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
    local port_start
    port_start="$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"
    if (( port_start > 80 )); then
      echo "Error: rootless Podman cannot bind port 80/443 (ip_unprivileged_port_start=${port_start})." >&2
      echo "Run once to allow ports 80+:" >&2
      echo "  sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80" >&2
      echo "  echo 'net.ipv4.ip_unprivileged_port_start=80' | sudo tee /etc/sysctl.d/99-podman-ports.conf" >&2
      exit 1
    fi
  fi

  # 2. Podman short-name registry check (docker.io)
  if [[ "$RUNTIME" == "podman" ]]; then
    local registries
    registries="$("$CONTAINER_CLI" info --format '{{.Registries.search}}' 2>/dev/null || true)"
    if [[ -n "$registries" && "$registries" != *"docker.io"* ]]; then
      echo "Warning: 'docker.io' is not in Podman unqualified-search-registries (${registries})." >&2
      echo "If image pulls fail, run:" >&2
      echo "  echo 'unqualified-search-registries = [\"docker.io\"]' | sudo tee /etc/containers/registries.conf.d/dockerhub.conf" >&2
    fi
  fi

  # 3. Clean up stale unlabeled nibmg-infra-network (e.g. left over from podman-compose 1.0.x)
  if "$CONTAINER_CLI" network inspect nibmg-infra-network >/dev/null 2>&1; then
    local net_label
    net_label="$("$CONTAINER_CLI" network inspect nibmg-infra-network --format '{{index .Labels "com.docker.compose.network"}}' 2>/dev/null || true)"
    if [[ "$net_label" != "nibmg-infra-network" ]]; then
      echo "Found stale network 'nibmg-infra-network' without Compose v2 labels. Recreating..."
      "$CONTAINER_CLI" network rm nibmg-infra-network >/dev/null 2>&1 || {
        echo "Error: could not remove stale network 'nibmg-infra-network' (containers still attached)." >&2
        echo "Remove leftover containers first, then run: $CONTAINER_CLI network rm nibmg-infra-network" >&2
        exit 1
      }
    fi
  fi

  # 4. Production TLS certificate and Certbot webroot checks
  if [[ "$INFRA_ENV_MODE" == "prod" ]]; then
    if [[ ! -r "$ROOT_DIR/data/certs/fullchain.pem" || ! -r "$ROOT_DIR/data/certs/privkey.pem" ]]; then
      echo "Error: production TLS certificates are missing or unreadable in $ROOT_DIR/data/certs/." >&2
      echo "Provision certs with Certbot, then run: pixi run infra-cert-setup" >&2
      exit 1
    fi
    if [[ ! -d "$CERTBOT_WEBROOT" ]]; then
      echo "Error: Certbot webroot directory '$CERTBOT_WEBROOT' does not exist." >&2
      echo "Create it with: sudo mkdir -p $CERTBOT_WEBROOT" >&2
      exit 1
    fi
  fi

  # 5. SELinux: rootless Podman bind mounts need container_file_t labels on
  # an enforcing host; correct Unix ownership alone is not enough there.
  if [[ "$RUNTIME" == "podman" ]] && command -v getenforce >/dev/null 2>&1 \
      && [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]]; then
    echo "SELinux is Enforcing: if containers hit 'Permission denied' on data/ despite correct ownership, run:"
    echo "  sudo chcon -Rt container_file_t $ROOT_DIR/data"
  fi

  # 6. Soft warning for Redis memory overcommit
  if [[ -r /proc/sys/vm/overcommit_memory ]]; then
    local overcommit
    overcommit="$(cat /proc/sys/vm/overcommit_memory)"
    if [[ "$overcommit" == "0" ]]; then
      echo "Note: vm.overcommit_memory=0 (Redis recommends 1). Optional fix: sudo sysctl -w vm.overcommit_memory=1"
    fi
  fi
}

cert_setup() {
  local live_dir="/etc/letsencrypt/live/${DOMAIN}"
  local hook_path="/etc/letsencrypt/renewal-hooks/deploy/sync-nibmg-certs.sh"
  local target_user
  target_user="${HOST_USER:-$(read_env_var HOST_USER "$ENV_FILE")}"
  target_user="${target_user:-$(id -un)}"

  if ! sudo test -f "${live_dir}/fullchain.pem" || ! sudo test -f "${live_dir}/privkey.pem"; then
    echo "Error: Let's Encrypt certs not found at ${live_dir}/" >&2
    echo "Obtain them first (make sure port 80 is free):" >&2
    echo "  sudo apt update && sudo apt install -y certbot" >&2
    echo "  sudo mkdir -p ${CERTBOT_WEBROOT}" >&2
    echo "  sudo certbot certonly --standalone -d ${DOMAIN}" >&2
    exit 1
  fi

  mkdir -p "$ROOT_DIR/data/certs"
  sudo mkdir -p "$CERTBOT_WEBROOT"

  local reload_cmd
  if [[ "$IS_ROOTLESS_PODMAN" == true ]]; then
    reload_cmd="sudo -u ${target_user} XDG_RUNTIME_DIR=\"/run/user/\$(id -u ${target_user})\" ${CONTAINER_CLI} exec ${OUTER_NGINX_CONTAINER} nginx -s reload 2>/dev/null || true"
  else
    reload_cmd="${CONTAINER_CLI} exec ${OUTER_NGINX_CONTAINER} nginx -s reload 2>/dev/null || true"
  fi

  echo "Installing Certbot deploy hook at ${hook_path}..."
  sudo tee "$hook_path" > /dev/null <<EOF
#!/bin/sh
set -e
cp -L "${live_dir}/fullchain.pem" "${ROOT_DIR}/data/certs/fullchain.pem"
cp -L "${live_dir}/privkey.pem" "${ROOT_DIR}/data/certs/privkey.pem"
chown "${target_user}:${target_user}" "${ROOT_DIR}/data/certs/fullchain.pem" "${ROOT_DIR}/data/certs/privkey.pem"
chmod 644 "${ROOT_DIR}/data/certs/fullchain.pem"
chmod 600 "${ROOT_DIR}/data/certs/privkey.pem"
${reload_cmd}
EOF

  sudo chmod +x "$hook_path"
  echo "Syncing certificates into ${ROOT_DIR}/data/certs/..."
  sudo "$hook_path"
  echo "Certificates synced and deploy hook installed successfully."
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
      --dev|--prod) ;;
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

  if ! "$CONTAINER_CLI" ps --format '{{.Names}}' | grep -qx "$OUTER_NGINX_CONTAINER"; then
    echo "Error: outer Nginx container '$OUTER_NGINX_CONTAINER' is not running. Start it with: pixi run infra-up-${INFRA_ENV_MODE}" >&2
    exit 1
  fi

  # Validate syntax inside outer Nginx container; exit non-zero without reloading on failure
  "$CONTAINER_CLI" exec "$OUTER_NGINX_CONTAINER" nginx -t

  # Reload outer Nginx (fall back to restart if reload is unsupported)
  if ! "$CONTAINER_CLI" exec "$OUTER_NGINX_CONTAINER" nginx -s reload; then
    echo "nginx -s reload failed; restarting $OUTER_NGINX_CONTAINER..."
    build_compose_args "$ENV_FILE"
    "${COMPOSE_CMD[@]}" "${COMPOSE_ARGS[@]}" restart nginx
  fi

  echo "Outer Nginx ($OUTER_NGINX_CONTAINER) validated and reloaded successfully."
}

bucket_publish() {
  local bucket_name=""
  local source_dir=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from)
        source_dir="${2:-}"
        shift 2
        ;;
      -*)
        echo "Unknown option for bucket-publish: $1" >&2
        exit 1
        ;;
      *)
        bucket_name="$1"
        shift
        ;;
    esac
  done

  # Require the bucket explicitly: a typo must not publish into a
  # silently-defaulted bucket.
  [[ -n "$bucket_name" ]] || { echo "Usage: manage.sh bucket-publish <bucket-name> [--from dir]" >&2; exit 1; }
  [[ "$bucket_name" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Error: bucket name may only contain letters, digits, '-' and '_'." >&2; exit 1; }

  local target_dir="$BUCKETS_DIR/$bucket_name"
  mkdir -p "$target_dir"

  # Temporarily unlock for controlled update
  chmod -R u+w "$target_dir"

  if [[ -n "$source_dir" ]]; then
    if [[ ! -d "$source_dir" ]]; then
      echo "Error: source directory '$source_dir' does not exist." >&2
      chmod -R a-w "$target_dir"
      exit 1
    fi
    if ! command -v rsync >/dev/null 2>&1; then
      echo "Error: 'rsync' is required for --from sync." >&2
      chmod -R a-w "$target_dir"
      exit 1
    fi
    echo "Syncing '$source_dir/' -> '$target_dir/'..."
    rsync -a --delete --exclude 'SHA256SUMS' "$source_dir/" "$target_dir/"
  fi

  echo "Generating SHA256SUMS in $target_dir..."
  (
    cd "$target_dir"
    # -print0/-0: filenames with spaces must not split into wrong paths.
    find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 -r sha256sum > SHA256SUMS
  )

  # Re-lock read-only for distribution
  chmod -R a-w "$target_dir"
  echo "Published and locked read-only: $target_dir"
}

bucket_mirror() {
  local bucket_name="${1:-oraraksha}"
  local s3_bucket="${2:-${bucket_name}-resources}"
  local source_dir="$BUCKETS_DIR/$bucket_name"

  if [[ ! -d "$source_dir" ]]; then
    echo "Error: bucket directory '$source_dir' does not exist." >&2
    exit 1
  fi

  local s3_user s3_pass
  s3_user="$(read_env_var S3_ACCESS_KEY "$ENV_FILE")"
  s3_user="${s3_user:-$(read_env_var MINIO_ROOT_USER "$ENV_FILE")}"
  s3_pass="$(read_env_var S3_SECRET_KEY "$ENV_FILE")"
  s3_pass="${s3_pass:-$(read_env_var MINIO_ROOT_PASSWORD "$ENV_FILE")}"
  if [[ -z "$s3_user" || -z "$s3_pass" ]]; then
    echo "Error: S3_ACCESS_KEY/S3_SECRET_KEY (or MINIO_ROOT_USER/MINIO_ROOT_PASSWORD) must be set in $ENV_FILE." >&2
    exit 1
  fi

  local policy_json
  policy_json="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":[\"*\"]},\"Action\":[\"s3:GetBucketLocation\",\"s3:ListBucket\"],\"Resource\":[\"arn:aws:s3:::${s3_bucket}\"]},{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":[\"*\"]},\"Action\":[\"s3:GetObject\"],\"Resource\":[\"arn:aws:s3:::${s3_bucket}/*\"]}]}"

  echo "Mirroring '$source_dir/' -> RustFS S3 bucket '$s3_bucket' (public read-only)..."
  "$CONTAINER_CLI" run --rm \
    --network nibmg-infra-network \
    -v "$source_dir:/source:ro" \
    -e "AWS_ACCESS_KEY_ID=$s3_user" \
    -e "AWS_SECRET_ACCESS_KEY=$s3_pass" \
    -e "AWS_DEFAULT_REGION=us-east-1" \
    -e "S3_BUCKET=$s3_bucket" \
    -e "POLICY_JSON=$policy_json" \
    --entrypoint /bin/sh \
    amazon/aws-cli:2.27.20 \
    -c 'set -e
        aws --endpoint-url http://rustfs:9000 s3api head-bucket --bucket "$S3_BUCKET" >/dev/null 2>&1 || \
          aws --endpoint-url http://rustfs:9000 s3 mb "s3://${S3_BUCKET}"
        aws --endpoint-url http://rustfs:9000 s3 sync /source "s3://${S3_BUCKET}" --delete
        aws --endpoint-url http://rustfs:9000 s3api put-bucket-policy --bucket "$S3_BUCKET" --policy "$POLICY_JSON"'

  echo "RustFS S3 mirror complete: s3://${s3_bucket} (public read-only policy applied)."
}


# ---------------------------------------------------------------------------
# Port registry / validation helpers
# ---------------------------------------------------------------------------

PORTALS_ENV="$ROOT_DIR/infra/portals.env"

check_port_registry() {
  # Cross-check infra/portals.env against the snippets that actually
  # proxy traffic: every registered portal must be proxied at its recorded
  # port, and every proxied loopback port must be registered.
  [[ -f "$PORTALS_ENV" ]] || { echo "Error: $PORTALS_ENV not found." >&2; exit 1; }
  local rc=0 line name entry port path p port2 conf
  local registered_ports=""
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    name="${line%%=*}"
    entry="${line#*=}"
    port="${entry%%:*}"
    path="${entry#*:}"
    registered_ports="$registered_ports $port"
    if ! grep -Erq "127\.0\.0\.1:${port}\b" "$PORTALS_D_DIR" 2>/dev/null; then
      echo "Registry drift: portal '$name' (port $port, path $path) is not proxied by any snippet in $PORTALS_D_DIR" >&2
      rc=1
    fi
  done < "$PORTALS_ENV"
  for conf in "$PORTALS_D_DIR"/*.conf; do
    [[ -e "$conf" ]] || continue
    for p in $(grep -oE '127\.0\.0\.1:[0-9]+' "$conf" | sort -u); do
      port2="${p##*:}"
      case " $registered_ports " in
        *" $port2 "*) ;;
        *) echo "Registry drift: $conf proxies to $p, but port $port2 is not in $PORTALS_ENV" >&2; rc=1 ;;
      esac
    done
  done
  if [[ "$rc" -eq 0 ]]; then
    echo "Port registry: OK (no drift between $PORTALS_ENV and $PORTALS_D_DIR)"
  fi
  return "$rc"
}

check_no_placeholder_secrets() {
  # Running prod with example secrets means Rybbit's auth secret is a
  # publicly known string — fail before the stack starts, not after.
  [[ -f "$ENV_FILE" ]] || return 0
  if grep -qE 'replace_with_|your\.mail@gmail\.com|xxxxxxxxxxxxxxxx' "$ENV_FILE"; then
    echo "Error: $ENV_FILE still contains placeholder secrets (replace_with_... / example Gmail credentials)." >&2
    echo "Fill in real values before running in production mode." >&2
    exit 1
  fi
  echo "Secrets: OK (no placeholders in $ENV_FILE)"
}

check_no_public_binds() {
  # Every published port must be pinned to 127.0.0.1; only the outer nginx
  # (network_mode: host) faces the network.
  local hits
  hits="$(grep -nE '^[[:space:]]*-[[:space:]]*"?[0-9]+(\.[0-9]+){3}?:?[0-9]+:[0-9]+"?' "$ROOT_DIR"/infra/docker-compose*.yml | grep -v '127\.0\.0\.1' || true)"
  if [[ -n "$hits" ]]; then
    echo "Error: services publish ports on public interfaces (must bind 127.0.0.1 only):" >&2
    echo "$hits" >&2
    exit 1
  fi
  echo "Port binds: OK (all published ports are loopback-pinned)"
}

check_data_ownership() {
  resolve_host_ids
  local d owner bad=0
  for d in "$ROOT_DIR"/data/*/ "$ROOT_DIR"/data/rybbit/*/; do
    [[ -d "$d" ]] || continue
    owner="$(stat -c %U "$d" 2>/dev/null || echo '?')"
    if [[ "$owner" != "$(id -un "$HOST_UID" 2>/dev/null || echo "$target_user")" && "$owner" != "$(id -un)" && "$owner" != "?" ]]; then
      echo "Warning: $(realpath "$d") is owned by '$owner', not the deploy user (HOST_UID=$HOST_UID)."
      echo "         Fix with: pixi run infra-sync-owner"
      bad=1
    fi
  done
  [[ "$bad" -eq 0 ]] && echo "Data ownership: OK"
  return 0
}

# ---------------------------------------------------------------------------
# Doctor: preflight for a fresh or troubleshooting host
# ---------------------------------------------------------------------------

infra_doctor() {
  local ok=0
  echo "== Runtime =="
  detect_runtime
  detect_compose
  print_runtime_banner

  echo "== Free ports (services bind these on 127.0.0.1) =="
  local port listening
  for port in 80 443 8090 3010 8010 9000 9001; do
    if command -v ss >/dev/null 2>&1; then
      listening="$(ss -ltn "sport = :$port" 2>/dev/null | tail -n +2 || true)"
    else
      listening=""
    fi
    if [[ -n "$listening" ]]; then
      echo "  port $port: IN USE -> $listening"
    else
      echo "  port $port: free"
    fi
  done

  echo "== DNS =="
  if getent hosts "$DOMAIN" >/dev/null 2>&1; then
    echo "  $DOMAIN resolves: $(getent hosts "$DOMAIN" | awk '{print $1}' | head -1)"
  else
    echo "  WARNING: $DOMAIN does not resolve from this host"
    ok=1
  fi

  echo "== Disk =="
  df -h "$ROOT_DIR" | tail -1

  echo "== Sysctls =="
  if [[ -r /proc/sys/net/ipv4/ip_unprivileged_port_start ]]; then
    echo "  ip_unprivileged_port_start=$(cat /proc/sys/net/ipv4/ip_unprivileged_port_start) (needs <= 80 for rootless Podman)"
  fi
  if [[ -r /proc/sys/vm/overcommit_memory ]]; then
    echo "  vm.overcommit_memory=$(cat /proc/sys/vm/overcommit_memory) (Redis recommends 1)"
  fi

  echo "== SELinux =="
  if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce 2>/dev/null)" == "Enforcing" ]]; then
    if [[ "$RUNTIME" == "podman" ]]; then
      echo "  Enforcing + Podman: bind mounts under data/ need container_file_t labels."
      echo "  If portals hit 'Permission denied' on correct Unix ownership, run:"
      echo "    sudo chcon -Rt container_file_t $ROOT_DIR/data"
    else
      echo "  Enforcing (Docker): usually fine; relabel data/ if you see 'Permission denied':"
      echo "    sudo chcon -Rt container_file_t $ROOT_DIR/data"
    fi
  else
    echo "  not enforcing (or getenforce absent) - no action needed"
  fi

  [[ "$ok" -eq 0 ]] && echo "== Doctor: no blockers found =="
}

# ---------------------------------------------------------------------------
# portal-add: scaffold a new portal that satisfies the dual-runtime contract
# ---------------------------------------------------------------------------

portal_add() {
  local name="" port="" path="" image=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port) port="${2:-}"; shift 2 ;;
      --path) path="${2:-}"; shift 2 ;;
      --image) image="${2:-}"; shift 2 ;;
      -*) echo "Unknown option for portal-add: $1" >&2; exit 1 ;;
      *) name="${1}"; shift ;;
    esac
  done
  [[ -n "$name" ]] || { echo "Usage: manage.sh portal-add <name> --port <loopback-port> [--path /<public-path>] [--image <image>]" >&2; exit 1; }
  [[ "$port" =~ ^[0-9]+$ ]] || { echo "Error: --port <number> is required (loopback port)." >&2; exit 1; }
  path="${path:-/${name}}"
  image="${image:-CHANGE-ME-image}"

  local tpl="$ROOT_DIR/infra/templates/portal"
  local pdir="$ROOT_DIR/portals/$name"
  [[ -d "$tpl" ]] || { echo "Error: template $tpl missing." >&2; exit 1; }
  [[ -e "$pdir" && -e "$PORTALS_D_DIR/${name}.conf" ]] && { echo "Error: portal '$name' already exists (snippet + scaffold)."; exit 1; }

  mkdir -p "$pdir"
  if [[ ! -f "$pdir/docker-compose.yml" ]]; then
    for f in docker-compose.yml docker-compose.podman.yml .env.example; do
      sed -e "s/__PORTAL_NAME__/$name/g" -e "s/__PORTAL_PORT__/$port/g" -e "s/__PORTAL_IMAGE__/$image/g" \
          "$tpl/$f" > "$pdir/$f"
    done
    mkdir -p "$pdir/docker/nginx"
    sed -e "s/__PORTAL_NAME__/$name/g" -e "s/__PORTAL_PATH__/${path#/}/g" \
        "$tpl/docker/nginx/host-nginx-snippet.conf" > "$pdir/docker/nginx/host-nginx-snippet.conf"
    sed -e "s/__PORTAL_NAME__/$name/g"         "$tpl/docker/nginx/maintenance.html" > "$pdir/docker/nginx/maintenance.html"
    echo "Scaffold created in $pdir"
    echo "Next: replace the TODO service definition with the real portal image/config, then:"
  else
    echo "Portals/$name already exists; registering it only."
  fi

  if ! grep -q "^${name}=" "$PORTALS_ENV" 2>/dev/null; then
    echo "${name}=${port}:${path}" >> "$PORTALS_ENV"
    echo "Registered in $PORTALS_ENV: ${name}=${port}:${path}"
  fi

  if ! grep -q "name: $name" "$ROOT_DIR/infra/gatus-config.yaml" 2>/dev/null; then
    cat >> "$ROOT_DIR/infra/gatus-config.yaml" <<GATUS_EOF

  - name: $name
    group: $name
    url: "http://127.0.0.1:$port$path/api/health.php"
    interval: 60s
    conditions:
      - "[STATUS] == 200"
GATUS_EOF
    echo "Gatus endpoint added (adjust the health URL to the real one)."
  fi

  echo "Finally: pixi run infra-sync-portals --prune && pixi run infra-status"
}

# ---------------------------------------------------------------------------
# backup: export the state that matters (Postgres, Gatus, configs)
# ---------------------------------------------------------------------------

infra_backup() {
  require_env
  detect_runtime
  detect_compose
  resolve_host_ids
  local out="$ROOT_DIR/data/backups/$(date -u +%Y%m%d-%H%M%S)"
  mkdir -p "$out"
  echo "Backing up to $out"

  # Rybbit Postgres (user/site metadata): consistent live dump.
  if "$CONTAINER_CLI" ps --format '{{.Names}}' | grep -qx 'rybbit-postgres'; then
    build_compose_args "$ENV_FILE"
    "${COMPOSE_CMD[@]}" exec -T rybbit-postgres pg_dump -U rybbit rybbit > "$out/rybbit-postgres.sql"
    echo "  rybbit-postgres.sql: $(du -h "$out/rybbit-postgres.sql" | cut -f1)"
  else
    echo "  WARNING: rybbit-postgres not running; skipping Postgres dump" >&2
  fi

  # Gatus status history: SQLite file copy (status page data only).
  if [[ -f "$ROOT_DIR/data/gatus/gatus.db" ]]; then
    cp "$ROOT_DIR/data/gatus/gatus.db" "$out/gatus.db"
    echo "  gatus.db copied"
  fi

  # ClickHouse analytics events are reproducible page-view logs and can be
  # huge; they are intentionally NOT backed up. Delete old backups by hand.
  # (If that ever changes, add a clickhouse BACKUP step here.)

  # Configuration + bucket manifests: small, and needed to rebuild anywhere.
  local tar_err=0
  tar -czf "$out/config.tgz" \
        -C "$ROOT_DIR" infra/.env infra/gatus-config.yaml infra/portals.env \
        infra/nginx/portals.d infra/nginx/maintenance \
        buckets/*/SHA256SUMS 2>/dev/null || tar_err=1
  [[ "$tar_err" -eq 0 ]] && echo "  config.tgz written" || echo "  config.tgz partial (some paths absent)"
  chmod 600 "$out/config.tgz" "$out/rybbit-postgres.sql" 2>/dev/null || true
  echo "Done. Copy $out off this host (it contains secrets)."
}


# ---------------------------------------------------------------------------
# portal: start/stop/manage one portal (each portals/<name>/ is its own
# compose project; this wraps it with the right env-file and runtime overlay)
# ---------------------------------------------------------------------------

portal_manage() {
  local action="${1:-}"
  [[ -n "$action" ]] || { echo "Usage: manage.sh portal <ls|up|down|restart|logs|ps|pull|exec> [name] [extra args]" >&2; exit 1; }
  shift

  # List all portals and their compose state; needs no container runtime.
  if [[ "$action" == "ls" ]]; then
    local d n tmp
    printf "%-22s %-12s %-8s %s\n" "PORTAL" "STATE" "TEMP" "DIR"
    for d in "$ROOT_DIR"/portals/*/; do
      [[ -f "${d}docker-compose.yml" ]] || continue
      n="$(basename "$d")"
      tmp=""
      [[ -f "${d}.temporary" ]] && tmp="yes"
      local state="no compose binary"
      if command -v "$CONTAINER_CLI" >/dev/null 2>&1; then
        state="$("$CONTAINER_CLI" compose -f "${d}docker-compose.yml" ps --format '{{.State}}' 2>/dev/null | sort -u | tr '\n' ',' )"
        state="${state:-stopped}"
      fi
      printf "%-22s %-12s %-8s %s\n" "$n" "${state%,}" "$tmp" "$d"
    done
    return 0
  fi

  local name="${1:-}"
  [[ -n "$name" ]] || { echo "Usage: manage.sh portal $action <name> [extra args] (see: manage.sh portal ls)" >&2; exit 1; }
  shift
  local pdir="$ROOT_DIR/portals/$name"
  [[ -f "$pdir/docker-compose.yml" ]] || {
    echo "Error: no portal '$name' (missing $pdir/docker-compose.yml)." >&2
    echo "Known portals:" >&2; ls -d "$ROOT_DIR"/portals/*/ 2>/dev/null | xargs -r -n1 basename >&2
    exit 1
  }

  # Warn (not fail) if the portal publishes ports on public interfaces.
  if grep -qE '^[[:space:]]*-[[:space:]]*"[0-9]+:[0-9]+"' "$pdir/docker-compose.yml" \
     && ! grep -E '^[[:space:]]*-[[:space:]]*"?[0-9]+:[0-9]+"' "$pdir/docker-compose.yml" | grep -q '127\.0\.0\.1'; then
    echo "Warning: $name publishes port(s) without a 127.0.0.1 pin - reachable by bots directly." >&2
  fi

  detect_runtime
  detect_compose
  resolve_host_ids

  local args=()
  args+=(-f "$pdir/docker-compose.yml")
  # --dev: layer the portal's dev overlay (e.g. dbGENVOC's instant-reload
  # opcache override) instead of rebuilding the image on every code change.
  local use_dev=false
  local scan
  for scan in "$@"; do
    [[ "$scan" == "--dev" ]] && use_dev=true
  done
  if [[ "$use_dev" == true && "$action" != "down" && -f "$pdir/docker-compose.dev.yml" ]]; then
    args+=(-f "$pdir/docker-compose.dev.yml")
  fi
  # --dev/--build are manage.sh flags, not compose flags: never pass through.
  local pass_args=() parg
  for parg in "$@"; do
    [[ "$parg" == "--dev" || "$parg" == "--build" ]] || pass_args+=("$parg")
  done
  [[ -f "$pdir/.env" ]] && args+=(--env-file "$pdir/.env")
  # Rootless Podman overlay, same rule as the shared stack.
  if [[ "$IS_ROOTLESS_PODMAN" == true && -f "$pdir/docker-compose.podman.yml" ]]; then
    args+=(-f "$pdir/docker-compose.podman.yml")
  fi

  case "$action" in
    up)
      if [[ " $* " == *" --build "* && -f "$pdir/Dockerfile" ]]; then
        "${COMPOSE_CMD[@]}" "${args[@]}" up -d --build "${pass_args[@]}"
      else
        "${COMPOSE_CMD[@]}" "${args[@]}" up -d "${pass_args[@]}"
      fi
      ;;
    down)      "${COMPOSE_CMD[@]}" "${args[@]}" down "${pass_args[@]}" ;;
    restart)   "${COMPOSE_CMD[@]}" "${args[@]}" restart "${pass_args[@]}" ;;
    ps)        "${COMPOSE_CMD[@]}" "${args[@]}" ps "${pass_args[@]}" ;;
    pull)      "${COMPOSE_CMD[@]}" "${args[@]}" pull "${pass_args[@]}" ;;
    logs)      "${COMPOSE_CMD[@]}" "${args[@]}" logs -f --tail=100 "${pass_args[@]}" ;;
    exec)      [[ -n "${1:-}" ]] || { echo "Usage: manage.sh portal exec <name> <service> [cmd...]" >&2; exit 1; }
               "${COMPOSE_CMD[@]}" "${args[@]}" exec "$@" ;;
    *) echo "Unknown portal action: $action" >&2; exit 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# bucket-add: onboard a new static bucket in one command (config + dir +
# Gatus check), then publish content into it with bucket-publish.
# ---------------------------------------------------------------------------
bucket_add() {
  local bucket_name="" source_dir="" add_gatus=true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --from)    source_dir="${2:-}"; shift 2 ;;
      --no-gatus) add_gatus=false; shift ;;
      -*) echo "Unknown option for bucket-add: $1 (usage: bucket-add <name> [--from dir] [--no-gatus])" >&2; exit 1 ;;
      *) bucket_name="$1"; shift ;;
    esac
  done
  [[ -n "$bucket_name" ]] || { echo "Usage: manage.sh bucket-add <name> [--from dir] [--no-gatus]" >&2; exit 1; }
  [[ "$bucket_name" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "Error: bucket name may only contain letters, digits, '-' and '_'." >&2; exit 1; }

  local template="$ROOT_DIR/infra/nginx/buckets.d/_bucket.conf.template"
  local conf_out="$ROOT_DIR/infra/nginx/buckets.d/${bucket_name}-s3.conf"
  [[ -f "$conf_out" ]] && { echo "Error: bucket '$bucket_name' already has a snippet ($conf_out)." >&2; exit 1; }
  [[ -f "$template" ]] || { echo "Error: template not found: $template" >&2; exit 1; }

  # 1. Render the read-only static-bucket snippet from the template.
  sed "s/__BUCKET_NAME__/$bucket_name/g" "$template" > "$conf_out"
  chmod 644 "$conf_out"
  echo "Rendered snippet: infra/nginx/buckets.d/${bucket_name}-s3.conf (route: /${bucket_name}-s3/)"

  # 2. Create the bucket directory and publish (empty is fine; content comes later).
  bucket_publish "$bucket_name" ${source_dir:+--from "$source_dir"}

  # 3. Gatus endpoint on /<name>-s3/SHA256SUMS (idempotent).
  if [[ "$add_gatus" == true ]]; then
    if grep -q "${bucket_name}-s3/SHA256SUMS" "$ROOT_DIR/infra/gatus-config.yaml" 2>/dev/null; then
      echo "Gatus endpoint already present for $bucket_name."
    else
      cat >> "$ROOT_DIR/infra/gatus-config.yaml" <<GATUSEOF

  - name: $bucket_name (Resources Bucket)
    group: $bucket_name
    url: "http://host.docker.internal/${bucket_name}-s3/SHA256SUMS"
    interval: 60s
    headers:
      User-Agent: "Gatus/1.0"
    client:
      timeout: 10s
      insecure: true
    conditions:
      - "[STATUS] == 200"
GATUSEOF
      echo "Added Gatus endpoint for /${bucket_name}-s3/ (restart Gatus to pick it up: pixi run infra-restart)."
    fi
  fi

  # 4. Validate + activate if the shared stack is up; otherwise tell the user.
  local runtime_available=false
  if command -v docker >/dev/null 2>&1 || command -v podman >/dev/null 2>&1; then
    detect_runtime
    runtime_available=true
  fi
  if [[ "$runtime_available" == true ]] \
     && "$CONTAINER_CLI" ps --format '{{.Names}}' 2>/dev/null | grep -qx "$OUTER_NGINX_CONTAINER"; then
    "$CONTAINER_CLI" exec "$OUTER_NGINX_CONTAINER" nginx -t
    "$CONTAINER_CLI" exec "$OUTER_NGINX_CONTAINER" nginx -s reload
    echo "Bucket live at /${bucket_name}-s3/ (outer Nginx reloaded)."
  else
    echo "Outer Nginx not running (or no container runtime here): bucket config is staged and will load on next 'pixi run infra-up-<mode>' or 'pixi run infra-sync-portals'."
  fi
  echo "Next: put content in buckets/$bucket_name/ then 'pixi run bucket-publish $bucket_name'."
}

# ---------------------------------------------------------------------------
# portal-temp / portal-temp-rm: throwaway portal on a pre-declared route.
#   pixi run portal-temp mytest --port 8097 --image nginx:alpine --path /mytest
#   ... iterate/test ... then: pixi run portal-temp-rm mytest --yes
# Uses the full dual-runtime scaffold, so a temp portal obeys the same
# loopback-only + UID + read-only rules as permanent ones.
# ---------------------------------------------------------------------------
portal_temp() {
  local name="" port="" path="" image=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)  port="${2:-}"; shift 2 ;;
      --path)  path="${2:-}"; shift 2 ;;
      --image) image="${2:-}"; shift 2 ;;
      -*) echo "Unknown option for portal-temp: $1" >&2; exit 1 ;;
      *) name="${1}"; shift ;;
    esac
  done
  [[ -n "$name" ]] || { echo "Usage: manage.sh portal-temp <name> --port <loopback-port> --image <image> [--path /<route>]" >&2; exit 1; }
  [[ "$port" =~ ^[0-9]+$ ]] || { echo "Error: --port <number> is required." >&2; exit 1; }
  [[ -n "$image" ]] || { echo "Error: --image <image> is required for a temp portal (e.g. nginx:alpine)." >&2; exit 1; }
  path="${path:-/${name}}"

  # Reuse the portal-add scaffold, then stamp + configure it for instant use.
  portal_add "$name" --port "$port" --path "$path" --image "$image"
  touch "$ROOT_DIR/portals/$name/.temporary"

  # Temp portal = runs NOW. Create its .env with the port already set so
  # infra-sync-portals renders the snippet with the right upstream.
  if [[ ! -f "$ROOT_DIR/portals/$name/.env" ]]; then
    sed "s/^HTTP_PORT=.*/HTTP_PORT=$port/" "$ROOT_DIR/portals/$name/.env.example"       > "$ROOT_DIR/portals/$name/.env"
  fi

  # Gatus: generic images have no /api/health.php - check the route root
  # instead, and replace the scaffold's endpoint if it was added.
  local gatus="$ROOT_DIR/infra/gatus-config.yaml"
  if grep -q "name: $name$" "$gatus" && grep -B1 -A3 "name: $name$" "$gatus" | grep -q "health.php"; then
    python3 - "$gatus" "$name" "$port" "$path" <<'PY_GATUS'
import sys, re
gatus, name, port, path = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
s = open(gatus).read()
block = ('  - name: %s\n    group: %s\n    url: "http://127.0.0.1:%s%s"\n'
         '    interval: 60s\n    conditions:\n      - "[STATUS] < 500"\n' % (name, name, port, path))
s = re.sub(r'\n  - name: %s\n    group: %s\n    url: "[^"]*health\.php"[^\n]*\n    interval: \d+s\n    conditions:\n      - "\[STATUS\] == 200"\n' % (re.escape(name), re.escape(name)),
           '\n' + block, s, count=1)
open(gatus, 'w').write(s)
PY_GATUS
    echo "Gatus endpoint now checks http://127.0.0.1:$port$path"
  fi

  # Sync the snippet and bring it up if this machine can; otherwise stage.
  if command -v docker >/dev/null 2>&1 || command -v podman >/dev/null 2>&1; then
    detect_runtime
    if "$CONTAINER_CLI" ps --format '{{.Names}}' 2>/dev/null | grep -qx "$OUTER_NGINX_CONTAINER"; then
      sync_portals
      portal_manage up "$name"
      echo
      echo "Temp portal '$name' is live on route $path (loopback port $port)."
      echo "Remove it when done: pixi run portal-temp-rm $name --yes"
      return 0
    fi
  fi
  echo
  echo "Staged (no container runtime / outer nginx here). On a host with the stack:"
  echo "  pixi run portal-temp $name --port $port --image $image --path $path"
  echo "  # or from this checkout: pixi run infra-sync-portals && pixi run portal-up $name"
}

portal_temp_rm() {
  local name="" assume_yes=false force=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --yes) assume_yes=true; shift ;;
      --force) assume_yes=true; force=true; shift ;;
      -*) echo "Unknown option for portal-temp-rm: $1" >&2; exit 1 ;;
      *) name="${1}"; shift ;;
    esac
  done
  [[ -n "$name" ]] || { echo "Usage: manage.sh portal-temp-rm <name> --yes" >&2; exit 1; }
  local pdir="$ROOT_DIR/portals/$name"
  [[ -d "$pdir" ]] || { echo "Error: no portal scaffold at $pdir." >&2; exit 1; }
  if [[ ! -f "$pdir/.temporary" && "$force" != true ]]; then
    echo "Error: '$name' is not marked temporary (.temporary missing)." >&2
    echo "Refusing to remove a permanent portal. Use --force to override." >&2
    exit 1
  fi
  if [[ "$assume_yes" != true ]]; then
    echo "Refusing to remove without --yes." >&2
    exit 1
  fi

  # Stop and remove containers if a runtime is available.
  if command -v docker >/dev/null 2>&1 || command -v podman >/dev/null 2>&1; then
    detect_runtime
    if "$CONTAINER_CLI" ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^$name"; then
      portal_manage down "$name" || true
    fi
  fi

  # Deregister: portals.env line, Gatus block, snippet, scaffold.
  if grep -q "^${name}=" "$PORTALS_ENV" 2>/dev/null; then
    sed -i "/^${name}=/d" "$PORTALS_ENV"
    echo "Removed $name from $PORTALS_ENV"
  fi
  python3 - "$ROOT_DIR/infra/gatus-config.yaml" "$name" <<'PY_RM'
import sys, re
gatus, name = sys.argv[1], sys.argv[2]
s = open(gatus).read()
s2 = re.sub(r'\n  - name: %s\n    group: %s\n    url: "http://127\.0\.0\.1:\d+[^"]*"\n    interval: \d+s\n(?:    [a-zA-Z_]+: ?[^\n]*\n)*    conditions:\n(?:      - "[^"]*"\n)+'
            % (re.escape(name), re.escape(name)), '\n', s, count=1)
if s2 != s:
    open(gatus, 'w').write(s2)
    print("Removed %s Gatus endpoint" % name)
PY_RM
  rm -f "$PORTALS_D_DIR/${name}.conf"
  rm -rf "$pdir"
  echo "Removed snippet and scaffold for '$name'."
  if command -v docker >/dev/null 2>&1 || command -v podman >/dev/null 2>&1; then
    if "$CONTAINER_CLI" ps --format '{{.Names}}' 2>/dev/null | grep -qx "$OUTER_NGINX_CONTAINER"; then
      "$CONTAINER_CLI" exec "$OUTER_NGINX_CONTAINER" nginx -t && "$CONTAINER_CLI" exec "$OUTER_NGINX_CONTAINER" nginx -s reload
      echo "Outer Nginx reloaded: route removed."
    fi
  else
    echo "Run 'pixi run infra-sync-portals --prune' on the stack host to purge the route."
  fi
}

# Parse command and optional --dev / --prod flag
cmd="${1:-help}"
shift || true

cli_env=""
remaining_args=()
for arg in "$@"; do
  case "$arg" in
    --dev) cli_env="dev" ;;
    --prod) cli_env="prod" ;;
    *) remaining_args+=("$arg") ;;
  esac
done

resolve_env_mode "$cli_env"

case "$cmd" in
  up)
    require_env
    detect_runtime
    detect_compose
    print_runtime_banner
    resolve_host_ids
    ensure_data_dirs
    preflight_checks
    build_compose_args "$ENV_FILE"
    "${COMPOSE_CMD[@]}" "${COMPOSE_ARGS[@]}" up -d
    ;;
  down)
    require_env
    detect_runtime
    detect_compose
    print_runtime_banner
    resolve_host_ids
    build_compose_args "$ENV_FILE"
    "${COMPOSE_CMD[@]}" "${COMPOSE_ARGS[@]}" down
    ;;
  status)
    detect_runtime
    print_runtime_banner
    "$CONTAINER_CLI" ps --filter "name=nibmg-" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
    echo "---"
    curl -s -o /dev/null -w "Outer Nginx HTTP  (80):  HTTP %{http_code}\n" http://127.0.0.1/ || true
    if [[ "$INFRA_ENV_MODE" == "prod" ]]; then
      curl -s -o /dev/null --resolve "${DOMAIN}:443:127.0.0.1" -w "Outer Nginx HTTPS (443): HTTP %{http_code}\n" "https://${DOMAIN}/" || true
      curl -s -o /dev/null --resolve "${DOMAIN}:443:127.0.0.1" -w "Outer Nginx /analytics:  HTTP %{http_code}\n" "https://${DOMAIN}/analytics" || true
    else
      curl -s -o /dev/null -w "Outer Nginx /analytics:  HTTP %{http_code}\n" http://127.0.0.1/analytics || true
    fi
    curl -s -o /dev/null -w "Gatus (8090):            HTTP %{http_code}\n" http://127.0.0.1:8090/ || true
    curl -s -o /dev/null -w "Rybbit Backend (8010):   HTTP %{http_code}\n" http://127.0.0.1:8010/api/health || true
    curl -s -o /dev/null -w "Rybbit Client (3010):    HTTP %{http_code}\n" http://127.0.0.1:3010/analytics || true
    curl -s -o /dev/null -w "RustFS S3 API (9000):    HTTP %{http_code}\n" http://127.0.0.1:9000/health || true
    if [[ "$INFRA_ENV_MODE" == "prod" ]]; then
      curl -s -o /dev/null --resolve "${DOMAIN}:443:127.0.0.1" -w "OraRaksha S3 (HTTPS):    HTTP %{http_code}\n" "https://${DOMAIN}/oraraksha-s3/SHA256SUMS" || true
    else
      curl -s -o /dev/null -w "OraRaksha S3 (HTTP):     HTTP %{http_code}\n" http://127.0.0.1/oraraksha-s3/SHA256SUMS || true
    fi
    ;;
  sync-owner)
    require_env
    detect_runtime
    detect_compose
    print_runtime_banner
    resolve_host_ids
    ensure_data_dirs
    build_compose_args "$ENV_FILE"
    "${COMPOSE_CMD[@]}" "${COMPOSE_ARGS[@]}" down
    # Portals keep their own state (e.g. portals/dbgenvoc_v1/data/) outside
    # infra data/; a HOST_USER change must not leave those stale-owned.
    for portal_data in "$ROOT_DIR"/portals/*/data; do
      [[ -d "$portal_data" ]] || continue
      if [[ "$IS_ROOTLESS_PODMAN" == true ]]; then
        chown -R "${HOST_UID}:${HOST_GID}" "$portal_data" 2>/dev/null || \
          echo "Warning: could not chown $portal_data (run inside the deploy user shell)" >&2
      else
        "$CONTAINER_CLI" run --rm -v "$portal_data:/target" redis:7.4-alpine \
          sh -c "chown -R ${HOST_UID}:${HOST_GID} /target"
      fi
      echo "Portal data ownership synced: $portal_data"
    done

    if [[ "$IS_ROOTLESS_PODMAN" == true ]]; then
      echo "Rootless Podman uses userns_mode=keep-id; ensuring local data/ permissions directly..."
      chmod 700 "$ROOT_DIR/data/rybbit/postgres" 2>/dev/null || true
    else
      "$CONTAINER_CLI" run --rm -v "$ROOT_DIR/data:/target" redis:7.4-alpine \
        sh -c "chown -R ${HOST_UID}:${HOST_GID} /target && chmod 700 /target/rybbit/postgres"
    fi
    "${COMPOSE_CMD[@]}" "${COMPOSE_ARGS[@]}" up -d
    ;;
  sync-portals)
    detect_runtime
    detect_compose
    sync_portals "${remaining_args[@]}"
    ;;
  cert-setup)
    detect_runtime
    cert_setup
    ;;
  bucket-add)
    bucket_add "${remaining_args[@]}"
    ;;
  bucket-publish)
    bucket_publish "${remaining_args[@]}"
    ;;
  bucket-mirror)
    require_env
    detect_runtime
    bucket_mirror "${remaining_args[@]}"
    ;;
  portal-add)
    portal_add "${remaining_args[@]}"
    ;;
  portal)
    portal_manage "${remaining_args[@]}"
    ;;
  portal-temp)
    portal_temp "${remaining_args[@]}"
    ;;
  portal-temp-rm)
    portal_temp_rm "${remaining_args[@]}"
    ;;
  backup)
    infra_backup
    ;;
  doctor)
    require_env
    infra_doctor
    ;;
  validate)
    detect_runtime
    detect_compose
    print_runtime_banner
    for mode in dev prod; do
      INFRA_ENV_MODE="$mode"
      build_compose_args "$ENV_EXAMPLE"
      "${COMPOSE_CMD[@]}" "${COMPOSE_ARGS[@]}" config --quiet
      echo "Compose config (${mode}): OK"
    done
    # Rootless-Podman overlay combo (prod): catches a missing
    # userns_mode: keep-id on a new service before production does.
    # Rendered regardless of the detected runtime: this only checks
    # config, and Docker Compose renders podman overlays just fine.
    INFRA_ENV_MODE="prod"
    build_compose_args "$ENV_EXAMPLE"
    "${COMPOSE_CMD[@]}" "${COMPOSE_ARGS[@]}" -f "$COMPOSE_PODMAN" config --quiet
    echo "Compose config (prod + podman overlay): OK"
    check_port_registry
    check_no_public_binds
    check_no_placeholder_secrets
    check_data_ownership
    ;;
  *)
    cat >&2 <<EOF
Usage: $0 <command> [--dev|--prod]

Commands:
  up [--dev|--prod]             Start shared infra stack (auto-detects Docker/Podman)
  down [--dev|--prod]           Stop shared infra stack
  status [--dev|--prod]         Show container status & endpoint health checks
  sync-owner [--dev|--prod]     Re-sync data/ directory ownership and restart stack
  sync-portals [--prune]        Sync portal Nginx snippets & reload outer Nginx
  cert-setup                    Install Certbot deploy hook & sync TLS certs to data/certs/
  bucket-add <name> [--from dir] [--no-gatus]
                                Onboard a new bucket: render snippet from template,
                                create+publish dir, add Gatus check, activate
  bucket-publish [name] [--from dir]  Sync (optional), regenerate SHA256SUMS, and lock buckets/<name> read-only
  bucket-mirror [name] [s3-bucket]    Mirror buckets/<name> to RustFS S3 and set public read-only policy
  validate                      Validate dev & prod Compose configurations
  doctor                        Preflight: runtime, free ports, DNS, sysctls, SELinux
  portal-add <name> --port N    Scaffold a new dual-runtime portal (Docker + rootless Podman)
  portal-temp <name> --port N --image IMG [--path /route]
                                Throwaway test portal on a pre-declared route:
                                scaffold + register + sync + up in one command
  portal-temp-rm <name> --yes   Stop, deregister and delete a temp portal (--force
                                removes a portal without the .temporary marker)
  portal ls                     List all portals and their container state
  portal up|down|restart|logs|ps|pull|exec <name> [args]
                                Manage one portal's compose stack from here
                                (applies its .env and podman overlay automatically)
  backup                        Export Postgres, Gatus DB and configs to data/backups/
EOF
    exit 1
    ;;
esac
