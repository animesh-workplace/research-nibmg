# AGENTS.md

<!-- >>> projectmem bridge >>> -->
## projectmem (MANDATORY)

This project uses projectmem for persistent memory + workflow rules.

This project is registered with projectmem as **nibmg-research-portals**.
Pass `project="nibmg-research-portals"` on any projectmem tool call.

SESSION START — call `start_session()` once, BEFORE answering ANY
question about this project. It returns the project's mandatory
workflow rules, the memory summary and the current plan in one
response. Do NOT answer from conversation history or by re-reading
package.json / README / source files. Call `get_project_map()` only
when the file layout matters.

BEFORE modifying ANY file:
  - Call `precheck_file(file_path)` — check failure history first.

DURING work — use MCP write tools, NEVER edit `.projectmem/`
files directly via filesystem write:
  - On a bug discovery → `log_issue(summary, location)`.
  - After each fix attempt → `record_attempt(summary, outcome, issue_id)`.
  - After confirmation → `record_fix(summary, issue_id)`.
    Pass the id `log_issue` returned: while several issues are open,
    both calls are refused without it.
  - On a design choice → `add_decision(summary)`.
  - On a gotcha / setup detail → `add_note(summary)`.
  - When a new decision REPLACES an older one → pass
    `supersedes="<old event id>"` to `add_decision`. The log stays
    append-only; the old decision is tagged retired and drops out of
    summary.md, so the summary never shows two answers to the same
    question. add_decision replies with each decision's id;
    search_events(query) finds older ones.

Editing `.projectmem/summary.md` or `.projectmem/PROJECT_MAP.md`
directly bypasses event logging and breaks audit replay. The
summary file regenerates from `events.jsonl` automatically — write
via the MCP tools and the summary will follow.

Do not re-scan source files when MCP tools can give you the same
answer for a fraction of the tokens a re-scan costs. This is not optional.
<!-- <<< projectmem bridge <<< -->

## Project Overview

This repository (`NIBMG_RESEARCH_PORTALS`) is the **host-level server operations** repo for hosting multiple independent NIBMG research portals behind a single host Nginx reverse proxy, with shared monitoring (Gatus), analytics (Rybbit), GeoIP updates (MaxMind `geoipupdate`), and static maintenance fallback pages.

**Scope boundary:** This repo manages host Nginx, maintenance pages, and `infra/` only. Individual portal applications live in `portals/<name>/` as **independent Git repositories** (gitignored here via `portals/*` with `!portals/.gitkeep`).

## Repository Layout

| Path | Purpose | Tracked in Git? |
| :--- | :--- | :--- |
| `nginx/main.conf` | Main host Nginx `server` block (HTTP + commented HTTPS/HSTS) with `include portals.d/*.conf;` | Yes |
| `nginx/portals.d/*.conf` | Per-portal reverse-proxy routing snippets (`dbgenvoc`, `insacog-datahub`, `rybbit`, `gatus`) | Yes |
| `nginx/maintenance/` | Self-contained static HTTP 503 maintenance pages (e.g., `dbgenvoc.html`) | Yes |
| `infra/docker-compose.yml` | Shared infra stack: Gatus, Rybbit (client + backend + internal Postgres/ClickHouse), MaxMind `geoipupdate` | Yes |
| `infra/gatus-config.yaml` | Gatus health checks for live portals + templates for upcoming portals | Yes |
| `infra/.env.example` | Placeholder environment variables for `infra/` (never commit real secrets) | Yes |
| `infra/.env` | Production secrets for `infra/` | **No (gitignored)** |
| `buckets/*` | Static read-only object-storage buckets mounted `:ro` into `nibmg-nginx` (e.g., `buckets/oraraksha/` -> `/oraraksha-s3/`) | **No (gitignored)** |
| `portals/*` | Independent portal app repositories (each has its own Git repo & `docker-compose.yml`) | **No (gitignored)** |
| `.projectmem/` | Persistent project memory (`events.jsonl`, `summary.md`, `plan.md`, `PROJECT_MAP.md`) | Yes (except `watch.pid`/`watch.log`) |

## Port Registry (`127.0.0.1` ONLY)

Never publish any container port on `0.0.0.0`. Only host Nginx listens publicly (80/443).

| Portal / Service | Public Path | Loopback Upstream | Notes |
| :--- | :--- | :--- | :--- |
| `dbgenvoc` | `/dbgenvoc` | `127.0.0.1:8001` | Set `HTTP_PORT=8001` in `portals/dbgenvoc_v1/.env`; has 502/503/504 + `.flag` maintenance fallback |
| `insacog-datahub` | `/insacog-datahub`, `/insacog-datahub/api` | `127.0.0.1:3002` (web), `127.0.0.1:8002` (API) | Upcoming portal |
| `rybbit` | `/analytics`, `/analytics/api` | `127.0.0.1:3010` (UI), `127.0.0.1:8010` (API) | Subpath `/analytics` (custom client build); Postgres, Redis & ClickHouse internal-only |
| `gatus` | `/status` | `127.0.0.1:8090` | Uses `host.docker.internal` to probe host Nginx |
| `oraraksha-s3` | `/oraraksha-s3/` | Static (`buckets/oraraksha/`) | Read-only static bucket served directly by `nibmg-nginx` (HTTP range reads enabled, `gzip off`) |
| `rustfs` | Localhost / dedicated subdomain only | `127.0.0.1:9000` (S3 API), `127.0.0.1:9001` (Console) | Secondary read-only S3 mirror (`rustfs/rustfs:1.0.7`) populated via `pixi run bucket-mirror`; never reverse-proxied under a sub-path |

## Guardrails for Agents

1. **Do not modify `portals/*` repos** (code or `.env`) from this workspace unless explicitly asked — each portal is an independent Git repo.
2. **Do not start, stop, or restart live Docker containers** unless the user explicitly asks.
3. **Never create `infra/.env` with real secrets**; update `infra/.env.example` instead.
4. **Always pin Docker image tags** (no `:latest`) and include `mem_limit` and `pids_limit` on every service in `infra/docker-compose.yml`.
5. **Always preserve `127.0.0.1:` bindings** for every published port.
6. **Keep `projectmem` updated**: record architectural decisions (`projectmem decision`), gotchas (`projectmem note`), and upcoming portal ideas (`.projectmem/plan.md` or `projectmem plan "..."`). Re-run `projectmem export --claude-md` after major decisions.

## Validation Commands

```bash
# Validate shared infra Compose file (no secrets required)
docker compose --env-file infra/.env.example -f infra/docker-compose.yml config --quiet

# Check projectmem status / briefing
projectmem brief
projectmem show
```

For Nginx syntax validation without touching `/etc/nginx`, copy `nginx/` to a temp dir with a minimal `http { include main.conf; }` wrapper and run `nginx -t -c /tmp/.../test.conf`.

