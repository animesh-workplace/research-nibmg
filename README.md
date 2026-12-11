# NIBMG Research Portals

This repository manages host-level operations for NIBMG research portals. It runs the outer Nginx reverse proxy (`nibmg-nginx`), Gatus status monitoring, Rybbit analytics, MaxMind GeoIP updates, RustFS S3 mirroring, and static resource buckets.

Each portal lives in its own Git repository under `portals/` (gitignored here) and manages its own `docker-compose.yml`.

## Port registry

Every backend service must bind to `127.0.0.1` only. Never bind a container port to `0.0.0.0`. Only the outer `nibmg-nginx` container (`network_mode: host`) listens on ports 80 and 443.

`infra/portals.env` is the single source of truth for ports and public paths. `pixi run infra-validate` fails if any Nginx snippet in `infra/nginx/portals.d/` drifts from it. To change a port, update `infra/portals.env` and the portal's own `.env`, then run `pixi run infra-sync-portals`.

Port ranges follow three series:

- `3000` series: shared infrastructure tools (such as Rybbit and Gatus)
- `8000` series: research portals
- `9000` series: bucket and S3 services (such as RustFS)

See `infra/portals.env` for the canonical registry file.

### Portal and bucket names

Use distinct names so portals and RustFS buckets never collide on the root domain:

- **Portals:** Use lowercase names without a `-bucket` suffix (for example `/dbgenvoc`, `/fibroscape`, `/insacog`). Never use reserved infrastructure paths (`analytics`, `status`, `rustfs`, `iceberg`, `privacy`).
- **Buckets:** Always end RustFS bucket names with `-bucket` (for example `oraraksha-bucket`, `dbgenvoc-bucket`). Unmatched root paths route to RustFS, so the `-bucket` suffix prevents collisions with portal routes.

### Publicly available services

`nibmg-nginx` listens on ports 80 and 443 and proxies these routes to loopback ports:

| Category | Service or portal | Public path | Loopback upstream | Notes |
| :--- | :--- | :--- | :--- | :--- |
| Infra (`3000`) | `rybbit-client` | `/analytics` | `127.0.0.1:3000` (container `3002`) | Analytics UI |
| Infra (`3000`) | `rybbit-api` | `/analytics/api` | `127.0.0.1:3001` (container `3001`) | Analytics API |
| Infra (`3000`) | `gatus` | `/status` | `127.0.0.1:3002` (container `8080`) | Status dashboard |
| Portal (`8000`) | `dbgenvoc` | `/dbgenvoc` | `127.0.0.1:8000` | Web and API |
| Portal (`8000`) | `fibroscape` | `/fibroscape` | `127.0.0.1:8001` | Web and API |
| Portal (`8000`) | `insacog-datahub` | `/insacog` | `127.0.0.1:8002` | Web and API |
| Portal (`8000`) | `oraraksha` | `/oraraksha/` | `127.0.0.1:8003` | Web |
| Portal (`8000`) | `oraraksha-api` | `/oraraksha/api/` | `127.0.0.1:8004` | API |
| Portal (`8000`) | `nc-spark` | `/nc-spark/` | `127.0.0.1:8005` | Web and API |
| Bucket (`9000`) | `rustfs-s3` | `/<bucket>/` | `127.0.0.1:9000` | S3 API (root fallback) |
| Bucket (`9000`) | `rustfs-console` | `/rustfs/console/` | `127.0.0.1:9001` | RustFS Web Console |

### Internal-only services

These services have no public route:

| Category | Service | Internal port | Scope |
| :--- | :--- | :--- | :--- |
| Infra | `rybbit-postgres` | `5432` | `nibmg-infra-network` only |
| Infra | `rybbit-redis` | `6379` | `nibmg-infra-network` only |
| Infra | `rybbit-clickhouse` | `8123` (HTTP), `9000` (native) | `nibmg-infra-network` only |
| Infra | `geoipupdate` | none | Periodic updater, shared volume to `rybbit-backend` |

## Initial setup

### 1. Choose a container runtime

`infra/manage.sh` detects Docker and Podman automatically and works on both. We recommend rootless Podman in production because it runs without a root daemon and isolates containers in user namespaces.

Runtime detection order:

1. `CONTAINER_RUNTIME=docker` or `CONTAINER_RUNTIME=podman` in `infra/.env`.
2. `DOCKER_HOST` pointing to a Podman socket.
3. A `docker` binary that is the `podman-docker` shim.
4. A `docker` binary with no `/var/run/docker.sock` while `podman` exists.
5. A Docker socket served by `podman system service`.
6. Standard Docker Engine, or Podman alone.

For local development on a laptop, install Docker Engine and `docker-compose-v2`. For production on Ubuntu or Debian with rootless Podman, run this one-time host setup:

```bash
# 1. Install Podman, the docker CLI shim, and Docker Compose v2
sudo apt remove -y docker-compose podman-compose 2>/dev/null || true
sudo apt update && sudo apt install -y podman podman-docker docker-compose-v2

# 2. Configure Compose provider and disable default ping_group_range sysctl
mkdir -p ~/.config/containers
cat <<'EOF' > ~/.config/containers/containers.conf
[engine]
compose_providers = ["/usr/libexec/docker/cli-plugins/docker-compose"]

[containers]
default_sysctls = []
EOF

# 3. Enable the user Podman socket and export DOCKER_HOST
systemctl --user enable --now podman.socket
echo 'export DOCKER_HOST="unix://${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/podman/podman.sock"' >> ~/.bashrc
source ~/.bashrc

# 4. Allow rootless ports 80/443, Redis memory overcommit, and Docker Hub short names
sudo sysctl -w net.ipv4.ip_unprivileged_port_start=80 vm.overcommit_memory=1
echo "net.ipv4.ip_unprivileged_port_start=80" | sudo tee /etc/sysctl.d/99-podman-ports.conf
echo "vm.overcommit_memory = 1" | sudo tee /etc/sysctl.d/99-redis.conf
echo 'unqualified-search-registries = ["docker.io"]' | sudo tee /etc/containers/registries.conf.d/dockerhub.conf

# 5. Verify both tools respond
podman --version && docker compose version
```

### 2. Create and fill `infra/.env`

Copy the template to `infra/.env`:

```bash
cp infra/.env.example infra/.env
```

Never commit `infra/.env`. Set these variables before you start the stack:

- `INFRA_ENV`: Set to `dev` for HTTP on port 80, or `prod` for HTTPS on port 443.
- `DOMAIN`: Public hostname (for example `research.nibmg.ac.in`).
- `HOST_USER`, `HOST_UID`, `HOST_GID`: Leave `HOST_USER` empty to auto-detect your shell user, or set `HOST_UID` and `HOST_GID` to match the deploy user. `NGINX_UID` and `NGINX_GID` default to these values.
- `RYBBIT_BASE_URL`: Origin only, with no `/analytics` suffix (use `http://127.0.0.1` in local dev, or `https://research.nibmg.ac.in` in prod).
- `RYBBIT_NODE_ENV`: Set to `production` under HTTPS, or `development` when testing over plain HTTP on a LAN IP so session cookies work.
- Secrets: Generate real values with `openssl rand -hex 32` for `RYBBIT_BETTER_AUTH_SECRET`, and strong passwords for `RYBBIT_POSTGRES_PASSWORD`, `RYBBIT_REDIS_PASSWORD`, `RYBBIT_CLICKHOUSE_PASSWORD`, `S3_ACCESS_KEY`, and `S3_SECRET_KEY`.
- MaxMind GeoIP (optional, `--profile geoip`): Set `GEOIPUPDATE_ACCOUNT_ID` and `GEOIPUPDATE_LICENSE_KEY`.

### 3. Run preflight checks

Run the doctor and validation checks before you start any container:

```bash
pixi run infra-doctor
pixi run infra-validate
```

`infra-doctor` prints the detected runtime and the reason for that choice. It also checks free ports, DNS, disk space, sysctls, and SELinux labels. `infra-validate` renders dev, prod, and prod-plus-Podman Compose configs, checks `infra/portals.env` against every Nginx snippet, rejects public `0.0.0.0` binds, and checks for placeholder secrets.

### 4. Start the stack

For local development (HTTP on port 80):

```bash
pixi run infra-up-dev
pixi run infra-status
```

For production (HTTPS on port 443 with Let's Encrypt):

```bash
# 1. Obtain the initial certificate while port 80 is free
sudo apt update && sudo apt install -y certbot
sudo mkdir -p /var/www/certbot
sudo certbot certonly --standalone -d research.nibmg.ac.in

# 2. Install the Certbot deploy hook and copy certs into data/certs/
pixi run infra-cert-setup

# 3. Start the production stack
pixi run infra-up-prod
pixi run infra-status-prod

# 4. Switch Certbot to zero-downtime webroot renewal and test it
sudo certbot certonly --webroot -w /var/www/certbot -d research.nibmg.ac.in --force-renewal
sudo /etc/letsencrypt/renewal-hooks/deploy/sync-nibmg-certs.sh
sudo certbot renew --dry-run
```

## Maintenance

### Shared infrastructure commands

Run these commands from the repository root:

```bash
pixi run infra-up                  # Start using INFRA_ENV from infra/.env
pixi run infra-down-dev            # Stop dev stack
pixi run infra-down-prod           # Stop prod stack
pixi run infra-status              # Show container status and health checks
pixi run infra-status-prod         # Show prod container status and health checks
pixi run infra-sync-portals        # Sync portal snippets and reload nibmg-nginx
pixi run infra-sync-portals --prune # Also remove stale portal snippets
pixi run infra-sync-owner          # Re-sync data/ and portals/*/data ownership
pixi run infra-cert-setup          # Refresh Certbot hook and sync TLS certs
pixi run infra-doctor              # Run host and runtime preflight checks
pixi run infra-validate            # Validate Compose configs, ports, binds, and secrets
pixi run infra-backup              # Back up Postgres, Gatus SQLite, and configs
```

`pixi run infra-backup` writes a timestamped archive directory under `data/backups/`. It dumps Rybbit Postgres, copies Gatus SQLite, and tars configuration files. It skips ClickHouse event data.

### Planned portal maintenance page

Outer Nginx serves `infra/nginx/maintenance/<portal>.html` with HTTP 503 automatically if a portal returns `502`, `503`, or `504`.

To put a portal into maintenance mode without stopping its containers or reloading Nginx:

```bash
# Enable maintenance mode
touch infra/nginx/maintenance/<portal>.flag

# Disable maintenance mode
rm -f infra/nginx/maintenance/<portal>.flag
```

### Persistent data directories

All persistent state lives under `data/` (gitignored):

| Path | Service | Contents |
| :--- | :--- | :--- |
| `data/gatus/` | Gatus | `gatus.db` SQLite history |
| `data/geoip/` | `geoipupdate` to `rybbit-backend` | `GeoLite2-City.mmdb` |
| `data/certs/` | Certbot hook to `nibmg-nginx` | `fullchain.pem`, `privkey.pem` |
| `data/rybbit/postgres/` | Rybbit Postgres | User and site metadata |
| `data/rybbit/redis/` | Rybbit Redis | AOF persistence |
| `data/rybbit/clickhouse/` | Rybbit ClickHouse | Analytics event store |
| `data/nginx/logs/` | `nibmg-nginx` | `access.log`, `error.log` |
| `data/rustfs/` | RustFS | Secondary S3 mirror data |
| `data/backups/` | `infra-backup` | Timestamped backup snapshots |

### Day-to-day portal lifecycle

Manage individual portals from this repository without changing directories. Each command loads the portal's `.env` and applies `docker-compose.podman.yml` automatically on Podman:

```bash
pixi run portal-ls                       # List portals and container state
pixi run portal-up <name>                # Start portal (add --build to rebuild)
pixi run portal-logs <name>              # Follow container logs
pixi run portal-restart <name>           # Restart portal containers
pixi run portal-down <name>              # Stop portal containers
pixi run portal-ps <name>                # Show portal container state
pixi run portal-pull <name>              # Pull updated portal images
pixi run portal-exec <name> <svc> sh     # Open a shell in a portal service
```

For instant code reload in development on any portal that includes a `docker-compose.dev.yml` overlay:

```bash
pixi run portal-up <name> --dev
```

This layers the portal's `docker-compose.dev.yml` so code edits take effect without rebuilding the image. Never pass `--dev` in production.

## Add a new portal

### Option A: Scaffold a new portal

Run `portal-add` with the portal name and a free loopback port:

```bash
pixi run portal-add <name> --port <loopback-port> [--path /<public-path>] [--image <image>]
```

This command performs four actions:

1. Creates `portals/<name>/` from `infra/templates/portal/` (`docker-compose.yml`, `docker-compose.podman.yml`, `.env.example`, `.env`, `docker/nginx/host-nginx-snippet.conf`, and `maintenance/<name>.html`).
2. Registers `<name>=<loopback-port>:/<public-path>` in `infra/portals.env`.
3. Appends a health-check endpoint to `infra/gatus-config.yaml`.
4. Prints the remaining setup steps.

Next, edit `portals/<name>/docker-compose.yml` to replace the placeholder service with your real application, and check `portals/<name>/.env`. Then sync and validate:

```bash
pixi run infra-sync-portals --prune
pixi run infra-validate
pixi run portal-up <name>
pixi run infra-status
```

### Option B: Onboard an existing portal repository

1. Clone the portal repository into `portals/<name>/`.
2. Add `<name>=<loopback-port>:/<public-path>` to `infra/portals.env`.
3. Set `HTTP_PORT=<loopback-port>` in `portals/<name>/.env`.
4. Make sure `portals/<name>/docker/nginx/host-nginx-snippet.conf` exists and proxies to `http://127.0.0.1:<loopback-port>`.
5. Add a Gatus check in `infra/gatus-config.yaml` if needed.
6. Run `pixi run infra-sync-portals && pixi run infra-validate`.

### Option C: Temporary test portals

To test an image on a route right away:

```bash
bash infra/manage.sh portal-temp mytest --port 8097 --image myregistry/mytest:latest --path /mytest
```

This scaffolds the portal with a `.temporary` marker, registers its port, syncs Nginx, adds a Gatus check, and starts the container. `pixi run portal-ls` marks it in the `TEMP` column.

To stop, deregister, and remove a temporary portal:

```bash
bash infra/manage.sh portal-temp-rm mytest --yes
```

`portal-temp-rm` refuses to delete any portal that lacks the `.temporary` marker unless you pass `--force`.

### Option D: Add a port to an existing portal

If an existing portal needs a second backend port (such as a separate API or worker route):

1. Pick an unused loopback port not listed in `infra/portals.env`.
2. Add `<name>-<component>=<port>:/<public-path>` to `infra/portals.env`.
3. Publish `127.0.0.1:<port>:<container-port>` in `portals/<name>/docker-compose.yml` and set the port variable in `portals/<name>/.env`.
4. Add a `location /<public-path>` block proxying to `http://127.0.0.1:<port>` in `portals/<name>/docker/nginx/host-nginx-snippet.conf`.
5. Run `pixi run infra-sync-portals && pixi run infra-validate`, then run `pixi run portal-up <name>`.

### Dual-runtime portal contract

Every portal under `portals/` must follow these seven rules so it runs identically on Docker (dev) and rootless Podman (prod):

1. Bind published ports to `127.0.0.1` only.
2. Run app containers as `${PORTAL_UID:-1000}:${PORTAL_GID:-1000}` matching the host deploy user.
3. Create and `chown` `./data` subdirectories inside a one-shot `*-init` service (`user: "0:0"`), never as root on the host.
4. Include `docker-compose.podman.yml` with `userns_mode: keep-id` on every UID-pinned service.
5. Set `read_only: true`, `cap_drop: [ALL]`, `tmpfs` for writable scratch paths, `mem_limit`, and `pids_limit`.
6. Invoke bind-mounted scripts with `bash script.sh` rather than `./script.sh`, and use `COPY --chmod=755` in Dockerfiles.
7. Label bind-mounted directories with `container_file_t` on SELinux-enforcing hosts (`infra-doctor` prints the `chcon` command if needed).

## Add a new bucket

RustFS stores object buckets under `buckets/` and serves them at `/<bucket-name>/` on the root origin.

1. Open `/rustfs/console/` and sign in with `S3_ACCESS_KEY` and `S3_SECRET_KEY` from `infra/.env`.
2. Create a bucket ending in `-bucket` (for example `oraraksha-bucket`). Never create raw directories under `buckets/` by hand.
3. Upload files in the Console, or sync from the host with `rclone` against `http://127.0.0.1:9000` (path-style).
4. Keep buckets private by default (use presigned URLs for temporary access). For public downloads, set an `s3:GetObject` policy on `arn:aws:s3:::<bucket-name>/*`.

To enforce the `-bucket` convention in the Console, create a scoped IAM user policy in `/rustfs/console/` that limits `s3:CreateBucket` to `arn:aws:s3:::*-bucket`.
