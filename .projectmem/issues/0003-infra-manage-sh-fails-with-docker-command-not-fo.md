# #0003 infra/manage.sh fails with 'docker: command not found' on Podman servers where docker is only a bash alias

- 2026-12-04T14:44:59Z `issue`: infra/manage.sh fails with 'docker: command not found' on Podman servers where docker is only a bash alias [infra/manage.sh]
- 2026-12-04T14:44:59Z `fix`: Updated infra/manage.sh to auto-detect docker vs podman (including podman-docker shims) and use CONTAINER_CLI instead of hardcoding docker [infra/manage.sh]
