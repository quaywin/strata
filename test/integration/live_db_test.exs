defmodule Strata.Integration.LiveDBTest do
  @moduledoc """
  Opt-in live integration tests covering PostgreSQL, MySQL 8.4, and OpenSSH tunneling.

  Run with:
      docker compose -f docker-compose.test.yml up -d --wait
      mix test --include integration
  """
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Strata.{
    ConnectionProfile,
    ConnectionSupervisor,
    ConnectionWorker,
    QueryBuilder,
    SchemaInspector
  }

  alias Strata.Core.{QueryService, SafeMode}
  alias Strata.UI.Components.ExportModal

  defp pg_profile(opts \\ []) do
    struct(
      %ConnectionProfile{
        id: "int_pg_#{System.unique_integer([:positive])}",
        name: "Integration PG",
        driver: :postgres,
        host: System.get_env("STRATA_TEST_PG_HOST", "127.0.0.1"),
        port: String.to_integer(System.get_env("STRATA_TEST_PG_PORT", "55432")),
        database: System.get_env("STRATA_TEST_PG_DB", "strata_test"),
        username: System.get_env("STRATA_TEST_PG_USER", "strata"),
        password: System.get_env("STRATA_TEST_PG_PASSWORD", "strata_test_password"),
        options: %{ssl_mode: :disable, query_timeout: 15_000}
      },
      opts
    )
  end

  defp mysql_profile(opts) do
    struct(
      %ConnectionProfile{
        id: "int_my_#{System.unique_integer([:positive])}",
        name: "Integration MySQL",
        driver: :mysql,
        host: System.get_env("STRATA_TEST_MYSQL_HOST", "127.0.0.1"),
        port: String.to_integer(System.get_env("STRATA_TEST_MYSQL_PORT", "53306")),
        database: System.get_env("STRATA_TEST_MYSQL_DB", "strata_db_a"),
        username: System.get_env("STRATA_TEST_MYSQL_USER", "root"),
        password: System.get_env("STRATA_TEST_MYSQL_PASSWORD", "strata_test_password"),
        options: %{ssl_mode: :disable, query_timeout: 15_000}
      },
      opts
    )
  end

  test "PostgreSQL: DDL/DML nil columns, matview, multi-statement, typed CRUD, duplicate-col pagination, and export" do
    prof = pg_profile()
    on_exit(fn -> ConnectionSupervisor.stop_worker(prof.id) end)

    assert {:ok, %{server_version: "PostgreSQL" <> _}} = ConnectionWorker.probe_connection(prof)

    setup_sql = """
    DROP MATERIALIZED VIEW IF EXISTS strata_items_mv;
    DROP TABLE IF EXISTS strata_items;
    CREATE TABLE strata_items (
      id UUID PRIMARY KEY,
      qty INTEGER NOT NULL,
      price NUMERIC(10, 2),
      active BOOLEAN DEFAULT true,
      meta JSONB,
      created_on DATE
    );
    CREATE MATERIALIZED VIEW strata_items_mv AS SELECT id, qty FROM strata_items;
    """

    assert {:ok, %{columns: [], rows: [], num_rows: _}} =
             QueryService.execute(prof, setup_sql, paginate: false)

    uuid_str = "01020304-0506-0708-090a-0b0c0d0e0f10"
    uuid_bin = QueryBuilder.coerce_value(uuid_str, nil, "uuid", driver: :postgres)
    dec_val = QueryBuilder.coerce_value("19.99", nil, "numeric", driver: :postgres)
    date_val = QueryBuilder.coerce_value("2026-12-25", nil, "date", driver: :postgres)
    meta_val = QueryBuilder.coerce_value(~s({"tier":"pro"}), nil, "jsonb", driver: :postgres)

    assert {:ok, 1} =
             ConnectionWorker.execute_transaction_for_profile(prof, [
               {
                 "INSERT INTO strata_items (id, qty, price, active, meta, created_on) VALUES ($1, $2, $3, $4, $5, $6)",
                 [uuid_bin, 5, dec_val, true, meta_val, date_val]
               }
             ])

    # Materialized view appears in Sidebar tree
    tree = SchemaInspector.fetch_tree_nodes(prof, expanded?: true)

    all_labels =
      tree.children
      |> Enum.flat_map(fn
        %{type: :schema, children: ch} -> Enum.map(ch, & &1.label)
        %{label: lbl} -> [lbl]
      end)

    assert "strata_items" in all_labels
    assert "strata_items_mv" in all_labels

    # SafeMode blocks EXPLAIN ANALYZE DELETE in read-only mode
    ro_prof = %{prof | options: Map.put(prof.options, :safety_mode, :read_only)}

    assert {:error, {:safe_mode_blocked, _}} =
             SafeMode.check_sql(ro_prof, "EXPLAIN ANALYZE DELETE FROM strata_items")

    # Duplicate column name join fails cleanly without unbounded double-run
    assert {:error, msg} =
             QueryService.execute_paginated(
               prof,
               "SELECT a.id, b.id FROM strata_items a JOIN strata_items b ON a.id = b.id"
             )

    assert msg =~ "duplicate column"

    # CSV/JSON/SQL export handles UUID + JSONB + Date cleanly
    {:ok, %{columns: cols, rows: rows}} =
      QueryService.execute(prof, "SELECT id, qty, meta, created_on FROM strata_items")

    csv = ExportModal.format_export(ExportModal.new(format: :csv), cols, rows)
    assert csv =~ uuid_str

    json =
      ExportModal.format_export(ExportModal.new(format: :json), cols, rows) |> Jason.decode!()

    assert [%{"id" => ^uuid_str}] = json

    assert {:ok, _} =
             QueryService.execute(
               prof,
               "DROP MATERIALIZED VIEW strata_items_mv; DROP TABLE strata_items;",
               paginate: false
             )
  end

  test "MySQL: multi-DB browsing, DDL/DML nil columns, text-protocol fallback, and reserved table quoting" do
    prof = mysql_profile(database: "")
    on_exit(fn -> ConnectionSupervisor.stop_worker(prof.id) end)

    assert {:ok, %{server_version: _}} = ConnectionWorker.probe_connection(prof)

    assert {:ok, _} =
             QueryService.execute(
               prof,
               "CREATE DATABASE IF NOT EXISTS strata_db_b; CREATE TABLE IF NOT EXISTS strata_db_b.`order` (id INT PRIMARY KEY, note VARCHAR(50));",
               paginate: false
             )

    assert {:ok, %{columns: [], num_rows: _}} =
             QueryService.execute(
               prof,
               "INSERT INTO strata_db_b.`order` (id, note) VALUES (1, 'ok') ON DUPLICATE KEY UPDATE note = 'ok';",
               paginate: false
             )

    # ER_UNSUPPORTED_PS command falls back cleanly to query_type: :text
    assert {:ok, _} = QueryService.execute(prof, "SET @strata_var = 42", paginate: false)

    tree = SchemaInspector.fetch_tree_nodes(prof, expanded?: true)
    schema_labels = Enum.map(tree.children, & &1.label)
    assert "strata_db_a" in schema_labels
    assert "strata_db_b" in schema_labels

    sql =
      ExportModal.format_export(
        ExportModal.new(format: :sql),
        ["id", "note"],
        [[1, "ok"]],
        table_name: "order",
        schema: "strata_db_b",
        driver: :mysql
      )

    assert sql == "INSERT INTO `strata_db_b`.`order` (`id`, `note`) VALUES (1, 'ok');\n"

    assert {:ok, _} =
             QueryService.execute(prof, "DROP DATABASE IF EXISTS strata_db_b;", paginate: false)
  end

  test "SSH tunnel connects to PostgreSQL through OpenSSH container" do
    prof =
      pg_profile(
        host: "postgres",
        port: 5432,
        ssh: %{
          host: System.get_env("STRATA_TEST_SSH_HOST", "127.0.0.1"),
          port: String.to_integer(System.get_env("STRATA_TEST_SSH_PORT", "52222")),
          username: System.get_env("STRATA_TEST_SSH_USER", "strata"),
          password: System.get_env("STRATA_TEST_SSH_PASSWORD", "strata_ssh_password"),
          identity_file: ""
        }
      )

    on_exit(fn -> ConnectionSupervisor.stop_worker(prof.id) end)

    assert {:ok, %{ssh?: true, server_version: "PostgreSQL" <> _}} =
             ConnectionWorker.probe_connection(prof)

    assert {:ok, %{rows: [[1]]}} = ConnectionWorker.execute_query_for_profile(prof, "SELECT 1")
  end
end
