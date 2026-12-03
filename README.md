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
| **Rybbit** | `/rybbit` | `127.0.0.1:3010` | Analytics UI |
| **Rybbit** | `/rybbit/api` | `127.0.0.1:8010` | Analytics API |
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

The `infra/` stack runs Gatus (`/status`), Rybbit (`/rybbit`, backed by internal Postgres, Redis, and ClickHouse), and an optional MaxMind `geoipupdate` service (`--profile geoip`) that refreshes `GeoLite2-City.mmdb` into a shared volume mounted read-only by Rybbit.

```bash
cp infra/.env.example infra/.env
# Edit infra/.env and set real passwords and RYBBIT_BETTER_AUTH_SECRET
docker compose --env-file infra/.env -f infra/docker-compose.yml up -d
```

Validate the Compose configuration before applying changes:

```bash
docker compose --env-file infra/.env.example -f infra/docker-compose.yml config --quiet
```

### GeoLite2-City.mmdb Setup (MaxMind)

MaxMind requires a free account and license key to download `GeoLite2-City.mmdb`:

1. Create a free GeoLite2 account at https://www.maxmind.com/en/geolite2/signup.
2. In the MaxMind portal, go to **Manage License Keys** → **Generate new license key**, and note your **Account ID** and **License Key**.
3. Put both values into `infra/.env`:
   ```dotenv
   GEOIPUPDATE_ACCOUNT_ID=<your-account-id>
   GEOIPUPDATE_LICENSE_KEY=<your-license-key>
   ```
4. Start the `geoipupdate` container (auto-downloads and refreshes every 72h into the shared `geoip_data` volume):
   ```bash
   docker compose --env-file infra/.env -f infra/docker-compose.yml --profile geoip up -d
   docker compose -f infra/docker-compose.yml restart rybbit-backend
   ```

Alternatively, if you already downloaded `GeoLite2-City.mmdb` manually from the MaxMind web portal, copy it directly into the `geoip_data` Docker volume:

```bash
docker run --rm -v infra_geoip_data:/usr/share/GeoIP -v "$PWD:/src:ro" alpine:3.21 cp /src/GeoLite2-City.mmdb /usr/share/GeoIP/GeoLite2-City.mmdb
docker compose -f infra/docker-compose.yml restart rybbit-backend
```

## 4. Adding a New Portal (4-Step Checklist)

1. **Reserve a loopback port**: Pick the next unused `127.0.0.1:<port>` and record it in the Port Registry table above.
2. **Clone & configure the portal**: Clone the portal's Git repo into `portals/<portal-name>/` and bind its published port(s) strictly to `127.0.0.1:<port>`.
3. **Add an Nginx snippet**: Create `nginx/portals.d/<portal-name>.conf` (and optionally a maintenance HTML page in `nginx/maintenance/`), copy it to `/etc/nginx/portals.d/`, and run `sudo nginx -t && sudo systemctl reload nginx`.
4. **Add a Gatus health check**: Add an endpoint entry in `infra/gatus-config.yaml` and restart Gatus (`docker compose -f infra/docker-compose.yml restart gatus`).
