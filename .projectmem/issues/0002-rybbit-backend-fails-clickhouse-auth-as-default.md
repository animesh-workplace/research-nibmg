# #0002 rybbit-backend fails ClickHouse auth as 'default' user when CLICKHOUSE_USER is set to 'rybbit'

- 2026-12-03T08:06:22Z `issue`: rybbit-backend fails ClickHouse auth as 'default' user when CLICKHOUSE_USER is set to 'rybbit' [infra/docker-compose.yml]
- 2026-12-03T08:07:44Z `fix`: Set ClickHouse user to 'default' (which rybbit-backend uses) and recreated ClickHouse volume; all 6 infra containers are Up and returning HTTP 200 on loopback.
