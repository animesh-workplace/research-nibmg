# #0004 Legacy python docker-compose v1 fails with FileNotFoundError on Podman and podman-compose 1.0.6 fails on relative --env-file, service_healthy, and leaves unlabeled infra_infra_net

- 2026-12-04T14:45:00Z `issue`: Legacy python docker-compose v1 fails with FileNotFoundError on Podman and podman-compose 1.0.6 fails on relative --env-file, service_healthy, and leaves unlabeled infra_infra_net [infra/manage.sh]
- 2026-12-04T14:45:00Z `fix`: Standardized Podman on docker-compose-v2 via podman.socket (auto-enabled and DOCKER_HOST exported in infra/manage.sh) and auto-cleanup of stale unlabeled infra_infra_net [infra/manage.sh]
