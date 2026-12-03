# #0001 nibmg-rybbit-clickhouse aborts on startup: BackgroundSchedulePool requests 512 threads but pids_limit was 256

- 2026-12-03T08:04:33Z `issue`: nibmg-rybbit-clickhouse aborts on startup: BackgroundSchedulePool requests 512 threads but pids_limit was 256 [infra/docker-compose.yml]
- 2026-12-03T08:06:22Z `fix`: Raised rybbit-clickhouse pids_limit from 256 to 1024; container now starts healthy.
