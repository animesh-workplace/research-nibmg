# #0005 Rootless Podman containers with user: HOST_UID:HOST_GID (postgres, redis, clickhouse, gatus, geoipupdate) fail with Permission denied on data/ bind mounts

- 2026-12-04T14:45:00Z `issue`: Rootless Podman containers with user: HOST_UID:HOST_GID (postgres, redis, clickhouse, gatus, geoipupdate) fail with Permission denied on data/ bind mounts [infra/docker-compose.yml]
- 2026-12-04T14:45:00Z `fix`: Added infra/docker-compose.podman.yml applying userns_mode: keep-id to the 5 UID-pinned services, automatically layered by infra/manage.sh on rootless Podman only [infra/docker-compose.podman.yml]
