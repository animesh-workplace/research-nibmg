# NIBMG Research Portals — Server Operations

Host-level reverse proxy, shared monitoring, analytics, GeoIP, and maintenance configuration for hosting multiple independent NIBMG research portals behind a single Nginx instance.

Each portal lives in its own Git repository under `portals/` (gitignored here) and manages its own `docker-compose.yml`.

## Port Registry

All services **must bind to `127.0.0.1` only** (never `0.0.0.0`). Only the host Nginx reverse proxy listens on public interfaces (ports 80/443).

| Service / Portal | Public Path | Local Bind Address | Component |
| :--- | :--- | :--- | :--- |
| **dbGENVOC** | `/dbgenvoc` | `127.0.0.1:8001` | Web + API stack |
| **INSACOG DataHub** | `/insacog-datahub` | `127.0.0.1:3002` | Web frontend |
| **INSACOG DataHub** | `/insacog-datahub/api` | `127.0.0.1:8002` | Backend API |
| **Rybbit** | `/analytics` | `127.0.0.1:3010` | Analytics UI |
| **Rybbit** | `/analytics/api` | `127.0.0.1:8010` | Analytics API |
| **Gatus** | `/status` | `127.0.0.1:8090` | Status dashboard |

## 1. Host Nginx Setup

1. Update `server_name` in `nginx/main.conf` to your production FQDN.
2. Install the main config, portal snippets, and static maintenance pages:

```bash
sudo cp nginx/main.conf /etc/nginx/sites-available/nibmg-portals.conf
sudo ln -sfn /etc/nginx/sites-available/nibmg-portals.conf /etc/nginx/sites-enabled/nibmg-portals.conf

sudo mkdir -p /etc/nginx/portals.d
sudo cp nginx/portals.d/*.conf /etc/nginx/portals.d/

sudo mkdir -p /var/www/maintenance
sudo cp nginx/maintenance/dbgenvoc.html /var/www/maintenance/dbgenvoc.html
```

3. Test and reload Nginx:

```bash
sudo nginx -t && sudo systemctl reload nginx
```

4. Once TLS certificates are provisioned (e.g., via Certbot), enable the commented HTTPS + HSTS server block in `nginx/main.conf` and redirect port 80 to HTTPS.

### dbGENVOC Port Alignment

In `portals/dbgenvoc_v1/.env`, set:

```dotenv
HTTP_PORT=8001
```

This matches the `http://127.0.0.1:8001` upstream in `nginx/portals.d/dbgenvoc.conf`.

## 2. Planned Maintenance Toggle

Host Nginx automatically serves `/var/www/maintenance/dbgenvoc.html` (HTTP 503 with `Retry-After: 300` and `Cache-Control: no-store`) if the `dbGENVOC` container stack returns `502`/`503`/`504`.

To trigger planned maintenance manually **without reloading Nginx or stopping containers**:

```bash
# Enable maintenance mode
sudo touch /var/www/maintenance/dbgenvoc.flag

# Disable maintenance mode
sudo rm -f /var/www/maintenance/dbgenvoc.flag
```

## 3. Starting Shared Infrastructure (`infra/`)

The `infra/` stack runs Gatus (`/status`), Rybbit (`/analytics`, backed by internal Postgres, Redis, and ClickHouse), and MaxMind `geoipupdate` (refreshes `GeoLite2-City.mmdb` every 72h, mounted read-only into Rybbit).

All persistent databases, GeoIP files, and host Nginx logs/cache are stored locally under `data/` (gitignored) so state survives container restarts and recreates:

| Local Path | Used By | Contents |
| :--- | :--- | :--- |
| `data/gatus/` | Gatus | `gatus.db` (SQLite health history) |
| `data/geoip/` | `geoipupdate` → `rybbit-backend` (`:ro`) | `GeoLite2-City.mmdb` |
| `data/certs/` | Certbot deploy hook → `nibmg-nginx` (`:ro`) | `fullchain.pem`, `privkey.pem` (prod) |
| `data/rybbit/postgres/` | Rybbit Postgres | User/site metadata |
| `data/rybbit/redis/` | Rybbit Redis | AOF persistence |
| `data/rybbit/clickhouse/` | Rybbit ClickHouse | Analytics event store |
| `data/nginx/logs/` | Outer Nginx (`nibmg-nginx`) | `access.log`, `error.log` |
| `data/nginx/cache/` | Outer Nginx (`nibmg-nginx`) | `portals_cache` proxy cache |

`infra/manage.sh` auto-detects **Docker** and **Podman** (both rootless and rootful): on rootless Podman it automatically enables `podman.socket`, exports `DOCKER_HOST`, applies `infra/docker-compose.podman.yml` (`userns_mode: keep-id`), and checks unprivileged port / registry / TLS prerequisites before starting. All internal shared-infra services communicate over the dedicated `nibmg-infra-network` bridge network.

### Preferred Container Runtime: Rootless Podman (Recommended for Production)

**Rootless Podman** is preferred over Docker Engine for production NIBMG servers because:
- **No root daemon:** Podman is daemonless, eliminating a persistent root-privileged background service.
- **Rootless isolation:** Containers run under a regular unprivileged host user (e.g., `nibmg`) using Linux user namespaces, shrinking the blast radius of any container breakout.
- **Drop-in Docker compatibility:** Pairing `podman` + `podman-docker` + `docker-compose-v2` (over the user `podman.socket`) gives full Compose v2 support (`depends_on: condition: service_healthy`, `build:`, `healthcheck`, `pids_limit`) while avoiding legacy Python `docker-compose` v1 and older `podman-compose 1.0.x` bugs.

#### One-Time Rootless Podman Host Setup (Ubuntu / Debian)

```bash
# 1. Install Podman, the docker CLI shim, and Docker Compose v2
#    (remove legacy python docker-compose v1 / podman-compose 1.0.x if present)
sudo apt remove -y docker-compose podman-compose 2>/dev/null || true
sudo apt update && sudo apt install -y podman podman-docker docker-compose-v2

# 2. Point Podman's compose provider to Docker Compose v2 and disable default ping_group_range sysctl
#    (prevents `crun: write to /proc/sys/net/ipv4/ping_group_range: Invalid argument` under userns_mode: keep-id)
mkdir -p ~/.config/containers
cat <<'EOF' > ~/.config/containers/containers.conf
[engine]
compose_providers = ["/usr/libexec/docker/cli-plugins/docker-compose"]

[containers]
default_sysctls = []
EOF

# 3. Enable rootless Podman socket and export DOCKER_HOST for your shell
systemctl --user enable --now podman.socket
echo 'export DOCKER_HOST="unix://${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"' >> ~/.bashrc
source ~/.bashrc

# 4. Allow rootless ports 80/443 (nibmg-nginx), Redis memory overcommit, and Docker Hub short names
sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80 vm.overcommit_memory=1
echo "net.ipv4.ip_unprivileged_port_start=80" | sudo tee /etc/sysctl.d/99-podman-ports.conf
echo "vm.overcommit_memory = 1" | sudo tee /etc/sysctl.d/99-redis.conf
echo 'unqualified-search-registries = ["docker.io"]' | sudo tee /etc/containers/registries.conf.d/dockerhub.conf

# 5. Verify (should report Podman + Docker Compose v2)
podman --version && docker compose version
```

*(Standard Docker Engine is also fully supported for local development — `infra/manage.sh` detects the runtime automatically and skips the rootless Podman overlay on Docker.)*

### Development (HTTP only, port 80)

```bash
cp infra/.env.example infra/.env
# Edit infra/.env with secrets (set INFRA_ENV=dev, RYBBIT_BASE_URL=http://127.0.0.1)
pixi run infra-up-dev
pixi run infra-status
```

### Production (HTTPS on 443 + Let's Encrypt auto-renewal)

```bash
cp infra/.env.example infra/.env
# Edit infra/.env with real secrets, INFRA_ENV=prod, DOMAIN=research.nibmg.ac.in,
# RYBBIT_BASE_URL=https://research.nibmg.ac.in, RYBBIT_NODE_ENV=production

# 1. Obtain initial Let's Encrypt cert (while port 80 is free) and install the deploy hook
sudo apt update && sudo apt install -y certbot
sudo mkdir -p /var/www/certbot
sudo certbot certonly --standalone -d research.nibmg.ac.in
pixi run infra-cert-setup

# 2. Start production stack
pixi run infra-up-prod
pixi run infra-status-prod

# 3. Switch Certbot to zero-downtime --webroot renewal & verify
sudo certbot certonly --webroot -w /var/www/certbot -d research.nibmg.ac.in --force-renewal
sudo /etc/letsencrypt/renewal-hooks/deploy/sync-nibmg-certs.sh
sudo certbot renew --dry-run
```

Other helper tasks:

```bash
pixi run infra-up            # Uses INFRA_ENV from infra/.env (defaults to dev)
pixi run infra-down-dev      # Stop dev stack
pixi run infra-down-prod     # Stop prod stack
pixi run infra-sync-portals  # Sync portal Nginx snippets + maintenance pages & reload nibmg-nginx
pixi run infra-sync-owner    # Re-sync data/ ownership if switching HOST_USER
pixi run infra-cert-setup    # Install Certbot deploy hook & sync certs into data/certs/
pixi run infra-validate      # Validate both dev & prod Compose configs (no secrets required)
```

To also remove stale portal `.conf` files from `infra/nginx/portals.d/` (preserving shared `gatus.conf`, `rybbit.conf`, and `insacog-datahub.conf`):

```bash
pixi run infra-sync-portals --prune
```

## 4. Adding a New Portal (4-Step Checklist)

1. **Reserve a loopback port**: Pick the next unused `127.0.0.1:<port>` and record it in the Port Registry table above.
2. **Clone & configure the portal**: Clone the portal's Git repo into `portals/<portal-name>/` and bind its published port(s) strictly to `127.0.0.1:<port>`.
3. **Add an Nginx snippet**: Create `nginx/portals.d/<portal-name>.conf` (and optionally a maintenance HTML page in `nginx/maintenance/`), copy it to `/etc/nginx/portals.d/`, and run `sudo nginx -t && sudo systemctl reload nginx`.
4. **Add a Gatus health check**: Add an endpoint entry in `infra/gatus-config.yaml` and restart Gatus (`docker compose -f infra/docker-compose.yml restart gatus`).
