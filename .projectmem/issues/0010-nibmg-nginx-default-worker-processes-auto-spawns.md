# #0010 nibmg-nginx default worker_processes auto spawns ~55 workers on high-core-count servers, risking fork failure against pids_limit: 64 during nginx -s reload (spotted via ss -tulnp)

- 2026-12-04T15:56:06Z `issue`: nibmg-nginx default worker_processes auto spawns ~55 workers on high-core-count servers, risking fork failure against pids_limit: 64 during nginx -s reload (spotted via ss -tulnp) [infra/docker-compose.yml]
- 2026-12-04T15:56:06Z `fix`: Added infra/nginx/nginx.conf capping worker_processes to 4 (4096 concurrent connections, max ~9 PIDs during graceful reload) and mounted it read-only at /etc/nginx/nginx.conf in infra/docker-compose.yml [infra/nginx/nginx.conf]
