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
  elif [[ "$forced" == "docker" ]]; then
    if ! command -v docker >/dev/null 2>&1; then
      echo "Error: CONTAINER_RUNTIME=docker set, but 'docker' was not found in PATH." >&2
      exit 1
    fi
    RUNTIME="docker"
    CONTAINER_CLI="docker"
  elif [[ "${DOCKER_HOST:-}" == *podman* ]] && command -v podman >/dev/null 2>&1; then
    RUNTIME="podman"
    CONTAINER_CLI="podman"
  elif command -v docker >/dev/null 2>&1; then
    if docker --version 2>&1 | grep -qi "podman"; then
      RUNTIME="podman"
      CONTAINER_CLI="$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)"
    elif command -v podman >/dev/null 2>&1 && [[ ! -S /var/run/docker.sock ]]; then
      # Docker CLI (e.g. installed alongside docker-compose-v2) with no Docker daemon -> use Podman
      RUNTIME="podman"
      CONTAINER_CLI="podman"
    elif docker info 2>&1 | grep -qi "podman"; then
      RUNTIME="podman"
      CONTAINER_CLI="$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)"
    else
      RUNTIME="docker"
      CONTAINER_CLI="docker"
    fi
  elif command -v podman >/dev/null 2>&1; then
    RUNTIME="podman"
    CONTAINER_CLI="podman"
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

  # 5. Soft warning for Redis memory overcommit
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
  local bucket_name="oraraksha"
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
    find . -type f ! -name SHA256SUMS | sort | xargs -r sha256sum > SHA256SUMS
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
  bucket-publish)
    bucket_publish "${remaining_args[@]}"
    ;;
  bucket-mirror)
    require_env
    detect_runtime
    bucket_mirror "${remaining_args[@]}"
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
  bucket-publish [name] [--from dir]  Sync (optional), regenerate SHA256SUMS, and lock buckets/<name> read-only
  bucket-mirror [name] [s3-bucket]    Mirror buckets/<name> to RustFS S3 and set public read-only policy
  validate                      Validate dev & prod Compose configurations
EOF
    exit 1
    ;;
esac
