# #0006 Rootless nibmg-nginx fails with Permission denied reading root-owned /etc/letsencrypt/live certs and binding ports 80/443

- 2026-12-04T14:45:09Z `issue`: Rootless nibmg-nginx fails with Permission denied reading root-owned /etc/letsencrypt/live certs and binding ports 80/443 [infra/nginx/main.prod.conf]
- 2026-12-04T14:45:10Z `fix`: Added infra/manage.sh cert-setup to install /etc/letsencrypt/renewal-hooks/deploy/sync-nibmg-certs.sh syncing certs to data/certs/ owned by HOST_USER with XDG_RUNTIME_DIR reload, plus preflight check for ip_unprivileged_port_start<=80 [infra/manage.sh]
