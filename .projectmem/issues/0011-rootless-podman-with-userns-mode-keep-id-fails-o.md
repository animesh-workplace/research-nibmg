# #0011 Rootless Podman with userns_mode: keep-id fails on container start with 'crun: write to /proc/sys/net/ipv4/ping_group_range: Invalid argument'

- 2026-12-04T16:13:09Z `issue`: Rootless Podman with userns_mode: keep-id fails on container start with 'crun: write to /proc/sys/net/ipv4/ping_group_range: Invalid argument' [README.md]
- 2026-12-04T16:13:09Z `fix`: Added [containers] default_sysctls = [] to ~/.config/containers/containers.conf in the Rootless Podman setup instructions in README.md (and restarted podman.service) [README.md]
