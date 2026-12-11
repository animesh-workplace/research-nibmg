# #0013 Rootless Podman NGINX_UID/GID mismatch and missing SELinux chcon preflight / portals/*/data sync-owner coverage

- 2026-12-11T05:15:42Z `issue`: Rootless Podman NGINX_UID/GID mismatch and missing SELinux chcon preflight / portals/*/data sync-owner coverage [infra/manage.sh]
- 2026-12-11T05:15:46Z `fix`: Derived NGINX_UID/GID from deploy user with hard-fail on rootless Podman mismatch, added SELinux preflight with exact chcon remedy, and extended sync-owner to cover portals/*/data [infra/manage.sh]
