# NIBMG Research Portals — Server Operations

Host-level reverse proxy, shared monitoring, analytics, GeoIP, and maintenance configuration for hosting multiple independent NIBMG research portals behind a single Nginx instance.

Each portal lives in its own Git repository under `portals/` (gitignored here) and manages its own `docker-compose.yml`.

## Port Registry

All services **must bind to `127.0.0.1` only** (never `0.0.0.0`). Only the host Nginx reverse proxy listens on public interfaces (ports 80/443).

All services **must bind to `127.0.0.1` only** (never `0.0.0.0`). Only the outer Nginx
container (`nibmg-nginx`, `network_mode: host`) listens on public interfaces (ports 80/443).

This table is generated from **`infra/portals.env`** — the single source of truth.
`pixi run infra-validate` fails if any Nginx snippet drifts from it. To change a port,
edit `infra/portals.env` and the portal's own `.env`, then `pixi run infra-sync-portals`.

| Service / Portal | Public Path | Local Bind Address | Component |
| :--- | :--- | :--- | :--- |
| **dbGENVOC** | `/dbgenvoc` | `127.0.0.1:8000` | Web + API stack |
| **INSACOG DataHub** | `/insacog` | `127.0.0.1:8003` | Web + API stack |
| **Fibroscape** | `/fibroscape` | `127.0.0.1:8002` | Web + API stack |
| **OraRaksha** | `/oraraksha` | `127.0.0.1:8089` | Web + API stack |
| **OraRaksha** | `/oraraksha/api` | `127.0.0.1:8088` | API |
| **Rybbit** | `/analytics` | `127.0.0.1:3010` | Analytics UI |
| **Rybbit** | `/analytics/api` | `127.0.0.1:8010` | Analytics API |
| **Gatus** | `/status` | `127.0.0.1:8090` | Status dashboard |

## 1. Outer Nginx (container, not host)

The outer Nginx runs as the `nibmg-nginx` container (`network_mode: host`) from the
`infra/` compose stack — there is **no host Nginx to configure**. Portal snippets and
maintenance pages are synced from `infra/nginx/` and reloaded automatically:

```bash
pixi run infra-sync-portals          # render + validate + reload portal snippets
```

TLS terminates in `nibmg-nginx` (see Section 3, Production): `infra/nginx/main.prod.conf`
is mounted as its config, certificates are synced into `data/certs/` by
`pixi run infra-cert-setup`.

> The old host-Nginx install path (copying `nginx/*.conf` to `/etc/nginx/sites-available/`)
> was removed: the top-level `nginx/` tree had drifted from `infra/nginx/` (different
> dbGENVOC ports), which is exactly the kind of drift `pixi run infra-validate` now catches.

### Portal Port Alignment

Every portal's loopback port lives in **`infra/portals.env`** (see the registry above).
For dbGENVOC, set `HTTP_PORT=8000` in `portals/dbgenvoc_v1/.env` so its published port
matches the `127.0.0.1:8000` upstream in `infra/nginx/portals.d/dbgenvoc.conf`.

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

### Runtime detection: Docker and Podman both work, everywhere

Every `manage.sh` command (`infra-*`, `portal-*`, `validate`, `doctor`, `backup`)
auto-detects the runtime and works identically on either. Detection order:

1. `CONTAINER_RUNTIME=docker|podman` in `infra/.env` — **set this to force one**.
2. `DOCKER_HOST` pointing at a podman socket.
3. A `docker` CLI that is actually the **podman-docker alias shim**
   (`apt install podman-docker` provides it) — detected via `docker --version`.
4. A `docker` CLI with no `/var/run/docker.sock` daemon while `podman` exists.
5. A Docker daemon that is really `podman system service`.
6. Otherwise: real Docker, or podman alone.

`pixi run infra-doctor` prints the chosen runtime and the reason it was chosen.
`pixi run infra-validate` renders the **prod + podman overlay** compose combo
unconditionally — on a Docker-only dev machine too — so a compose file that
would break on the production Podman host fails validation locally.

Practical pairing per environment:

| Environment | Runtime install | Notes |
|---|---|---|
| Dev laptop/server | Docker Engine + `docker-compose-v2` | everything works as-is |
| Dev without Docker | `podman` + `podman-docker` + `docker-compose-v2` | enable `podman.socket` |
| Prod | rootless Podman (see below) | same commands, same compose files |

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

## 4. Adding a New Portal

The fast path:

```bash
pixi run portal-add <name> --port <loopback-port> [--path /<public-path>] [--image <image>]
```

This creates `portals/<name>/` from `infra/templates/portal/` (compose file with a
UID-pinned, read-only service + a one-shot init container; a rootless-Podman overlay;
a host-Nginx snippet; a maintenance page), registers the port in `infra/portals.env`,
and adds a Gatus endpoint. Replace the TODO service definition with the real one, then:

```bash
pixi run infra-sync-portals --prune && pixi run infra-validate && pixi run infra-status
```

If the portal repo already exists, clone it into `portals/<name>/`, set `HTTP_PORT` in
its `.env`, and give it a `docker/nginx/host-nginx-snippet.conf` — `infra-sync-portals`
renders and installs the snippet for you.

### The dual-runtime contract (Docker for dev, rootless Podman for prod)

Every portal must satisfy both runtimes with one set of compose files. The failure mode
this prevents: something works on Docker, then fails on the production Podman host with
`Permission denied`.

1. **Bind only to `127.0.0.1`.** Never publish on `0.0.0.0`; only `nibmg-nginx` is public.
2. **One UID.** Run with `user: "${PORTAL_UID:-1000}:${PORTAL_GID:-1000}"` from the
   portal `.env`, matching the deploy user. `infra/manage.sh` defaults `NGINX_UID`/
   `NGINX_GID` to `HOST_UID`/`HOST_GID` and hard-fails on rootless Podman if they
   diverge — under `userns_mode: keep-id` the container runs *as* the deploy user, so a
   mismatch makes the init container's `chown` fail in prod while working in dev.
3. **Init container for data dirs.** A one-shot `*-init` service (`user: "0:0"`) creates
   and chowns `./data` subdirectories. Never pre-create them as root on the host.
4. **Podman overlay.** Every UID-pinned service gets `userns_mode: keep-id` in the
   portal's `docker-compose.podman.yml` (`manage.sh` layers it automatically on Podman).
5. **Read-only rootfs.** `read_only: true`, `cap_drop: ALL` (plus only the caps really
   needed), `tmpfs` for scratch paths, `mem_limit`/`pids_limit` set.
6. **Executable bits.** Never invoke a bind-mounted script as `./script.sh` — the exec
   bit is lost by zips, Windows checkouts and some restores; call `bash script.sh`
   (manage.sh and all pixi tasks do this). In Dockerfiles use `COPY --chmod=755`
   instead of a separate `RUN chmod` (identical on both runtimes). Contributors on
   Windows/macOS: `git update-index --chmod=+x scripts/foo.sh` before committing.
7. **SELinux.** On an enforcing prod host, bind mounts need `container_file_t` labels —
   `manage.sh` preflights this and prints the exact `chcon` remedy.

### Managing a portal day to day

All portal lifecycle commands run from this repo, against the portal's own
compose project (its `.env` and rootless-Podman overlay are applied
automatically):

```bash
pixi run portal-ls                       # list portals + container state
pixi run portal-up dbgenvoc              # start (add --build to rebuild a Dockerfile image)
pixi run portal-logs dbgenvoc            # follow logs
pixi run portal-restart dbgenvoc
pixi run portal-down dbgenvoc
pixi run portal-ps dbgenvoc              # container state
pixi run portal-pull dbgenvoc            # pull newer images
pixi run portal-exec dbgenvoc app sh     # shell into a service

### Instant code reload in development (no image rebuild)

dbGENVOC's production image freezes the PHP opcache
(`opcache.validate_timestamps=0`) and bakes the code in — correct for prod,
but it makes every code edit look like it needs a full rebuild. It doesn't:
the base compose file already bind-mounts `./app` read-only into the
container. The only blocker was the frozen opcache, so the dev overlay
re-enables per-request revalidation:

```bash
pixi run portal-up dbgenvoc_v1 --dev     # layers docker-compose.dev.yml
# edit portals/dbgenvoc_v1/app/**  ->  reload the browser, change is live
```

The overlay mounts `docker/php-dev.ini` as a last-wins conf.d override
(`validate_timestamps=1`, `revalidate_freq=0`, `display_errors=On`).
Never use `--dev` in production: it displays errors to visitors. Rebuild the
image only for Dockerfile, extension, or dependency changes
(`pixi run portal-up dbgenvoc_v1 --build`).
```

Shared infrastructure (outer Nginx, Rybbit, Gatus, RustFS) keeps using the
`infra-*` tasks from Section 3.

### Temporary portals: test an app on a pre-declared route

Spin up a throwaway portal that is instantly live on a route you name in
advance (e.g. try a future data-hub build under `/insacog-datahub-dev/`):

```bash
pixi run portal-temp mytest --port 8097 --image myregistry/mytest:latest --path /mytest
# route is reserved and served immediately: snippet synced, port registered,
# Gatus checks the route root. Iterate by pushing new images and
# pixi run portal-restart mytest.
pixi run portal-temp-rm mytest --yes      # stop, deregister, delete
```

Temp portals use the full dual-runtime scaffold (loopback-only bind, UID
pinning, read-only rootfs, podman overlay) — a test portal cannot weaken the
contract. `portal-ls` flags them in the TEMP column. `portal-temp-rm` refuses
to touch a portal without the `.temporary` marker unless you pass `--force`.
