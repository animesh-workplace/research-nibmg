# projectmem - NIBMG_RESEARCH_PORTALS

_Last updated: 2026-12-09_

## Project purpose
Replace this placeholder with a concise description of what this project does, who it serves, and the main technologies or runtime assumptions.

## Recent issues
- [DONE] #0011 Rootless Podman with userns_mode: keep-id fails on container start with 'crun: write to /proc/sys/net/ipv4/ping_group_range: Invalid argument' [README.md] (fixed)
- [DONE] #0010 nibmg-nginx default worker_processes auto spawns ~55 workers on high-core-count servers, risking fork failure against pids_limit: 64 during nginx -s reload (spotted via ss -tulnp) [infra/docker-compose.yml] (fixed)
- [DONE] #0009 detect_runtime() in infra/manage.sh misidentified Podman as Docker when real docker CLI was installed alongside docker-compose-v2 or DOCKER_HOST pointed to podman.sock, skipping docker-compose.podman.yml (userns_mode: keep-id) and causing Postgres Permission denied [infra/manage.sh] (fixed)
- [DONE] #0008 Qualys SSL Labs flags TLS 1.2 CBC and CAMELLIA ciphers as WEAK when ssl_ciphers is omitted in Nginx [infra/nginx/main.prod.conf] (fixed)
- [DONE] #0007 curl -I https://research.nibmg.ac.in hangs from inside the server due to NAT hairpinning on institutional firewall [infra/manage.sh] (fixed)
- [DONE] #0006 Rootless nibmg-nginx fails with Permission denied reading root-owned /etc/letsencrypt/live certs and binding ports 80/443 [infra/nginx/main.prod.conf] (fixed)
- [DONE] #0005 Rootless Podman containers with user: HOST_UID:HOST_GID (postgres, redis, clickhouse, gatus, geoipupdate) fail with Permission denied on data/ bind mounts [infra/docker-compose.yml] (fixed)
- [DONE] #0004 Legacy python docker-compose v1 fails with FileNotFoundError on Podman and podman-compose 1.0.6 fails on relative --env-file, service_healthy, and leaves unlabeled infra_infra_net [infra/manage.sh] (fixed)
- [DONE] #0003 infra/manage.sh fails with 'docker: command not found' on Podman servers where docker is only a bash alias [infra/manage.sh] (fixed)
- [DONE] #0002 rybbit-backend fails ClickHouse auth as 'default' user when CLICKHOUSE_USER is set to 'rybbit' [infra/docker-compose.yml] (fixed)
- ...and 1 older fixed issue not shown (`pjm search`, or `get_issue(issue_id)` via MCP)

## Decisions
- Single host Nginx reverse proxy (nginx/main.conf + portals.d/*.conf) routes all portals; all upstream services bind strictly to 127.0.0.1 only. Port registry: dbgenvoc=8001 (/dbgenvoc), insacog-datahub=3002/8002 (/insacog-datahub, /insacog-datahub/api), rybbit=3010/8010 (/rybbit, /rybbit/api)... [nginx/main.conf]
- Independent portal repos under portals/ are gitignored (portals/* with !portals/.gitkeep); each portal manages its own Git repo and docker-compose.yml while this ops repo manages host Nginx, maintenance pages, and shared infra/. [.gitignore]
- Shared infra/docker-compose.yml pins all container image tags (no :latest), enforces mem_limit and pids_limit on every service, keeps Rybbit Postgres/ClickHouse internal-only, and shares GeoLite2-City.mmdb from geoipupdate to rybbit-backend via a read-only named volume. [infra/docker-compose.yml]
- dbGENVOC host Nginx snippet supports both automatic 502/503/504 outage fallback and zero-reload planned maintenance via /var/www/maintenance/dbgenvoc.flag, serving /var/www/maintenance/dbgenvoc.html with HTTP 503, Retry-After: 300, and Cache-Control: no-store. [nginx/portals.d/dbgenvoc.conf]
- All persistent data for infra services and host Nginx is stored locally under gitignored data/ (data/gatus, data/geoip, data/rybbit/{postgres,redis,clickhouse}, data/nginx/{logs,cache}) via host bind mounts so state survives container restarts and recreates. [infra/docker-compose.yml]
- All data-writing infra containers (gatus, geoipupdate, rybbit-postgres, rybbit-redis, rybbit-clickhouse) run as HOST_UID:HOST_GID (default 1000:1000) so all local data/ files stay owned by the host user. Postgres mounts /etc/passwd:ro and ClickHouse mounts data/rybbit/clickhouse-logs. [infra/docker-compose.yml]
- Added outer Nginx container (nibmg-nginx, network_mode: host, 127.0.0.1:8088) mounting infra/nginx/portals.d:ro and infra/nginx/maintenance:ro, plus pixi run infra-sync-portals [--prune] to collect portal snippets/maintenance pages as regular 0644 files, run nginx -t inside nibmg-nginx, and... [infra/manage.sh]
- Outer nibmg-nginx container now listens publicly on port 80 (IPv4 + IPv6) as the primary reverse proxy (host nginx stopped); dedicated Rybbit root-origin block remains on 127.0.0.1:8089. [infra/nginx/main.conf]
- Rybbit is served under /analytics on port 80 via a custom nibmg-rybbit-client:v2.9.2-analytics build (Next.js basePath=/analytics, NEXT_PUBLIC_BACKEND_URL=/analytics, Better Auth basePath=/analytics/api/auth) and origin-only RYBBIT_BASE_URL on rybbit-backend; temporary 127.0.0.1:8089 block removed. [infra/rybbit-client/Dockerfile]
- Split infra Compose and outer Nginx into dev (infra/docker-compose.dev.yml + main.dev.conf, HTTP-only) and prod (infra/docker-compose.prod.yml + main.prod.conf, HTTPS + ACME webroot + HSTS) overlays plus automatic rootless Podman overlay (infra/docker-compose.podman.yml), driven by... [infra/manage.sh]
- Renamed shared infra bridge network from infra_net to explicit nibmg-infra-network (name: nibmg-infra-network) in infra/docker-compose.yml and infra/manage.sh for clear host-level identification, and documented Rootless Podman (with podman-docker + docker-compose-v2 + podman.socket) as the... [infra/docker-compose.yml]
- NC-SPARK deployment uses an independent repo-root Compose stack at /nc-spark behind portals.nibmg.ac.in; Anubis binds 127.0.0.1:8003, with isolated internal Nginx, Redis and local ClickHouse cache while remote scores ClickHouse remains external. Portal setup assets are versioned at the nc-spark...
- Added top-level buckets/ directory (gitignored via buckets/* + !buckets/.gitkeep) for read-only static resource distribution via nibmg-nginx (/oraraksha-s3/ from infra/nginx/buckets.d/oraraksha-s3.conf) plus pinned MinIO S3 mirror (127.0.0.1:9000/9001, data/minio/) and...
- Replaced MinIO with pinned Apache-2.0 RustFS (rustfs/rustfs:1.0.7) for the secondary S3 mirror on 127.0.0.1:9000-9001 (data/rustfs/) and switched bucket-mirror to pinned amazon/aws-cli:2.27.20 because MinIO removed public minio/minio community images and quay.io/minio/aistor/minio requires a...

## Notes
- portals/dbgenvoc_v1 is an existing independent portal repo; do not modify its internal app code or .env automatically. Set HTTP_PORT=8001 in portals/dbgenvoc_v1/.env to match nginx/portals.d/dbgenvoc.conf. [README.md]
- Initial scaffold validated: docker compose --env-file infra/.env.example -f infra/docker-compose.yml config --quiet and nginx -t both pass cleanly. Live containers are untouched. [infra/docker-compose.yml]
- infra/.env is gitignored and not committed; only infra/.env.example is tracked with placeholder secrets. [infra/.env.example]
- Rybbit v2.9.2 ships with a built-in GeoIP database (ASN + City) and also supports MaxMind GeoLite2-City.mmdb auto-updates via once MaxMind credentials are added to infra/.env. [infra/docker-compose.yml]
- Prebuilt Rybbit v2.9.2 requires a root-origin server block (no /rybbit subpath) routing /api/ to 127.0.0.1:8010 and / to 127.0.0.1:3010; wired on 127.0.0.1:8089 in infra/nginx/main.conf for local access (use a subdomain like analytics.nibmg.ac.in in production). [infra/nginx/main.conf]
- RYBBIT_BASE_URL must match the browser access origin (e.g. http://10.10.6.80 or https://portals.nibmg.ac.in). Set RYBBIT_NODE_ENV=development when accessing over plain HTTP LAN IP so Better Auth omits Secure on session cookies (use production under HTTPS). Nginx forwards root public/ asset paths... [infra/nginx/portals.d/rybbit.conf]
- Workflow rule: after any change in this repository, always run projectmem to record why the change was made and what triggered it, then re-export CLAUDE.md. [AGENTS.md]
- NC-SPARK database.sqlite3 has hg_tilesets rows with absolute paths from its older checkout under Noncoding_Project_Work/NC_SPARK; deployment preparation seeds only static hg_tilesets records, rewrites paths to /app/database/tilesets, and excludes user/session/upload data.
- New feature: feat(nginx): serve /privacy page and sync oraraksha + clickhouse low-memory infra updates [infra/nginx/landing/index.html]
- New feature: feat(nginx): serve /privacy page and sync oraraksha + clickhouse low-memory infra updates [infra/nginx/landing/index.html]

## Key files
- `infra/manage.sh`
- `infra/docker-compose.yml`
- `infra/nginx/main.prod.conf`
- `README.md`
- `infra/nginx/main.conf`
- `CLAUDE.md`
- `nginx/main.conf`
- `nginx/portals.d/dbgenvoc.conf`
- `infra/.env.example`
- `infra/.env`
- `infra/docker-compose.podman.yml`
- `infra/clickhouse/low-memory.xml`
- `infra/gatus-config.yaml`
- `infra/nginx/maintenance/oraraksha.html`
- `infra/nginx/portals.d/oraraksha.conf`
- `infra/nginx/landing/index.html`
- `infra/nginx/main.dev.conf`
- `docker-compose.yml`
- `portals/.gitkeep`
- `/var/www/maintenance/dbgenvoc.html`

## Open questions
- None logged yet.
