# #0012 infra/manage.sh top-level local keyword aborted sync-owner under set -e (caught by shellcheck)

- 2026-12-11T05:15:36Z `issue`: infra/manage.sh top-level local keyword aborted sync-owner under set -e (caught by shellcheck) [infra/manage.sh]
- 2026-12-11T05:15:42Z `fix`: Removed top-level local keyword in infra/manage.sh so sync-owner runs cleanly under set -e [infra/manage.sh]
