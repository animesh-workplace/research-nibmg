# NIBMG_RESEARCH_PORTALS — plan

> Editable **intent** file: ideas + plans — what we *mean to do*.
> This is NOT the event log. `events.jsonl` -> `summary.md` records what
> *happened*; this file records what we *intend*. The AI reads it at
> session start and edits it directly (like `PROJECT_MAP.md`): add ideas
> and plans, check items off, move done work down to Shipped. Plans are
> never logged as events.

## Ideas
_Awaiting upcoming portal ideas and requirements from the user._

## Active plans
- [ ] Onboard additional NIBMG research portals as specs are provided
- [ ] Provision TLS certificates and enable the HTTPS + HSTS server block in `nginx/main.conf`
- [ ] Populate `infra/.env` on the production host and bring up the shared `infra/` stack (Gatus, Rybbit, MaxMind `geoipupdate`)

## Next
- [ ] Align `portals/dbgenvoc_v1/.env` (`HTTP_PORT=8001`) on the host and install host Nginx configs + maintenance page
- [ ] Initialize Git repository for this ops repo and install `projectmem` git hooks (`projectmem hooks install`)

## Someday / maybe
- Add a lightweight landing page at `/` instead of redirecting to `/status/`
- Add per-portal maintenance pages for future portals beyond `dbGENVOC`

## Shipped
- [x] Scaffolded multi-portal server operations layout (`nginx/`, `infra/`, `portals/.gitkeep`, `README.md`, `.gitignore`)
- [x] Configured host Nginx reverse proxy (`nginx/main.conf`) and portal snippets (`dbgenvoc.conf`, `insacog-datahub.conf`, `rybbit.conf`, `gatus.conf`)
- [x] Copied `dbGENVOC` maintenance page (`nginx/maintenance/dbgenvoc.html`) with automatic 502/503/504 fallback and `.flag` manual toggle
- [x] Created shared `infra/` stack (`docker-compose.yml`, `gatus-config.yaml`, `.env.example`) with pinned tags, `mem_limit`/`pids_limit`, and shared read-only GeoIP volume
- [x] Validated `infra/docker-compose.yml` (`docker compose config --quiet`) and Nginx syntax (`nginx -t`)
- [x] Initialized `projectmem` (`nibmg-research-portals`) and added agent onboarding docs (`AGENTS.md`, `CLAUDE.md`)
