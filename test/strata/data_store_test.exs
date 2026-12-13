defmodule Strata.DataStoreTest do
  use ExUnit.Case
  alias Strata.DataStore

  setup do
    DataStore.clear()
    :ok
  end

  test "stores query result set and retrieves paginated rows" do
    columns = ["id", "email"]
    rows = [["1", "a@b.com"], ["2", "c@d.com"]]

    DataStore.put_result_set("tab1", columns, rows, 15)
    assert {^columns, [["1", "a@b.com"]], 2, 15} = DataStore.get_page("tab1", 1, 1)
    assert {^columns, [["2", "c@d.com"]], 2, 15} = DataStore.get_page("tab1", 2, 1)
    assert {^columns, [], 2, 15} = DataStore.get_page("tab1", 3, 1)
  end

  test "handles default total_rows and empty tab" do
    columns = ["id", "name"]
    rows = [["1", "Alice"], ["2", "Bob"], ["3", "Charlie"]]

    DataStore.put_result_set("tab2", columns, rows)
    assert {^columns, [["1", "Alice"], ["2", "Bob"]], 3, 3} = DataStore.get_page("tab2", 1, 2)

    assert {[], [], 0, 0} = DataStore.get_page("non_existent_tab", 1, 10)
  end

  test "caches, appends, and invalidates connection-scoped table data" do
    cols = ["id", "name"]
    rows = [[1, "Alice"], [2, "Bob"]]

    assert :miss = DataStore.get_table_cache("conn_a", nil, "users")
    assert :ok = DataStore.put_table_cache("conn_a", nil, "users", cols, rows, true)

    assert {:ok, entry} = DataStore.get_table_cache("conn_a", nil, "users")
    assert entry.columns == cols
    assert entry.rows == rows
    assert entry.has_more == true

    # Different connection ID is isolated
    assert :miss = DataStore.get_table_cache("conn_b", nil, "users")

    # Append deduplicates existing rows
    assert :ok =
             DataStore.append_table_cache(
               "conn_a",
               nil,
               "users",
               [[2, "Bob"], [3, "Charlie"]],
               false
             )

    assert {:ok, updated} = DataStore.get_table_cache("conn_a", nil, "users")
    assert updated.rows == [[1, "Alice"], [2, "Bob"], [3, "Charlie"]]
    assert updated.has_more == false

    # Invalidate single table
    assert :ok = DataStore.invalidate_table_cache("conn_a", nil, "users")
    assert :miss = DataStore.get_table_cache("conn_a", nil, "users")
  end

  test "caches and invalidates schema metadata" do
    schema_info = %{columns: ["Column", "Type"], rows: [["id", "INTEGER"]], primary_keys: ["id"]}
    assert :miss = DataStore.get_schema_cache("conn_s", "public", "users")
    assert :ok = DataStore.put_schema_cache("conn_s", "public", "users", schema_info)
    assert {:ok, ^schema_info} = DataStore.get_schema_cache("conn_s", "public", "users")

    assert :ok = DataStore.invalidate_table_cache("conn_s", "public", "users")
    assert :miss = DataStore.get_schema_cache("conn_s", "public", "users")
  end

  test "tracks monotonic columns_version and isolates cached_columns per connection" do
    v0 = DataStore.columns_version("conn_1")
    :ok = DataStore.put_columns_cache("conn_1", "public", "users", ["id", "email"])
    v1 = DataStore.columns_version("conn_1")
    assert v1 > v0

    :ok = DataStore.put_columns_cache("conn_2", "public", "orders", ["id", "total"])
    assert DataStore.cached_columns("conn_1") == %{"users" => ["id", "email"]}
    assert DataStore.cached_columns("conn_2") == %{"orders" => ["id", "total"]}

    :ok = DataStore.invalidate_table_cache("conn_1", "public", "users")
    assert DataStore.columns_version("conn_1") > v1
    assert DataStore.cached_columns("conn_1") == %{}
    assert DataStore.cached_columns("conn_2") == %{"orders" => ["id", "total"]}
  end

  test "append_tab_grid deduplicates overlapping rows against tail window" do
    tab_id = "dedup_tab_#{System.unique_integer([:positive])}"
    initial = Enum.map(1..70, fn i -> [i, "row_#{i}"] end)
    assert 70 == DataStore.put_tab_grid(tab_id, ["id", "name"], initial)

    # Mix duplicates from tail chunks (69, 70) and unique rows (71, 72)
    assert {:ok, 72} =
             DataStore.append_tab_grid(tab_id, [
               [69, "row_69"],
               [70, "row_70"],
               [71, "row_71"],
               [72, "row_72"]
             ])

    assert {:ok, rows} = DataStore.get_tab_grid_rows(tab_id)
    assert length(rows) == 72

    assert DataStore.get_tab_grid_slice(tab_id, 69, 3) == [
             [70, "row_70"],
             [71, "row_71"],
             [72, "row_72"]
           ]
  end

  test "schema_graph_cache isolates distinct opts and invalidates on connection clear" do
    g_all = %{nodes: [%{id: "a"}], edges: []}
    g_auth = %{nodes: [%{id: "b"}], edges: []}

    :ok = DataStore.put_schema_graph_cache("conn_g", g_all)
    :ok = DataStore.put_schema_graph_cache("conn_g", g_auth, schema: "auth", max_tables: 10)

    assert {:ok, ^g_all} = DataStore.get_schema_graph_cache("conn_g")

    assert {:ok, ^g_auth} =
             DataStore.get_schema_graph_cache("conn_g", schema: "auth", max_tables: 10)

    assert :miss = DataStore.get_schema_graph_cache("conn_g", schema: "public")

    :ok = DataStore.invalidate_connection_cache("conn_g")
    assert :miss = DataStore.get_schema_graph_cache("conn_g")
    assert :miss = DataStore.get_schema_graph_cache("conn_g", schema: "auth", max_tables: 10)
  end

  test "append_tab_grid with dedup: false preserves legitimate duplicate rows and clear/0 preserves columns_version monotonicity" do
    tab_id = "dup_tab_#{System.unique_integer([:positive])}"
    assert 2 == DataStore.put_tab_grid(tab_id, ["status"], [["ok"], ["ok"]])
    assert {:ok, 4} = DataStore.append_tab_grid(tab_id, [["ok"], ["err"]], dedup: false)
    assert {:ok, [["ok"], ["ok"], ["ok"], ["err"]]} = DataStore.get_tab_grid_rows(tab_id)

    v1 = DataStore.columns_version("conn_mono")
    :ok = DataStore.put_columns_cache("conn_mono", "public", "t", ["id"])
    v2 = DataStore.columns_version("conn_mono")
    assert v2 > v1
    :ok = DataStore.clear()
    assert DataStore.columns_version("conn_mono") > v2
  end
end
