# projectmem - NIBMG_RESEARCH_PORTALS

_Last updated: 2026-12-11_

## Project purpose
Replace this placeholder with a concise description of what this project does, who it serves, and the main technologies or runtime assumptions.

## Recent issues
- [DONE] #0014 Missing trailing blank line in infra/gatus-config.yaml caused unclean EOF appends [infra/gatus-config.yaml] (fixed)
- [DONE] #0013 Rootless Podman NGINX_UID/GID mismatch and missing SELinux chcon preflight / portals/*/data sync-owner coverage [infra/manage.sh] (fixed)
- [DONE] #0012 infra/manage.sh top-level local keyword aborted sync-owner under set -e (caught by shellcheck) [infra/manage.sh] (fixed)
- [DONE] #0011 Rootless Podman with userns_mode: keep-id fails on container start with 'crun: write to /proc/sys/net/ipv4/ping_group_range: Invalid argument' [README.md] (fixed)
- [DONE] #0010 nibmg-nginx default worker_processes auto spawns ~55 workers on high-core-count servers, risking fork failure against pids_limit: 64 during nginx -s reload (spotted via ss -tulnp) [infra/docker-compose.yml] (fixed)
- [DONE] #0009 detect_runtime() in infra/manage.sh misidentified Podman as Docker when real docker CLI was installed alongside docker-compose-v2 or DOCKER_HOST pointed to podman.sock, skipping docker-compose.podman.yml (userns_mode: keep-id) and causing Postgres Permission denied [infra/manage.sh] (fixed)
- [DONE] #0008 Qualys SSL Labs flags TLS 1.2 CBC and CAMELLIA ciphers as WEAK when ssl_ciphers is omitted in Nginx [infra/nginx/main.prod.conf] (fixed)
- [DONE] #0007 curl -I https://research.nibmg.ac.in hangs from inside the server due to NAT hairpinning on institutional firewall [infra/manage.sh] (fixed)
- [DONE] #0006 Rootless nibmg-nginx fails with Permission denied reading root-owned /etc/letsencrypt/live certs and binding ports 80/443 [infra/nginx/main.prod.conf] (fixed)
- [DONE] #0005 Rootless Podman containers with user: HOST_UID:HOST_GID (postgres, redis, clickhouse, gatus, geoipupdate) fail with Permission denied on data/ bind mounts [infra/docker-compose.yml] (fixed)
- ...and 4 older fixed issues not shown (`pjm search`, or `get_issue(issue_id)` via MCP)

## Decisions
- ...9 earlier decisions not shown (`pjm search`, or `search_events(query)` via MCP)
- Renamed shared infra bridge network from infra_net to explicit nibmg-infra-network (name: nibmg-infra-network) in infra/docker-compose.yml and infra/manage.sh for clear host-level identification, and documented Rootless Podman (with podman-docker + docker-compose-v2 + podman.socket) as the... [infra/docker-compose.yml]
- NC-SPARK deployment uses an independent repo-root Compose stack at /nc-spark behind portals.nibmg.ac.in; Anubis binds 127.0.0.1:8003, with isolated internal Nginx, Redis and local ClickHouse cache while remote scores ClickHouse remains external. Portal setup assets are versioned at the nc-spark...
- Added top-level buckets/ directory (gitignored via buckets/* + !buckets/.gitkeep) for read-only static resource distribution via nibmg-nginx (/oraraksha-s3/ from infra/nginx/buckets.d/oraraksha-s3.conf) plus pinned MinIO S3 mirror (127.0.0.1:9000/9001, data/minio/) and...
- Replaced MinIO with pinned Apache-2.0 RustFS (rustfs/rustfs:1.0.7) for the secondary S3 mirror on 127.0.0.1:9000-9001 (data/rustfs/) and switched bucket-mirror to pinned amazon/aws-cli:2.27.20 because MinIO removed public minio/minio community images and quay.io/minio/aistor/minio requires a...
- infra/portals.env is the single source of truth for loopback ports and public paths; validate cross-checks every nginx snippet against it, rejects non-loopback binds and placeholder secrets in prod, checks data-ownership drift, and renders prod+podman-overlay compose unconditionally.... [infra/portals.env]
- Added portal and bucket scaffolding plus per-portal lifecycle commands via pixi/manage.sh: portal-add (from infra/templates/portal/), portal-temp / portal-temp-rm (.temporary marker, TEMP column in portal-ls, refuses non-temp without --force), bucket-add (_bucket.conf.template, NUL-safe... [infra/manage.sh]
- Added infra-doctor (prints detected runtime and reason: forced, DOCKER_HOST, podman-docker shim, no docker daemon, podman system service; checks free ports, DNS, disk, sysctls, SELinux with chcon remedy) and infra-backup (Postgres dump, Gatus SQLite, configs tar; ClickHouse intentionally... [infra/manage.sh]
- Hardened outer and portal Nginx configs: shared per-IP limit_req/limit_conn zones (30 r/min, 20 conns) on portal/shared snippets and oraraksha-s3, strict CSP + X-Frame-Options on static pages, dropped unused portals_cache zone, added infra/logrotate/nibmg-portals. Outer Nginx adds 444 default... [infra/nginx/main.prod.conf]
- Standardized loopback port series: 3000-series for shared infra tools (rybbit-client=3010, rybbit-api=3011, gatus=3090), 8000-series for research portals (dbgenvoc=8000, fibroscape=8002, insacog-datahub=8003, oraraksha-api=8088, oraraksha=8089), and 9000-series for buckets/S3 (rustfs=9000/9001).... [infra/portals.env]
- Ordered sequential port series in infra/portals.env, Nginx snippets, and compose: 3000-series for infra (rybbit-client=3000, rybbit-api=3001, gatus=3002), 8000-series for portals (dbgenvoc=8000, fibroscape=8001, insacog-datahub=8002, oraraksha=8003, oraraksha-api=8004, nc-spark=8005)... [infra/portals.env]
- Exposed RustFS publicly via nibmg-nginx subpath snippet infra/nginx/portals.d/rustfs.conf: /s3/ -> 127.0.0.1:9000 (strips /s3/ prefix; SigV4-signed S3 clients require a root-origin subdomain) and /rustfs/console/ -> 127.0.0.1:9001. Registered rustfs-s3 and rustfs-console in infra/portals.env and... [infra/nginx/portals.d/rustfs.conf]
- Switched RustFS data mount from data/rustfs/ to buckets/ (../buckets:/data) in infra/docker-compose.yml and removed static nginx bucket serving (buckets.d/ and ../buckets:/var/www/buckets:ro) so all buckets are served via RustFS (and rclone). [infra/docker-compose.yml]
- Routed unmatched root paths (location /) directly to RustFS S3 API (127.0.0.1:9000) in main.dev.conf and main.prod.conf so RustFS Console (/<bucket>/..., ?tagging=, ?retention=, ?legal-hold=, presigned URLs) and SigV4 S3 clients (rclone) work on the main domain without needing a subdomain.... [infra/nginx/main.dev.conf]
- Removed /s3/ subpath route and static /oraraksha-s3/ bucket artifacts (oraraksha-s3.conf, manage.sh status checks, landing pills, portals.env rustfs-s3). RustFS S3 buckets are served directly on unmatched root paths (/<bucket>/...) via main.dev.conf/main.prod.conf. [infra/nginx/portals.d/rustfs.conf]
- Naming convention for root-origin routing: portals use lowercase bare routes without -bucket (never analytics, status, rustfs, iceberg, privacy); RustFS buckets always end in -bucket (e.g. oraraksha-bucket) and can be enforced via scoped IAM policies limiting s3:CreateBucket to... [README.md]

## Notes
- NC-SPARK database.sqlite3 has hg_tilesets rows with absolute paths from its older checkout under Noncoding_Project_Work/NC_SPARK; deployment preparation seeds only static hg_tilesets records, rewrites paths to /app/database/tilesets, and excludes user/session/upload data.
- New feature: feat(nginx): serve /privacy page and sync oraraksha + clickhouse low-memory infra updates [infra/nginx/landing/index.html]
- New feature: feat(nginx): serve /privacy page and sync oraraksha + clickhouse low-memory infra updates [infra/nginx/landing/index.html]
- README.md rewritten: containerized nibmg-nginx is the only deployment path (top-level nginx/ removed), port table generated from infra/portals.env, portal-add fast path + 7-point dual-runtime contract, runtime matrix & podman-docker shim guidance, day-to-day portal commands, and dev-reload section. [README.md]
- Rewrote README.md in STE80 style covering initial setup, maintenance, adding portals/ports/buckets, and full public & internal port tables (ste_check.py: 0 findings). [README.md]
- Aligned individual portal .env, .env.example, and compose ports (dbgenvoc_v1=8000, fibroscape=8001, insacog-datahub=8002, oraraksha=8003/8004, nc-spark=8005) and synced infra/.env and portals/dbgenvoc_v1/.env keys with their .env.example templates (manage.sh validate exited 0). [infra/.env.example]
- Updated infra/nginx/landing/index.html (/) to link all portals (dbGENVOC, FibroScape, INSACOG DataHub, OraRaksha, NC-SPARK), buckets/storage (/oraraksha-s3/, /rustfs/console/, /s3/), and infrastructure tools (/status/, /analytics). [infra/nginx/landing/index.html]
- Raised shared Nginx perip limit_req_zone from 30r/m to 20r/s in infra/nginx/nginx.conf because 30r/m (0.5 r/s) caused 503s on SPA chunk bursts (/analytics, /rustfs/console/, /status/). Also created missing ClickHouse 'analytics' database so nibmg-rybbit-backend starts cleanly. [infra/nginx/nginx.conf]
- Fixed RustFS Console errors behind nibmg-nginx: added map $http_upgrade $connection_upgrade in infra/nginx/nginx.conf (fixes 426 Upgrade Required on POST /rustfs/admin/v4/*), raised /rustfs/ burst=200 and connperip=60 (fixes 503 on Next.js RSC/chunk prefetches), and routed S3 requests on /... [infra/nginx/portals.d/rustfs.conf]
- Added /iceberg/ route in rustfs.conf and fallback location / in main.dev.conf/main.prod.conf forwarding AWS4-HMAC-SHA256-signed S3 bucket requests (e.g. /<bucket>/) to 127.0.0.1:9000 while returning 404 for unknown paths. [infra/nginx/main.dev.conf]

## Key files
- `infra/manage.sh`
- `infra/docker-compose.yml`
- `README.md`
- `manage.sh`
- `infra/nginx/main.prod.conf`
- `infra/portals.env`
- `infra/nginx/main.conf`
- `infra/gatus-config.yaml`
- `infra/nginx/main.dev.conf`
- `infra/.env.example`
- `infra/.env`
- `CLAUDE.md`
- `infra/nginx/nginx.conf`
- `infra/nginx/landing/index.html`
- `infra/nginx/portals.d/rustfs.conf`
- `main.dev.conf/main.prod.conf`
- `nginx/main.conf`
- `nginx/portals.d/dbgenvoc.conf`
- `portals/dbgenvoc_v1/.env`
- `Next.js`

## Open questions
- None logged yet.
