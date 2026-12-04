# #0007 curl -I https://research.nibmg.ac.in hangs from inside the server due to NAT hairpinning on institutional firewall

- 2026-12-04T14:45:10Z `issue`: curl -I https://research.nibmg.ac.in hangs from inside the server due to NAT hairpinning on institutional firewall [infra/manage.sh]
- 2026-12-04T14:45:10Z `fix`: Updated infra/manage.sh status --prod to probe HTTPS via curl --resolve DOMAIN:443:127.0.0.1 instead of looping through the public IP [infra/manage.sh]
