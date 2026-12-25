# Todo: Strata Real-World Database Readiness

Full details, acceptance criteria, and verification steps: [plan.md](plan.md)

## Phase 1: P0 — Core Correctness, Safety & Zero Data Loss

- [x] **Task 1:** Handle `nil` columns/rows & affected row counts in Postgres/MySQL adapters (`postgres.ex`, `mysql.ex`, `query_service.ex`, `query_exec.ex`)
- [x] **Task 2:** Close `SafeMode` bypasses (`EXPLAIN ANALYZE` write, mutating `PRAGMA`, `WITH ... UPDATE schema.table`) and MySQL backtick false positives (`safe_mode.ex`)
- [x] **Task 3:** Preserve advanced `ConnectionProfile.options` on save in `ConnectionModal` (`connection_modal.ex`, `config_store.ex`)
- [x] **Task 4:** Fix `ExportModal` CSV/JSON/SQL serialization, identifier quoting & export scope clarity (`export_modal.ex`, `grid_editing.ex`)
- [x] **Checkpoint 1:** `mix format --check-formatted && mix compile --warnings-as-errors && mix test`

## Phase 2: P1 — Connectivity, Security & Timeouts

- [x] **Task 5:** Add `ssl_mode` (`disable`/`require`/`verify_ca`/`verify_full`), `cacertfile`, and `mariadb://`/`sqlite://` URI support
- [x] **Task 6:** Harden SSH tunnel (`known_hosts` `strict_host_key`, `SSH_AUTH_SOCK` agent, `ssh_passphrase` UI & `EnvResolver`)
- [x] **Task 7:** Add configurable `query_timeout` end-to-end across `ConfigStore`, adapters, and `ConnectionWorker`
- [x] **Checkpoint 2:** `mix format --check-formatted && mix compile --warnings-as-errors && mix test`

## Phase 3: P1 — Daily Database Workflow

- [x] **Task 8:** Support MySQL multi-database browsing (`information_schema.schemata`, `` `db`.`table` ``) & Postgres materialized views
- [x] **Task 9:** Add schema-aware type coercion (`UUID`, dates, decimals, JSON, arrays), multiline edit guard & PK-less table warning
- [x] **Task 10:** Paginate Filter Bar results & preserve active filters in Watch Mode
- [x] **Task 11:** Support multi-statement scripts / MySQL `query_type: :text` fallback & safe query pagination
- [x] **Task 12:** Fix query cancellation race condition (`query_request_id`) & per-query backend PID tracking
- [x] **Checkpoint 3:** `mix format --check-formatted && mix compile --warnings-as-errors && mix test`

## Phase 4: P2 — Live Integration Testing & Credential Hygiene

- [x] **Task 13:** Add Docker Compose integration test suite (`docker-compose.test.yml`, `test/integration/live_db_test.exs`) — ready to run once Docker daemon is started
- [x] **Task 14:** Enforce `0o700` on `~/.config/strata` & document security/SSL/SSH/timeout configuration in `README.md`
- [x] **Checkpoint 4 (offline):** `mix test` + `mix format --check-formatted && mix compile --warnings-as-errors` (live Docker run pending daemon start)

## Open Decisions (Defaults Applied)

- [x] SSH `strict_host_key` default: `false` (backward compatible zero-friction; opt-in `strict_host_key: true` supported in UI & JSON)
- [x] `query_timeout` in `ConnectionModal`: kept in `options`/JSON and preserved via `extra_options` to keep modal compact
- [x] `ExportModal` scope `:all`: clarified as `"loaded (All loaded rows)"` with partial-row warning when `has_more` is true
- [x] `ProxyJump`/`ProxyCommand` and OS Keychain deferred to a future phase
