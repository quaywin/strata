defmodule Strata.Core.Phase3CoreTest do
  use ExUnit.Case, async: false

  alias Strata.{ConnectionProfile, ConnectionSupervisor, ConnectionWorker, DataStore}
  alias Strata.Core.{EnvResolver, QueryService, SafeMode, SchemaService}
  alias Strata.UI.Components.DataGrid

  setup do
    on_exit(fn ->
      DataStore.clear()
    end)

    :ok
  end

  describe "EnvResolver" do
    test "resolves ${VAR} placeholders across ConnectionProfile and SSHProfile without leaking unresolved placeholders" do
      env_host = "STRATA_TEST_HOST_#{System.unique_integer([:positive])}"
      env_pw = "STRATA_TEST_PW_#{System.unique_integer([:positive])}"
      System.put_env(env_host, "db.internal.local")
      System.put_env(env_pw, "s3cr3t!")

      on_exit(fn ->
        System.delete_env(env_host)
        System.delete_env(env_pw)
      end)

      raw = %ConnectionProfile{
        id: "env_p1",
        name: "Prod Env",
        driver: :postgres,
        host: "${#{env_host}}",
        port: 5432,
        database: "analytics",
        username: "admin",
        password: "${#{env_pw}}",
        ssh: %{host: "${#{env_host}}", username: "${MISSING_VAR}"}
      }

      assert EnvResolver.has_env_placeholder?(raw.host)
      refute EnvResolver.has_env_placeholder?("plain-host")

      resolved = EnvResolver.resolve_profile(raw)
      assert resolved.host == "db.internal.local"
      assert resolved.password == "s3cr3t!"
      assert resolved.ssh.host == "db.internal.local"
      assert resolved.ssh.username == "${MISSING_VAR}"
    end
  end

  describe "SafeMode" do
    test "classifies SQL including CTEs, comments, and multi-statement mutations" do
      assert SafeMode.classify_sql("SELECT * FROM users").read_only?

      assert SafeMode.classify_sql("-- leading comment\nWITH cte AS (SELECT 1) SELECT * FROM cte").read_only?

      assert SafeMode.classify_sql("EXPLAIN QUERY PLAN SELECT 1").read_only?

      refute SafeMode.classify_sql("DELETE FROM users WHERE id = 1").read_only?

      refute SafeMode.classify_sql("WITH d AS (DELETE FROM users RETURNING *) SELECT * FROM d").read_only?

      assert SafeMode.classify_sql("SELECT 1; DROP TABLE users").destructive?

      # Dollar-quoted PG blocks, nested comments, escaped quotes, and double-quoted identifiers
      refute SafeMode.classify_sql("DO $$ BEGIN DELETE FROM users; END $$;").read_only?
      assert SafeMode.classify_sql("SELECT $$hello; DELETE FROM users;$$ AS msg;").read_only?
      assert SafeMode.classify_sql("SELECT $tag$DROP TABLE x;$tag$ AS lit;").read_only?

      assert SafeMode.classify_sql("/* outer /* DROP TABLE users; */ still comment */ SELECT 1").read_only?

      assert SafeMode.classify_sql("SELECT 'it''s; DELETE FROM users' AS txt").read_only?
      assert SafeMode.classify_sql(~s(SELECT "delete" FROM audit_log)).read_only?

      # MySQL backtick identifiers must not trigger false DDL warnings or split statements
      bt = SafeMode.classify_sql("SELECT `drop`, `a;b` FROM t")
      assert bt.read_only?
      refute bt.destructive?
      assert length(SafeMode.scan_statements("SELECT `a;b` FROM t")) == 1

      # EXPLAIN ANALYZE on non-read-only SQL must be blocked in read-only mode
      assert SafeMode.classify_sql("EXPLAIN DELETE FROM users WHERE id = 1").read_only?
      exp_del = SafeMode.classify_sql("EXPLAIN ANALYZE DELETE FROM users")
      refute exp_del.read_only?
      assert exp_del.destructive?
      exp_pg = SafeMode.classify_sql("EXPLAIN (ANALYZE, BUFFERS) UPDATE users SET a = 1")
      refute exp_pg.read_only?

      # Mutating SQLite PRAGMAs must not pass as read-only
      refute SafeMode.classify_sql("PRAGMA foreign_keys = OFF").read_only?
      refute SafeMode.classify_sql("PRAGMA wal_checkpoint(FULL)").read_only?
      assert SafeMode.classify_sql("PRAGMA table_info('users')").read_only?
      assert SafeMode.classify_sql("PRAGMA foreign_key_list(orders)").read_only?

      # Qualified and quoted CTE UPDATE targets must be caught
      refute SafeMode.classify_sql("WITH x AS (SELECT 1) UPDATE public.users SET a = 1").read_only?

      refute SafeMode.classify_sql(~s|WITH x AS (SELECT 1) UPDATE "public"."users" SET a = 1|).read_only?

      refute SafeMode.classify_sql("WITH x AS (SELECT 1) UPDATE `app`.`users` SET a = 1").read_only?
    end

    test "enforces :unrestricted, :confirm_writes, :read_only, and force_read_only" do
      unrestricted = %ConnectionProfile{
        id: "u1",
        name: "U",
        driver: :sqlite,
        options: %{safety_mode: :unrestricted}
      }

      confirm = %ConnectionProfile{
        id: "c1",
        name: "C",
        driver: :sqlite,
        options: %{safety_mode: :confirm_writes}
      }

      ro = %ConnectionProfile{
        id: "r1",
        name: "R",
        driver: :sqlite,
        options: %{safety_mode: :read_only}
      }

      assert :ok == SafeMode.check_sql(unrestricted, "DELETE FROM t WHERE id = 1")
      assert :ok == SafeMode.check_sql(confirm, "SELECT * FROM t")
      assert {:confirm, _} = SafeMode.check_sql(confirm, "UPDATE t SET a = 1 WHERE id = 2")

      assert :ok ==
               SafeMode.check_sql(confirm, "UPDATE t SET a = 1 WHERE id = 2", confirmed: true)

      assert {:error, {:safe_mode_blocked, _}} =
               SafeMode.check_sql(ro, "INSERT INTO t VALUES (1)", confirmed: true)

      assert {:error, {:safe_mode_blocked, _}} =
               SafeMode.check_sql(unrestricted, "DROP TABLE t", force_read_only: true)

      assert {:confirm, _} = SafeMode.check_mutation(confirm)
      assert {:error, {:safe_mode_blocked, _}} = SafeMode.check_mutation(ro, confirmed: true)
    end
  end

  describe "QueryService & SchemaService & Control Channel" do
    test "executes queries, EXPLAIN QUERY PLAN, schema inspection, and multi-DB fan-out on real SQLite files" do
      tmp_a =
        Path.join(System.tmp_dir!(), "strata_fanout_a_#{System.unique_integer([:positive])}.db")

      tmp_b =
        Path.join(System.tmp_dir!(), "strata_fanout_b_#{System.unique_integer([:positive])}.db")

      on_exit(fn ->
        _ = ConnectionSupervisor.stop_worker("fan_a")
        _ = ConnectionSupervisor.stop_worker("fan_b")
        File.rm(tmp_a)
        File.rm(tmp_b)
      end)

      prof_a = %ConnectionProfile{id: "fan_a", name: "Shard A", driver: :sqlite, database: tmp_a}
      prof_b = %ConnectionProfile{id: "fan_b", name: "Shard B", driver: :sqlite, database: tmp_b}

      assert ConnectionWorker.control_channel_supported?(prof_a)

      refute ConnectionWorker.control_channel_supported?(%ConnectionProfile{
               id: "mem",
               driver: :sqlite,
               database: ":memory:"
             })

      {:ok, _} =
        QueryService.execute(
          prof_a,
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, region TEXT, total INTEGER)"
        )

      {:ok, _} =
        QueryService.execute(prof_a, "INSERT INTO orders (region, total) VALUES ('apac', 120)")

      {:ok, _} =
        QueryService.execute(
          prof_b,
          "CREATE TABLE orders (id INTEGER PRIMARY KEY, region TEXT, total INTEGER)"
        )

      {:ok, _} =
        QueryService.execute(prof_b, "INSERT INTO orders (region, total) VALUES ('eu', 240)")

      {:ok, tables} = SchemaService.list_tables(prof_a)
      assert Enum.any?(tables, &(&1.table == "orders"))

      {:ok, desc} = SchemaService.describe_table(prof_a, "orders")
      assert "id" in desc.primary_keys

      {:ok, explain} = QueryService.explain(prof_a, "SELECT * FROM orders WHERE id = 1")
      assert explain.rows != []
      assert String.contains?(explain.explain_sql, "EXPLAIN QUERY PLAN")

      {:ok, fan_res} = QueryService.fan_out([prof_a, prof_b], "SELECT region, total FROM orders")
      assert length(fan_res) == 2
      assert Enum.all?(fan_res, &(&1.status == :ok))
      assert Enum.map(fan_res, & &1.rows) == [[["apac", 120]], [["eu", 240]]]

      assert {:error, {:safe_mode_blocked, _}} =
               QueryService.fan_out([prof_a, prof_b], "DELETE FROM orders")

      # Multi-statement sequential script returns final SELECT result and reports failing index
      {:ok, multi} =
        QueryService.execute_paginated(
          prof_a,
          "INSERT INTO orders (region, total) VALUES ('us', 300); SELECT COUNT(*) AS cnt FROM orders;"
        )

      assert multi.columns == ["cnt"]
      assert multi.rows == [[2]]

      # Trailing SELECT in multi-statement scripts is paginated when using execute_paginated/3
      {:ok, paged_multi} =
        QueryService.execute_paginated(
          prof_a,
          "INSERT INTO orders (region, total) VALUES ('na', 400); SELECT region, total FROM orders;",
          1
        )

      assert paged_multi.columns == ["region", "total"]
      assert length(paged_multi.rows) == 1
      assert paged_multi.has_more == true

      assert {:error, err_msg} =
               QueryService.execute_paginated(prof_a, "SELECT 1; SELECT * FROM nope_missing;")

      assert err_msg =~ "Statement 2/2 failed"
    end
  end

  describe "ETS Zero-Copy Tab Grid" do
    test "stores, slices, appends, sorts, and deletes chunked ETS grid cleanly" do
      rows = for i <- 1..300, do: [i, "user_#{i}"]
      assert 300 == DataStore.put_tab_grid("tab_big", ["id", "name"], rows)

      grid =
        DataGrid.new(["id", "name"], Enum.take(rows, 50),
          ets_tab_id: "tab_big",
          ets_row_count: 300,
          has_more: true
        )

      assert DataGrid.base_row_count(grid) == 300
      assert DataGrid.effective_row_at(grid, 299) == [300, "user_300"]

      assert DataGrid.effective_rows_slice(grid, 198, 4) == [
               [199, "user_199"],
               [200, "user_200"],
               [201, "user_201"],
               [202, "user_202"]
             ]

      appended = DataGrid.append_rows(grid, [[301, "user_301"], [302, "user_302"]], false)
      assert DataGrid.base_row_count(appended) == 302
      assert DataGrid.effective_row_at(appended, 301) == [302, "user_302"]

      sorted = appended |> Map.put(:sort_by, {"id", :desc}) |> DataGrid.sort_rows_in_memory()
      assert DataGrid.effective_row_at(sorted, 0) == [302, "user_302"]
      assert length(DataGrid.effective_rows(sorted)) == 302

      :ok = DataStore.delete_tab_grid("tab_big")
      assert :miss == DataStore.get_tab_grid_rows("tab_big")
    end

    test "auto-promotes in-memory DataGrid into ETS on append beyond threshold and preserves cell edits" do
      p1 = for i <- 1..100, do: [i, "row_#{i}"]
      p2 = for i <- 101..200, do: [i, "row_#{i}"]
      p3 = for i <- 201..260, do: [i, "row_#{i}"]

      grid =
        DataGrid.new(["id", "name"], p1, has_more: true)
        |> DataGrid.maybe_promote_to_ets("tab_promo")

      assert is_nil(grid.ets_tab_id)

      grid =
        grid
        |> DataGrid.append_rows(p2, true)
        |> DataGrid.maybe_promote_to_ets("tab_promo")

      assert is_nil(grid.ets_tab_id)

      grid =
        grid
        |> DataGrid.append_rows(p3, false)
        |> DataGrid.maybe_promote_to_ets("tab_promo")

      assert grid.ets_tab_id == "tab_promo"
      assert length(grid.rows) == 50
      assert grid.rows_tuple == nil
      assert DataGrid.base_row_count(grid) == 260
      assert DataGrid.effective_row_at(grid, 249) == [250, "row_250"]

      edited = DataGrid.stage_cell_edit(grid, 249, 1, "changed_250")
      assert edited.pending_edits[{249, 1}] == %{orig: "row_250", new: "changed_250"}
      assert DataGrid.effective_row_at(edited, 249) == [250, "changed_250"]

      reverted = DataGrid.revert_staged_changes(edited)
      assert DataGrid.dirty_count(reverted) == 0
      assert DataGrid.base_row_count(reverted) == 260

      :ok = DataStore.delete_tab_grid("tab_promo")
    end
  end

  describe "ConnectionWorker control channel & cancel guards" do
    test "control_channel_supported?/1 distinguishes file-backed vs :memory: SQLite and network drivers" do
      mem = %ConnectionProfile{id: "c_mem", name: "Mem", driver: :sqlite, database: ":memory:"}

      file_sq = %ConnectionProfile{
        id: "c_file",
        name: "File",
        driver: :sqlite,
        database: "/tmp/x.db"
      }

      pg = %ConnectionProfile{
        id: "c_pg",
        name: "PG",
        driver: :postgres,
        host: "localhost",
        port: 5432
      }

      my = %ConnectionProfile{
        id: "c_my",
        name: "My",
        driver: :mysql,
        host: "localhost",
        port: 3306
      }

      refute ConnectionWorker.control_channel_supported?(mem)
      assert ConnectionWorker.control_channel_supported?(file_sq)
      assert ConnectionWorker.control_channel_supported?(pg)
      assert ConnectionWorker.control_channel_supported?(my)
    end

    test "cancel_active_query/1 enforces driver/pid guards and stop_worker/1 clears backend_pid" do
      db_path =
        Path.join(System.tmp_dir!(), "strata_cancel_#{System.unique_integer([:positive])}.db")

      sq_prof = %ConnectionProfile{
        id: "cancel_sq",
        name: "Cancel SQ",
        driver: :sqlite,
        database: db_path
      }

      pg_prof = %ConnectionProfile{
        id: "cancel_pg",
        name: "Cancel PG",
        driver: :postgres,
        host: "127.0.0.1",
        port: 5432
      }

      on_exit(fn ->
        _ = ConnectionSupervisor.stop_worker("cancel_sq")
        DataStore.delete_backend_pid("cancel_sq")
        DataStore.delete_backend_pid("cancel_pg")
        File.rm(db_path)
      end)

      DataStore.put_backend_pid("cancel_sq", 4242)
      assert {:error, :cancel_not_supported} = ConnectionWorker.cancel_active_query(sq_prof)
      assert {:error, :cancel_not_supported} = ConnectionWorker.cancel_active_query(pg_prof)

      {:ok, _worker} = ConnectionSupervisor.get_or_start_worker(sq_prof)
      DataStore.put_backend_pid("cancel_sq", 9001)
      assert DataStore.get_backend_pid("cancel_sq") == 9001

      assert :ok = ConnectionSupervisor.stop_worker("cancel_sq")
      assert DataStore.get_backend_pid("cancel_sq") == nil
    end
  end
end
