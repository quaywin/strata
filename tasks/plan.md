# Implementation Plan: Strata Real-World Database Readiness

## Overview

Strata already provides a strong SQLite experience and a rich OTP/ExRatatui architecture (317/317 unit tests passing). However, several runtime defects, safety gaps, and connectivity limitations prevent reliable daily use against real PostgreSQL and MySQL/MariaDB projects. This plan delivers focused, vertically sliced upgrades across four phases: (1) P0 crash/safety/data-loss fixes, (2) SSL/TLS, SSH, and timeout hardening, (3) daily workflow completeness (multi-DB MySQL, Postgres materialized views, schema-aware typing, filter pagination, Watch Mode filter preservation, multi-statement/text-protocol handling, and query cancellation correctness), and (4) live Docker integration tests for PostgreSQL, MySQL/MariaDB, and OpenSSH plus directory permission hygiene.

## Architecture Decisions

- **Preserve `Strata.Adapter` backward compatibility:** Return `{:ok, %{columns: [], rows: [], num_rows: n}}` for DDL/DML statements with no result set (`columns: nil`), adding `:num_rows` as an optional/extra map key so existing callers matching `%{columns: cols, rows: rows}` keep working without breaking.
- **Secure-by-default SSL mapping:** Introduce explicit `ssl_mode` (`:disable | :require | :verify_ca | :verify_full`). Legacy profiles with `ssl: true` and no `ssl_mode` continue to map to `:verify_full` (`verify: :verify_peer`) so existing secure configs are never silently downgraded; `:require` explicitly enables TLS encryption with `verify: :verify_none` (matching libpq semantics for self-signed dev/staging DBs).
- **Non-destructive profile options editing:** Store unrecognized/advanced `ConnectionProfile.options` keys in `ConnectionModal.extra_options` and merge on save rather than overwriting `options`.
- **Single source of truth for value serialization & quoting:** Reuse `Strata.Formatter` (`sanitize_cell/1`, `sanitize_json_value/1`) and `Strata.Adapter.quote_identifier/2` inside `ExportModal` and query builders rather than ad-hoc `to_string/1`.
- **Centralized schema-aware coercion:** Extend `Strata.QueryBuilder.coerce_value/2` with optional column-type metadata (from `DataStore.get_schema_cache/3`) instead of relying solely on `List.first(grid.rows)`.
- **Safe pagination without unbounded fallback:** When derived-table pagination fails due to duplicate column names or non-subquery-safe statements, do **not** silently fall back to an unbounded query that could OOM — inspect/surface a bounded fetch or clear error/warning with an explicit user option.
- **Opt-in live integration tests:** Keep `mix test` fast (offline, ~2s) using ExUnit tags (e.g. `@moduletag :integration`), with a `docker-compose.test.yml` harness runnable locally and optionally in CI.

## Task List

### Phase 1: P0 — Core Correctness, Safety & Zero Data Loss

- [ ] **Task 1: Handle `nil` columns/rows & affected row counts in Postgres/MySQL adapters**
- [ ] **Task 2: Close `SafeMode` bypasses and MySQL backtick false positives**
- [ ] **Task 3: Preserve advanced `ConnectionProfile.options` on save in `ConnectionModal`**
- [ ] **Task 4: Fix `ExportModal` serialization (JSONB/arrays/UUIDs), identifier quoting & export scope**

### Checkpoint: Phase 1 Complete
- [ ] `mix format --check-formatted && mix compile --warnings-as-errors && mix test` passes
- [ ] Unit tests cover `nil` result handling, all 4 `SafeMode` cases, options round-trip, and CSV/JSON/SQL export edge cases

---

### Phase 2: P1 — Connectivity, Security & Timeouts

- [ ] **Task 5: Add `ssl_mode`, `cacertfile`, and `mariadb://`/`sqlite://` URI support**
- [ ] **Task 6: Harden SSH tunnel (`known_hosts`, `SSH_AUTH_SOCK`, and `ssh_passphrase` UI)**
- [ ] **Task 7: Add configurable query timeout flowing end-to-end**

### Checkpoint: Phase 2 Complete
- [ ] `mix format --check-formatted && mix compile --warnings-as-errors && mix test` passes
- [ ] Editing a profile with `ssl_mode`, `cacertfile`, `query_timeout`, `pool_size`, and SSH passphrase round-trips cleanly through `ConfigStore` and `ConnectionModal`

---

### Phase 3: P1 — Daily Database Workflow

- [ ] **Task 8: Support MySQL multi-database browsing & Postgres materialized views**
- [ ] **Task 9: Add schema-aware type coercion, multiline edit guard & PK-less table warning**
- [ ] **Task 10: Paginate Filter Bar results & preserve active filters in Watch Mode**
- [ ] **Task 11: Support multi-statement scripts / MySQL text protocol & safe query pagination**
- [ ] **Task 12: Fix query cancellation race condition & per-query backend PID tracking**

### Checkpoint: Phase 3 Complete
- [ ] `mix format --check-formatted && mix compile --warnings-as-errors && mix test` passes
- [ ] No stale cancelled query can overwrite active tab results; Watch Mode respects active filters; Filter Bar paginates beyond 200 rows

---

### Phase 4: P2 — Live Integration Testing & Credential Hygiene

- [ ] **Task 13: Add Docker Compose integration test suite (Postgres, MySQL/MariaDB, OpenSSH)**
- [ ] **Task 14: Tighten `~/.config/strata` permissions & document credential/keychain guidance**

### Checkpoint: Complete
- [ ] All unit tests pass (`mix test`)
- [ ] Live integration suite passes against Docker containers (`mix test --include integration`)
- [ ] `mix format --check-formatted && mix compile --warnings-as-errors` passes
- [ ] Ready for final review & release

---

## Detailed Task Breakdown

### Task 1: Handle `nil` columns/rows & affected row counts in Postgres/MySQL adapters

**Description:** Both `Strata.Adapter.Postgres.execute_query/3` and `Strata.Adapter.MySQL.execute_query/3` call `Enum.map(cols, &to_string/1)` without handling `nil` values returned by `Postgrex.Result` and `MyXQL.Result` for DDL/DML queries without result sets (`INSERT`, `UPDATE`, `DELETE`, `CREATE`, `DROP`, `ALTER`, `SET`). Fix both adapters to normalize `nil` `columns`/`rows` to `[]` and include `num_rows`, and update `QueryService.execute/3` and `QueryExec.apply_sql_query_result/4` to report affected row counts cleanly when `columns == []`.

**Acceptance criteria:**
- [ ] `Postgres.execute_query/3` and `MySQL.execute_query/3` return `{:ok, %{columns: [], rows: [], num_rows: n}}` when driver result has `columns: nil` or `rows: nil`.
- [ ] Result sets with columns continue returning `{:ok, %{columns: [String.t()], rows: [list()], num_rows: n}}`.
- [ ] `QueryExec.apply_sql_query_result/4` shows `"<n> row(s) affected"` in `status_message` when `cols == []` and `num_rows` is an integer, without crashing `DataGrid`.

**Verification:**
- [ ] Tests pass: `mix test test/strata/adapter_test.exs test/strata/ui/app_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`
- [ ] Manual check: Run `CREATE TABLE`, `INSERT`, `UPDATE`, `DELETE` against a real Postgres/MySQL instance (verified again in Task 13).

**Dependencies:** None

**Files likely touched:**
- `lib/strata/adapters/postgres.ex`
- `lib/strata/adapters/mysql.ex`
- `lib/strata/core/query_service.ex`
- `lib/strata/ui/handlers/query_exec.ex`
- `test/strata/adapter_test.exs`

**Estimated scope:** Medium (4-5 files)

---

### Task 2: Close `SafeMode` bypasses and MySQL backtick false positives

**Description:** Fix the four verified classification bugs in `Strata.Core.SafeMode`: (1) `EXPLAIN ANALYZE <write>` currently returns `read_only?: true`; (2) mutating SQLite `PRAGMA` statements (`PRAGMA foreign_keys = OFF`, `PRAGMA journal_mode = ...`) return `read_only?: true`; (3) `WITH ... UPDATE schema.table SET ...` bypasses `has_cte_write?/1` because `\w+\s+SET` ignores qualified/quoted identifiers; (4) MySQL backtick identifiers (`` SELECT `drop` FROM t ``) are not skipped by `scan_statements/1`, causing false-positive destructive warnings and wrong `;` splitting.

**Acceptance criteria:**
- [ ] `EXPLAIN ANALYZE` wrapping any non-read-only statement (including PG `EXPLAIN (ANALYZE, ...)`) is classified `read_only?: false` and blocked in `:read_only` mode (while plain `EXPLAIN DELETE ...` stays read-only).
- [ ] `PRAGMA name = val` or `PRAGMA name(val)` is classified `read_only?: false` (read-only info pragmas like `PRAGMA table_info(...)` / `PRAGMA foreign_key_list(...)` remain allowed).
- [ ] `WITH ... UPDATE schema.table SET ...` and quoted table names (`"public"."users"`, `` `db`.`users` ``) are classified `read_only?: false`.
- [ ] Backtick-quoted MySQL identifiers `` `drop` `` and `` `a;b` `` are tokenized safely without triggering false DDL warnings or splitting statements.

**Verification:**
- [ ] Tests pass: `mix test test/strata/core/phase3_core_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`
- [ ] Manual check: Verify all 4 expressions via `mix run -e 'IO.inspect(Strata.Core.SafeMode.classify_sql(...))'`.

**Dependencies:** None

**Files likely touched:**
- `lib/strata/core/safe_mode.ex`
- `test/strata/core/phase3_core_test.exs`

**Estimated scope:** Small (2 files)

---

### Task 3: Preserve advanced `ConnectionProfile.options` on save in `ConnectionModal`

**Description:** Currently `ConnectionModal.to_profile/1` builds a brand-new `options` map containing only `:ssl`, `:safety_mode`, and `:environment`, silently wiping out `:ssl_opts`, `:timeout`, `:connect_timeout`, `:pool_size`, and `:idle_interval` configured via JSON/`ConfigStore`. Store existing options in `ConnectionModal` (`extra_options: %{}`) and merge the modal's managed fields on top when converting back to `%ConnectionProfile{}`. Also ensure `ConfigStore.@allowed_option_keys` permits `"idle_interval"` and `"socket_options"` if configured safely.

**Acceptance criteria:**
- [ ] Opening an existing profile with `%{ssl: true, ssl_opts: [...], timeout: 30_000, connect_timeout: 10_000, pool_size: 4}` in `ConnectionModal` and saving without touching those fields preserves every key verbatim.
- [ ] Changing `ssl`, `safety_mode`, or `environment` in the modal updates only those managed keys while retaining the rest.
- [ ] `ConfigStore.profile_from_map/1` and `profile_to_map/1` round-trip `extra_options` cleanly.

**Verification:**
- [ ] Tests pass: `mix test test/strata/ui/connection_modal_test.exs test/strata/config_store_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** None

**Files likely touched:**
- `lib/strata/ui/components/connection_modal.ex`
- `lib/strata/config_store.ex`
- `test/strata/ui/connection_modal_test.exs`
- `test/strata/config_store_test.exs`

**Estimated scope:** Medium (4 files)

---

### Task 4: Fix `ExportModal` serialization (JSONB/arrays/UUIDs), identifier quoting & export scope

**Description:** `ExportModal.format_export/4` crashes on CSV export of `Map`/`List` values (PostgreSQL JSONB/arrays), writes raw binary bytes for 16-byte UUIDs in JSON/CSV instead of canonical UUID strings, and emits unquoted SQL table/column identifiers in `INSERT INTO` statements. Additionally, `:all` scope currently exports only rows loaded in memory/ETS (e.g., first 100 rows), so clarify the label in the modal dropdown (`"loaded (All loaded rows)"`) and add driver-aware identifier quoting passed from `GridEditing.export_grid_data/5`.

**Acceptance criteria:**
- [ ] CSV export formats maps/lists/tuples/UUID binaries/newlines safely via `Strata.Formatter.sanitize_cell/1` (no `Protocol.UndefinedError`).
- [ ] JSON export uses `Strata.Formatter.sanitize_json_value/1` so raw 16-byte UUIDs serialize as canonical UUID strings while numbers/booleans/`nil` keep JSON types.
- [ ] SQL export quotes table and column identifiers using `Strata.Adapter.quote_identifier/2` for the active driver (handles `order`, `group`, mixed-case PG names, schema-qualified tables).
- [ ] Export scope label accurately states loaded rows vs visible viewport (or warns when `grid.has_more == true` in status message).

**Verification:**
- [ ] Tests pass: `mix test test/strata/ui/export_modal_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** None

**Files likely touched:**
- `lib/strata/ui/components/export_modal.ex`
- `lib/strata/ui/handlers/grid_editing.ex`
- `test/strata/ui/export_modal_test.exs`

**Estimated scope:** Medium (3 files)

---

### Task 5: Add `ssl_mode`, `cacertfile`, and `mariadb://`/`sqlite://` URI support

**Description:** Replace the ambiguous boolean-only SSL toggle with explicit `ssl_mode` (`:disable | :require | :verify_ca | :verify_full`) and an optional `cacertfile` path (shown when `ssl_mode` is `:verify_ca` or `:verify_full`), while remaining backward compatible with legacy `ssl: true` (mapped to `:verify_full`). Apply `ssl_mode` + `cacertfile` in both `Postgres.pg_opts/4` and `MySQL.mysql_opts/4` (`:require` -> `ssl: [verify: :verify_none]`; `:verify_ca` -> `verify: :verify_peer` without hostname match or with custom CA; `:verify_full` -> `verify: :verify_peer` + hostname match + system or custom CA). Also extend `ConnectionURI.parse_uri/1` to accept `mariadb://` and `sqlite://` URIs and accurately map `sslmode=disable|require|verify-ca|verify-full`.

**Acceptance criteria:**
- [ ] `ConnectionURI.parse_uri/1` parses `mariadb://`, `sqlite:///path/to.db`, and preserves exact `sslmode` (`disable`, `require`, `verify-ca`, `verify-full`).
- [ ] Legacy profile with `options: %{ssl: true}` (no `ssl_mode`) maps to `:verify_full` without downgrading security.
- [ ] `Postgres.pg_opts/4` and `MySQL.mysql_opts/4` build accurate Erlang `:ssl` options for all 4 modes and resolve `${VAR}` placeholders in `cacertfile` via `EnvResolver`.
- [ ] `ConnectionModal` exposes `ssl_mode` select and optional `cacertfile` text field (hidden for `:sqlite` and `:disable`/`:require`).

**Verification:**
- [ ] Tests pass: `mix test test/strata/ui/connection_modal_test.exs test/strata/connection_worker_test.exs test/strata/config_store_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** Task 3

**Files likely touched:**
- `lib/strata/config_store.ex`
- `lib/strata/adapters/postgres.ex`
- `lib/strata/adapters/mysql.ex`
- `lib/strata/ui/components/connection_uri.ex`
- `lib/strata/ui/components/connection_modal.ex`

**Estimated scope:** Medium (5 files)

---

### Task 6: Harden SSH tunnel (`known_hosts`, `SSH_AUTH_SOCK`, and `ssh_passphrase` UI)

**Description:** `Strata.SSHTunnel` currently hardcodes `silently_accept_hosts: true` and has no SSH agent (`SSH_AUTH_SOCK`) handling, while `ConnectionModal` manual SSH lacks an `ssh_passphrase` field even though `Strata.SSHProfile` supports `passphrase`. Add a `strict_host_key` option (defaulting safely with clear UI feedback and checking `~/.ssh/known_hosts` when enabled — keeping opt-in or prompt-free compatibility clearly documented), wire Erlang SSH agent callback fallback when `SSH_AUTH_SOCK` is present and no explicit key/password is given (or verify OTP 28 `:ssh_agent` availability in `mix run`), and add `ssh_passphrase` (masked, resolved via `EnvResolver`) to `ConnectionModal`, `ConfigStore`, and `ConnectionWorker`.

**Acceptance criteria:**
- [ ] `ConnectionModal` manual SSH section includes masked `ssh_passphrase`, persisted via `ConfigStore` and forwarded into `%SSHProfile{}` in `ConnectionWorker.setup_network/3`.
- [ ] `EnvResolver.resolve_ssh_profile/1` resolves `${VAR}` in `passphrase`.
- [ ] `SSHTunnel` supports `strict_host_key: true` (rejecting unknown/changed host keys via `~/.ssh/known_hosts`) and exposes actionable error messages when host key verification fails.
- [ ] `SSHTunnel` detects `SSH_AUTH_SOCK` and enables agent key auth via Erlang's `:ssh_agent` (when supported by OTP 28) without breaking explicit `identity_file` or password auth.

**Verification:**
- [ ] Tests pass: `mix test test/strata/connection_worker_test.exs test/strata/ui/connection_modal_test.exs test/strata/config_store_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`
- [ ] Manual check: Verify `:ssh_agent` module availability on OTP 28 before wiring; verify key with passphrase against OpenSSH container in Task 13.

**Dependencies:** Task 3

**Files likely touched:**
- `lib/strata/ssh_tunnel.ex`
- `lib/strata/core/env_resolver.ex`
- `lib/strata/connection_worker.ex`
- `lib/strata/config_store.ex`
- `lib/strata/ui/components/connection_modal.ex`

**Estimated scope:** Medium (5 files)

---

### Task 7: Add configurable query timeout flowing end-to-end

**Description:** Currently `ConnectionWorker.execute_query/4` hardcodes a `30_000` ms `GenServer.call` timeout while `Postgrex.query/3` and `MyXQL.query/3` default to `15_000` ms, with no way for users to run longer analytical queries or set shorter fail-fast timeouts. Introduce `:query_timeout` (default `30_000` ms; driver call timeout matched to profile `query_timeout`, `GenServer.call` timeout = `query_timeout + 2_000` ms) across `ConfigStore`, `Postgres`, `MySQL`, and `ConnectionWorker`.

**Acceptance criteria:**
- [ ] `ConfigStore` persists `"query_timeout"` -> `:query_timeout` (positive integer ms).
- [ ] `Postgres.execute_query/4` (or via opts from worker) and `MySQL.execute_query/4` pass `timeout: query_timeout` to `Postgrex.query` / `MyXQL.query`.
- [ ] `ConnectionWorker.execute_query_for_profile/4` computes `GenServer.call` timeout >= driver `query_timeout` so callers receive driver timeout errors instead of premature `:exit, :timeout`.
- [ ] `ConnectionModal` remains clean (either optional `Timeout (ms)` field or preserved via `extra_options` and editable in JSON/CLI; confirm preference during review).

**Verification:**
- [ ] Tests pass: `mix test test/strata/connection_worker_test.exs test/strata/config_store_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** Task 3

**Files likely touched:**
- `lib/strata/config_store.ex`
- `lib/strata/adapters/postgres.ex`
- `lib/strata/adapters/mysql.ex`
- `lib/strata/connection_worker.ex`
- `test/strata/connection_worker_test.exs`

**Estimated scope:** Medium (5 files)

---

### Task 8: Support MySQL multi-database browsing & Postgres materialized views

**Description:** `Strata.Adapter.MySQL.list_schemas/1` hardcodes `["public"]`, `list_tables/2` only reads `DATABASE()`, and `Sidebar.Queries.qualify_table/3` ignores `schema` for MySQL — so users cannot browse multiple databases on a single MySQL server (and get an empty tree if `database` is omitted). Update MySQL schema discovery to query `information_schema.schemata` (excluding `information_schema`, `mysql`, `performance_schema`, `sys`) and fetch tables/views across schemas (prioritizing/expanding the configured default database), and qualify MySQL table references as `` `db`.`table` ``. Also update Postgres `SchemaInspector.fetch_schemas_and_tables/3` and `Adapter.Postgres.list_tables/2` to include materialized views (`pg_matviews` / `relkind = 'm'`).

**Acceptance criteria:**
- [ ] MySQL with blank `database` or multiple accessible databases renders database folders in Sidebar, expands the profile's default database, and queries `` `db`.`table` `` accurately.
- [ ] MySQL `fetch_table_schema` and `fetch_schema_graph` respect the selected `schema` (database name).
- [ ] Postgres sidebar tree displays materialized views (tagged as `:view` or `:matview` with consistent display label) alongside `BASE TABLE` and `VIEW`.

**Verification:**
- [ ] Tests pass: `mix test test/strata/schema_inspector_test.exs test/strata/ui/sidebar_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`
- [ ] Manual check: Verified against live MySQL + Postgres in Task 13.

**Dependencies:** Task 1

**Files likely touched:**
- `lib/strata/adapters/mysql.ex`
- `lib/strata/adapters/postgres.ex`
- `lib/strata/schema_inspector.ex`
- `lib/strata/ui/components/sidebar/queries.ex`
- `test/strata/schema_inspector_test.exs`

**Estimated scope:** Medium (5 files)

---

### Task 9: Add schema-aware type coercion, multiline edit guard & PK-less table warning

**Description:** Extend `Strata.QueryBuilder.coerce_value/2` with a type-aware `coerce_value/3` that accepts SQL column type strings (from `DataStore.get_schema_cache/3`) to properly parse `UUID` (16-byte binary for Postgres), `date`, `time`, `timestamp`/`timestamptz`/`datetime`, `numeric`/`decimal`, `json`/`jsonb`, and simple arrays — for inline edits, newly inserted blank rows (where `orig_val` is `nil`), and Filter Bar values (fixing the bug where row 1 being `NULL` skips coercion). Also prevent silently flattening multiline text cells into single-line strings in `GridEditing.start_inline_edit/1` (warn and refuse inline truncation or preserve newlines on save if untouched), and warn in status bar when editing/deleting rows in a table without primary keys.

**Acceptance criteria:**
- [ ] `QueryBuilder.coerce_value/3` converts valid string representations of `uuid` (Postgres -> 16-byte binary), `integer`/`bigint`, `float`/`double`, `boolean`, `date`, `timestamp`/`datetime`, `numeric`/`decimal`, and `json`/`jsonb` cleanly, returning `{:error, message}` or preserving safe string when invalid.
- [ ] Inserting a blank row and editing typed columns succeeds without type mismatch errors.
- [ ] `FilterQuery` passes cached column types into `QueryBuilder.build_filter_select/5` so filters work even when row 1 is `NULL`.
- [ ] Inline edit refuses to silently strip `\n` from multiline values (showing an explicit warning) and displays a PK-less warning when staging edits/deletes on tables with `primary_keys == []`.

**Verification:**
- [ ] Tests pass: `mix test test/strata/query_builder_test.exs test/strata/ui/data_grid_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** Task 1

**Files likely touched:**
- `lib/strata/query_builder.ex`
- `lib/strata/ui/handlers/grid_editing.ex`
- `lib/strata/ui/handlers/filter_query.ex`
- `test/strata/query_builder_test.exs`
- `test/strata/ui/data_grid_test.exs`

**Estimated scope:** Medium (5 files)

---

### Task 10: Paginate Filter Bar results & preserve active filters in Watch Mode

**Description:** Filtered table queries currently hardcode `LIMIT 200` and `has_more: false` (`FilterQuery`), hiding rows past 200 without warning or pagination. Meanwhile `Watch.build_watch_sql/2` checks `Map.get(filter, :where_clause)`, which `FilterQuery` never sets — causing Watch Mode on a filtered table to silently poll the entire unfiltered table. Add `LIMIT (batch_size + 1) OFFSET offset` pagination to `FilterQuery` and `Grid.load_more_table_data/1` (preserving params), and make `Watch` build filtered SQL + params using `QueryBuilder.build_filter_select/5` from `tab.active_filter`.

**Acceptance criteria:**
- [ ] Filtered table loads return `has_more: true` when more than `batch_size` (100) matching rows exist, and scrolling near bottom loads subsequent filtered pages cleanly.
- [ ] `Watch` polling and PG `LISTEN` refreshes apply `tab.active_filter` via `QueryBuilder.build_filter_select/5` with bound parameters (never dropping the filter).
- [ ] Sorting + filtering + pagination compose consistently without losing `primary_keys`, `foreign_keys`, or `sort_by`.

**Verification:**
- [ ] Tests pass: `mix test test/strata/ui/phase4_ui_test.exs test/strata/ui/app_test.exs test/strata/query_builder_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** Task 9

**Files likely touched:**
- `lib/strata/query_builder.ex`
- `lib/strata/ui/handlers/filter_query.ex`
- `lib/strata/ui/handlers/grid.ex`
- `lib/strata/ui/handlers/watch.ex`
- `test/strata/ui/phase4_ui_test.exs`

**Estimated scope:** Medium (5 files)

---

### Task 11: Support multi-statement scripts / MySQL text protocol & safe query pagination

**Description:** Fix two everyday SQL editor pain points: (1) multi-statement scripts (`CREATE ...; INSERT ...; SELECT ...;`) fail on Postgres/MySQL prepared protocols and silently drop statements after the first on SQLite, while some MySQL statements (`USE`, `SET @x = 1`, etc.) return `ER_UNSUPPORTED_PS` under binary prepared protocol; (2) `QueryService.execute_paginated/3` wraps `SELECT`/`WITH` in `SELECT * FROM (...) AS _strata_page LIMIT 101`, which fails on duplicate column names (`SELECT u.id, o.id FROM ... JOIN ...`) and falls back to executing the **unbounded** query twice (risking OOM/timeout). Split multi-statement SQL with `SafeMode.scan_statements/1` (returning the last non-empty result or cumulative summary for DDL/DML), retry `MyXQL.query(..., query_type: :text)` on `ER_UNSUPPORTED_PS`, and eliminate unbounded fallback on pagination failures.

**Acceptance criteria:**
- [ ] Multi-statement SQL (2+ statements separated by `;` outside quotes/comments/dollar-quotes) runs sequentially on SQLite, Postgres, and MySQL, reporting errors with statement index and returning the final result set (or summary).
- [ ] MySQL statements raising `ER_UNSUPPORTED_PS` (code `1295`) automatically execute via `query_type: :text` when `params == []`.
- [ ] `QueryService.execute_paginated/3` avoids unbounded double execution when derived-table wrapping fails (either detects duplicate columns/CTE writes beforehand or fetches bounded rows safely / surfaces explicit `pagination_skipped` notice).

**Verification:**
- [ ] Tests pass: `mix test test/strata/core/phase3_core_test.exs test/strata/connection_worker_test.exs test/strata/query_builder_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** Task 1, Task 2

**Files likely touched:**
- `lib/strata/adapters/mysql.ex`
- `lib/strata/adapters/sqlite.ex`
- `lib/strata/core/query_service.ex`
- `lib/strata/query_builder.ex`
- `test/strata/core/phase3_core_test.exs`

**Estimated scope:** Medium (5 files)

---

### Task 12: Fix query cancellation race condition & per-query backend PID tracking

**Description:** `QueryExec.cancel_active_query/1` clears `query_request_id: nil`, while `handle_sql_query_finished/7` accepts `Map.get(tab, :query_request_id) in [req_id, nil]`, letting a cancelled query overwrite the grid/status. In addition, `ConnectionWorker.cancel_active_query/1` cancels all pooled backend PIDs instead of only the active query's PID, and `reconnect_db/1` does not clear stale backend PIDs from `DataStore`. Switch cancelled tabs to a sentinel (e.g. `:cancelled` or keep a monotonic `:cancelled_request_ids` / unique `:query_request_id`), track active query backend PIDs explicitly (clearing on reconnect), and ignore stale completions after cancel.

**Acceptance criteria:**
- [ ] Pressing `ctrl+x` prevents the cancelled task's late `{:sql_query_finished, req_id, ...}` message from overwriting the tab's grid or `status_message`.
- [ ] `reconnect_db/1` clears stale backend PIDs for the reconnecting `:query` channel.
- [ ] `cancel_active_query/1` targets only the backend PID(s) associated with the active query when known (falling back safely to tracked `:query` PIDs if unavailable).

**Verification:**
- [ ] Tests pass: `mix test test/strata/connection_worker_test.exs test/strata/ui/app_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** None

**Files likely touched:**
- `lib/strata/ui/handlers/query_exec.ex`
- `lib/strata/connection_worker.ex`
- `lib/strata/data_store.ex`
- `test/strata/connection_worker_test.exs`

**Estimated scope:** Medium (4 files)

---

### Task 13: Add Docker Compose integration test suite (Postgres, MySQL/MariaDB, OpenSSH)

**Description:** Create an opt-in live integration test suite (`docker-compose.test.yml` + `test/integration/live_db_test.exs` tagged `@moduletag :integration`, excluded by default in `test/test_helper.exs`) that spins up PostgreSQL (with UUID, JSONB, arrays, materialized view, FK, duplicate-name joins), MySQL/MariaDB (with multiple databases and reserved-keyword tables), and an OpenSSH bastion server (key + passphrase auth) to validate every adapter and tunnel path end-to-end.

**Acceptance criteria:**
- [ ] `mix test` continues running fast offline (~2s) by excluding `:integration` by default.
- [ ] `docker compose -f docker-compose.test.yml up -d --wait && mix test --include integration` exercises: connect/probe, DDL/DML (`nil` columns), multi-statement, `SELECT` pagination, MySQL multi-DB, Postgres materialized view, typed inline edit/insert/delete transactions, Filter Bar pagination, Watch Mode with filter, `EXPLAIN`, cancel query, and SSH tunnel with passphrase + `known_hosts`.
- [ ] Add optional manual (`workflow_dispatch`) or dedicated CI job in `.github/workflows/ci.yml` to run integration tests on demand.

**Verification:**
- [ ] Tests pass: `mix test` (offline) and `mix test --include integration` (with Docker Compose running locally)
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** Tasks 1–12

**Files likely touched:**
- `docker-compose.test.yml`
- `test/test_helper.exs`
- `test/integration/live_db_test.exs`
- `.github/workflows/ci.yml`

**Estimated scope:** Medium (4 files)

---

### Task 14: Tighten `~/.config/strata` permissions & document credential hygiene

**Description:** `ConfigStore.save_json_fallback/2` sets `0o600` on `profiles.json` but does not enforce `0o700` on `~/.config/strata` (unlike `~/.strata`). Ensure parent config directories created by `ConfigStore` use `0o700` and add a concise Security section in `README.md` documenting plaintext vs `${VAR}` usage, `ssl_mode` options, and `known_hosts` behavior.

**Acceptance criteria:**
- [ ] `~/.config/strata` (when created/updated by `ConfigStore`) has `0o700` permissions on Unix.
- [ ] `README.md` documents `ssl_mode` (`disable`/`require`/`verify_ca`/`verify_full`), SSH `strict_host_key` / passphrase / agent, `query_timeout`, and best practice of using `${VAR}` placeholders for production credentials.

**Verification:**
- [ ] Tests pass: `mix test test/strata/config_store_test.exs`
- [ ] Build succeeds: `mix compile --warnings-as-errors`

**Dependencies:** Tasks 5, 6, 7

**Files likely touched:**
- `lib/strata/config_store.ex`
- `README.md`
- `test/strata/config_store_test.exs`

**Estimated scope:** Small (3 files)

---

## Risks and Mitigations

| Risk | Impact | Mitigation |
| :--- | :--- | :--- |
| Changing default SSH host key check (`silently_accept_hosts`) breaks existing first-time SSH profiles | High | Default to checking `known_hosts` only when configured OR provide clear one-line instruction (`ssh-keyscan` / toggle `strict_host_key`) — confirm default policy with user before Task 6. |
| OTP 28 `:ssh_agent` behaviour differs across platforms (Linux/macOS/Burrito musl) | Medium | Test `:ssh_agent` presence dynamically and fall back gracefully to `user_dir` / explicit `identity_file`; verify inside Burrito build if applicable. |
| `QueryService.execute_paginated/3` handling of duplicate column names or CTE writes varies between PG and MySQL | Medium | Rely on `SafeMode.classify_sql/1` + statement inspection before wrapping, and cover both PG and MySQL explicitly in Task 13's Docker integration suite. |
| `ConnectionModal` modal height grows too tall on small terminals after adding `ssl_mode`, `cacertfile`, `ssh_passphrase` | Low | Render conditional fields (`cacertfile` only when `:verify_ca`/`:verify_full`, `ssh_passphrase` only in manual SSH mode) and rely on `Strata.UI.Modal.dynamic_dims/5` (plus verify scrolling on 80x24 terminals). |
| Multi-statement SQL execution on Postgres/MySQL mixes transaction semantics | Medium | Run statements sequentially, stop on first error, report which statement index failed, and avoid auto-wrapping DDL statements in transactions on MySQL (which implicitly commits DDL). |

## Open Questions

1. **Default SSH `strict_host_key` policy (Task 6):** Do you want `strict_host_key: true` by default (safer, requires host in `~/.ssh/known_hosts`), or `false` by default (zero-friction first connect, opt-in strict mode per profile)?
2. **`query_timeout` in `ConnectionModal` UI (Task 7):** Should we expose `Query Timeout (ms)` directly as a form field in `ConnectionModal`, or keep it JSON/`options`-only for now to keep the modal compact?
3. **Export scope `:all` (Task 4):** In this pass, should we simply rename/clarify `:all` to `"loaded (All loaded rows)"` (small & safe), or implement full streaming DB export (`SELECT *` straight to disk bypassing the 100-row grid)?
4. **Deferred P2 items (`ProxyJump`/`ProxyCommand`, OS Keychain):** Confirm whether to leave both out of this update cycle (recommended to keep scope clean) or schedule a follow-up Phase 5.
