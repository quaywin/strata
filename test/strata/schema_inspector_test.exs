defmodule Strata.SchemaInspectorTest do
  use ExUnit.Case, async: false

  alias Strata.{ConnectionProfile, ConnectionWorker, SchemaInspector}

  test "fetch_table_schema/3 inspects columns, defaults, primary keys, and foreign keys on SQLite" do
    profile = %ConnectionProfile{
      id: "schema_sqlite_#{System.unique_integer([:positive])}",
      name: "Schema SQLite",
      driver: :sqlite,
      database: ":memory:"
    }

    {:ok, worker} = ConnectionWorker.start_link(profile)
    on_exit(fn -> ConnectionWorker.stop(worker) end)

    assert {:ok, _} =
             ConnectionWorker.execute_query(
               worker,
               "CREATE TABLE teams (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"
             )

    assert {:ok, _} =
             ConnectionWorker.execute_query(
               worker,
               """
               CREATE TABLE members (
                 id INTEGER PRIMARY KEY,
                 team_id INTEGER REFERENCES teams(id),
                 email TEXT NOT NULL,
                 role TEXT DEFAULT 'member'
               )
               """
             )

    assert {:ok, schema_info} =
             SchemaInspector.fetch_table_schema(worker, "members", driver: :sqlite)

    assert schema_info.columns == ["Column", "Type", "Nullable", "Default", "Key", "Extra"]
    assert schema_info.primary_keys == ["id"]

    assert [
             ["id", "INTEGER", "YES", nil, "PRI", ""],
             ["team_id", "INTEGER", "YES", nil, "FK", "-> teams(id)"],
             ["email", "TEXT", "NO", nil, "", ""],
             ["role", "TEXT", "YES", "'member'", "", ""]
           ] = schema_info.rows
  end

  test "fetch_tree_nodes distinguishes tables and views cleanly on SQLite" do
    db_path =
      Path.join(System.tmp_dir!(), "strata_tree_#{System.unique_integer([:positive])}.sqlite")

    on_exit(fn -> File.rm(db_path) end)

    profile = %ConnectionProfile{
      id: "tree_sqlite_#{System.unique_integer([:positive])}",
      name: "Tree SQLite",
      driver: :sqlite,
      database: db_path
    }

    assert {:ok, _} =
             ConnectionWorker.execute_query_for_profile(
               profile,
               "CREATE TABLE users (id INTEGER PRIMARY KEY)"
             )

    assert {:ok, _} =
             ConnectionWorker.execute_query_for_profile(
               profile,
               "CREATE VIEW active_users AS SELECT id FROM users"
             )

    tree = SchemaInspector.fetch_tree_nodes(profile)

    # Single-schema database flattens tables & views directly under connection while preserving :schema metadata
    assert [
             %{label: "users", type: :table, schema: "main"},
             %{label: "active_users", type: :view, schema: "main"}
           ] = tree.children
  end

  test "build_tree_children groups into schema folders only when >= 2 schemas exist" do
    multi =
      SchemaInspector.build_tree_children("p1", [
        {"analytics", [{"events", :table}]},
        {"public", [{"users", :table}]}
      ])

    assert [
             %{
               label: "analytics",
               type: :schema,
               expanded?: false,
               children: [%{label: "events"}]
             },
             %{label: "public", type: :schema, expanded?: true, children: [%{label: "users"}]}
           ] = multi
  end

  test "system_schema?/1 filters out pg_temp* and pg_toast_temp* schemas while keeping user schemas" do
    assert SchemaInspector.system_schema?("pg_temp_1")
    assert SchemaInspector.system_schema?("pg_temp4")
    assert SchemaInspector.system_schema?("pg_toast_temp_2")
    assert SchemaInspector.system_schema?("pg_catalog")
    assert SchemaInspector.system_schema?("information_schema")
    refute SchemaInspector.system_schema?("public")
    refute SchemaInspector.system_schema?("analytics")
  end

  test "connection_label formats leading driver icon, name - host or ssh host, and trailing ssh icon" do
    pg = %ConnectionProfile{
      id: "c1",
      name: "Prod",
      driver: :postgres,
      host: "10.0.1.50",
      database: "ecommerce_prod"
    }

    assert SchemaInspector.connection_label(pg) == "🐘 Prod - 10.0.1.50"

    my_ssh = %ConnectionProfile{
      id: "c2",
      name: "Staging",
      driver: :mysql,
      host: "127.0.0.1",
      ssh: %{host: "bastion.staging.internal", port: 22}
    }

    assert SchemaInspector.connection_label(my_ssh) ==
             "🐬 Staging - bastion.staging.internal 🔑"

    ssh_id = "ssh_test_#{System.unique_integer([:positive])}"
    on_exit(fn -> Strata.SSHProfileStore.delete_profile(ssh_id) end)

    :ok =
      Strata.SSHProfileStore.put_profile(%Strata.SSHProfile{
        id: ssh_id,
        name: "Jump",
        host: "jump.prod.example.com",
        port: 22,
        username: "ops"
      })

    pg_ssh_prof = %ConnectionProfile{
      id: "c2b",
      name: "Analytics",
      driver: :postgres,
      host: "127.0.0.1",
      ssh_profile_id: ssh_id
    }

    assert SchemaInspector.connection_label(pg_ssh_prof) ==
             "🐘 Analytics - jump.prod.example.com 🔑"

    sq = %ConnectionProfile{
      id: "c3",
      name: "Local",
      driver: :sqlite,
      database: "/tmp/orders.sqlite"
    }

    assert SchemaInspector.connection_label(sq) == "🪶 Local - orders.sqlite"

    sq_same = %ConnectionProfile{
      id: "c4",
      name: "orders.sqlite",
      driver: :sqlite,
      database: "/tmp/orders.sqlite"
    }

    assert SchemaInspector.connection_label(sq_same) == "🪶 orders.sqlite"
  end

  test "fetch_fallback_nodes formats exception structs cleanly instead of raw inspect" do
    profile = %ConnectionProfile{id: "c_err", name: "PG", driver: :postgres}

    err = %DBConnection.ConnectionError{
      message: "tcp connect (127.0.0.1:5432): connection refused"
    }

    tree = SchemaInspector.fetch_fallback_nodes(profile, err)

    assert [%{label: "(Offline: tcp connect (127.0.0.1:5432): connection refused)"}] =
             tree.children
  end

  defmodule FakeWorker do
    use GenServer

    def start_link({driver, handler_fn}),
      do: GenServer.start_link(__MODULE__, {driver, handler_fn})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:get_driver, _from, {driver, _} = state) do
      {:reply, driver, state}
    end

    @impl true
    def handle_call({:execute_query, sql, params}, _from, {_driver, handler_fn} = state) do
      {:reply, handler_fn.(sql, params), state}
    end
  end

  test "fetch_table_schema/3 and fetch_schema_graph/2 extract Postgres FK metadata via mock worker" do
    {:ok, worker} =
      FakeWorker.start_link(
        {:postgres,
         fn sql, params ->
           cond do
             String.contains?(sql, "pg_catalog.pg_attrdef") and
               String.contains?(sql, "cl.relkind IN ('r', 'p', 'v', 'm')") and
                 String.contains?(sql, "$1") ->
               assert params == ["app", "orders"]

               {:ok,
                %{
                  columns: [
                    "column_name",
                    "data_type",
                    "is_nullable",
                    "column_default",
                    "key_type"
                  ],
                  rows: [
                    ["id", "uuid", "NO", "gen_random_uuid()", "PRI"],
                    ["user_id", "uuid", "NO", nil, "FK"]
                  ]
                }}

             String.contains?(sql, "c.contype = 'f'") and String.contains?(sql, "$1") and
                 length(params) == 2 ->
               assert params == ["app", "orders"]

               {:ok,
                %{
                  columns: ["column_name", "ref_schema", "ref_table", "ref_column"],
                  rows: [["user_id", "auth", "users", "id"]]
                }}

             String.contains?(sql, "WITH target_tables AS") and
                 String.contains?(sql, "pg_catalog.pg_attribute") ->
               {:ok,
                %{
                  columns: ["table_schema", "table_name", "column_name", "data_type"],
                  rows: [
                    ["auth", "users", "id", "uuid"],
                    ["app", "orders", "id", "uuid"],
                    ["app", "orders", "user_id", "uuid"]
                  ]
                }}

             String.contains?(sql, "c.contype = 'p'") ->
               {:ok, %{columns: [], rows: [["auth", "users", "id"], ["app", "orders", "id"]]}}

             String.contains?(sql, "c.contype = 'f'") ->
               {:ok,
                %{
                  columns: [],
                  rows: [["app", "orders", "user_id", "auth", "users", "id"]]
                }}

             true ->
               {:error, :unexpected_query}
           end
         end}
      )

    on_exit(fn -> if Process.alive?(worker), do: GenServer.stop(worker) end)

    assert {:ok, schema_info} =
             SchemaInspector.fetch_table_schema(worker, "orders",
               driver: :postgres,
               schema: "app"
             )

    assert schema_info.primary_keys == ["id"]
    assert %{schema: "auth", table: "users", column: "id"} = schema_info.foreign_keys["user_id"]
    fk_row = Enum.find(schema_info.rows, &(hd(&1) == "user_id"))
    assert Enum.at(fk_row, 5) == "-> auth.users(id)"

    assert {:ok, graph} = SchemaInspector.fetch_schema_graph(worker, driver: :postgres)
    assert length(graph.nodes) == 2

    assert [
             %{
               from: "app.orders",
               to: "auth.users",
               from_col: "user_id",
               to_col: "id"
             }
           ] = graph.edges
  end

  test "fetch_table_schema/3 and fetch_schema_graph/2 extract MySQL FK metadata via mock worker" do
    {:ok, worker} =
      FakeWorker.start_link(
        {:mysql,
         fn sql, params ->
           cond do
             String.contains?(sql, "SELECT COLUMN_NAME, COLUMN_TYPE") ->
               assert params == ["shop", "orders"]

               {:ok,
                %{
                  columns: [],
                  rows: [
                    ["id", "bigint", "NO", nil, "PRI", "auto_increment"],
                    ["user_id", "bigint", "NO", nil, "MUL", ""]
                  ]
                }}

             String.contains?(sql, "REFERENCED_TABLE_NAME IS NOT NULL") and length(params) == 2 ->
               assert params == ["shop", "orders"]

               {:ok,
                %{
                  columns: [],
                  rows: [["user_id", "shop", "users", "id"]]
                }}

             String.contains?(sql, "JOIN information_schema.tables t") ->
               {:ok,
                %{
                  columns: [],
                  rows: [
                    ["shop", "users", "id", "bigint", "PRI"],
                    ["shop", "orders", "id", "bigint", "PRI"],
                    ["shop", "orders", "user_id", "bigint", "MUL"]
                  ]
                }}

             String.contains?(sql, "REFERENCED_TABLE_NAME IS NOT NULL") ->
               {:ok,
                %{
                  columns: [],
                  rows: [["shop", "orders", "user_id", "shop", "users", "id"]]
                }}

             true ->
               {:error, :unexpected_query}
           end
         end}
      )

    on_exit(fn -> if Process.alive?(worker), do: GenServer.stop(worker) end)

    assert {:ok, schema_info} =
             SchemaInspector.fetch_table_schema(worker, "orders", driver: :mysql, schema: "shop")

    assert schema_info.primary_keys == ["id"]
    assert %{schema: "shop", table: "users", column: "id"} = schema_info.foreign_keys["user_id"]
    fk_row = Enum.find(schema_info.rows, &(hd(&1) == "user_id"))
    assert Enum.at(fk_row, 5) == "-> users(id)"

    assert {:ok, graph} = SchemaInspector.fetch_schema_graph(worker, driver: :mysql)
    assert length(graph.nodes) == 2

    assert [
             %{
               from: "shop.orders",
               to: "shop.users",
               from_col: "user_id",
               to_col: "id"
             }
           ] = graph.edges
  end

  test "SQLite FK omits target column resolves to referenced PK and max_tables drops dangling edges" do
    tmp_dir = Path.join(System.tmp_dir!(), "strata_sq_fk_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    db_path = Path.join(tmp_dir, "fk_omit.sqlite3")
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    {:ok, conn} = Exqlite.Sqlite3.open(db_path)
    :ok = Exqlite.Sqlite3.execute(conn, "CREATE TABLE accounts (acct_id INTEGER PRIMARY KEY);")

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE invoices (id INTEGER PRIMARY KEY, acct_id INTEGER REFERENCES accounts);"
      )

    :ok = Exqlite.Sqlite3.close(conn)

    profile = %ConnectionProfile{
      id: "sq_omit_#{System.unique_integer([:positive])}",
      name: "OmitCol",
      driver: :sqlite,
      database: db_path
    }

    on_exit(fn -> Strata.ConnectionSupervisor.stop_worker(profile.id) end)

    assert {:ok, info} = SchemaInspector.fetch_table_schema(profile, "invoices")
    assert %{table: "accounts", column: "acct_id"} = info.foreign_keys["acct_id"]

    assert {:ok, truncated} = SchemaInspector.fetch_schema_graph(profile, max_tables: 1)
    assert length(truncated.nodes) == 1
    assert truncated.edges == []
  end
end
