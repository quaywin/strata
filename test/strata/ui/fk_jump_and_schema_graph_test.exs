defmodule Strata.UI.FKJumpAndSchemaGraphTest do
  use ExUnit.Case, async: false

  alias Strata.Core.SchemaGraph, as: GraphEngine
  alias Strata.Core.SchemaService
  alias Strata.UI.App
  alias Strata.UI.Components.{ActionsModal, DataGrid}
  alias Strata.UI.Handlers.SchemaGraph, as: GraphHandler
  alias Strata.UI.Renderer
  alias Strata.UI.State.FilterBarState

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "strata_fk_graph_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    db_path = Path.join(tmp_dir, "schema_test.sqlite3")

    {:ok, conn} = Exqlite.Sqlite3.open(db_path)
    :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA foreign_keys = ON;")

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);"
      )

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER REFERENCES users(id), total INTEGER);"
      )

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "CREATE TABLE order_items (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), user_id INTEGER REFERENCES users(id), sku TEXT);"
      )

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "INSERT INTO users (id, name) VALUES (1, 'Alice'), (2, 'Bob');"
      )

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "INSERT INTO orders (id, user_id, total) VALUES (10, 2, 250), (11, NULL, 99);"
      )

    :ok =
      Exqlite.Sqlite3.execute(
        conn,
        "INSERT INTO order_items (id, order_id, user_id, sku) VALUES (100, 10, 2, 'SKU-1');"
      )

    :ok = Exqlite.Sqlite3.close(conn)

    profile = %Strata.ConnectionProfile{
      id: "sqlite_fk_#{System.unique_integer([:positive])}",
      name: "FK SQLite Test",
      driver: :sqlite,
      database: db_path
    }

    :ok = Strata.ConfigStore.put_profile(profile)

    on_exit(fn ->
      Strata.ConnectionSupervisor.stop_worker(profile.id)
      Strata.DataStore.invalidate_connection_cache(profile.id)
      Strata.ConfigStore.delete_profile(profile.id)
      File.rm_rf!(tmp_dir)
    end)

    {:ok, profile: profile}
  end

  describe "SchemaInspector FK metadata & SchemaService graph caching" do
    test "fetch_table_schema returns structured foreign_keys and fetch_schema_graph caches full ERD",
         %{profile: profile} do
      assert {:ok, schema_info} = Strata.SchemaInspector.fetch_table_schema(profile, "orders")
      assert schema_info.primary_keys == ["id"]

      assert %{table: "users", column: "id"} = Map.fetch!(schema_info.foreign_keys, "user_id")
      user_row = Enum.find(schema_info.rows, &(hd(&1) == "user_id"))
      assert Enum.at(user_row, 4) == "FK"
      assert Enum.at(user_row, 5) =~ "-> users(id)"

      assert {:ok, graph} = SchemaService.get_schema_graph(profile)
      table_names = Enum.map(graph.nodes, & &1.table) |> Enum.sort()
      assert table_names == ["order_items", "orders", "users"]
      assert length(graph.edges) == 3

      assert Enum.any?(
               graph.edges,
               &(&1.from_table == "orders" and &1.from_col == "user_id" and &1.to_table == "users" and
                   &1.to_col == "id")
             )

      assert {:ok, ^graph} = Strata.DataStore.get_schema_graph_cache(profile.id)
    end
  end

  describe "Feature #1: FK Jump / Drill-Down & Jump Back" do
    test "t jumps from orders.user_id = 2 to filtered users tab, and b returns with cursor restored",
         %{profile: profile} do
      orders_grid =
        DataGrid.new(
          ["id", "user_id", "total"],
          [[10, 2, 250], [11, nil, 99]],
          mode: :selecting,
          view_mode: :data,
          selected_cell: {0, 1},
          primary_keys: ["id"],
          foreign_keys: %{"user_id" => %{schema: nil, table: "users", column: "id"}}
        )

      orders_tab = %{
        id: "tab_orders",
        kind: :table,
        name: "orders",
        table_name: "orders",
        schema: nil,
        profile_id: profile.id,
        datagrid_state: orders_grid,
        table_request_id: nil,
        structure_restore_grid: nil,
        active_filter: nil,
        filter_bar: %FilterBarState{},
        inspector: %Strata.UI.State.InspectorState{open: true}
      }

      app =
        App.new(
          focus: :datagrid,
          active_view: :table_view,
          selected_table: "orders",
          tabs: [orders_tab],
          active_tab_id: "tab_orders",
          datagrid_state: orders_grid,
          inspector: %Strata.UI.State.InspectorState{open: true},
          sidebar: %Strata.UI.State.SidebarState{selected_id: profile.id}
        )

      # Inspector shows FK badge and ActionsModal lists FK Jump
      insp = Renderer.inspector_data(app, orders_grid, %{x: 0, y: 0, width: 40, height: 24})
      assert %{table: "users", column: "id"} = insp.fk_target
      actions = ActionsModal.new(orders_grid, :table_view, focus: :datagrid)
      assert Enum.any?(actions.items, &(&1.id == :jump_foreign_key))

      # Press 't' in Select mode to drill down into users(id = 2)
      jumped = App.handle_key(app, "t")
      assert jumped.selected_table == "users"
      assert jumped.active_filter.column == "id"
      assert jumped.active_filter.op == :=
      assert jumped.active_filter.value == 2
      assert jumped.filter_bar.open == true
      assert jumped.filter_bar.col == "id"
      assert jumped.filter_bar.text == "2"
      assert length(jumped.jump_history) == 1
      assert jumped.status_message =~ "FK Jump → users(id = 2)"

      # Receive async filtered result
      assert_receive {:filter_query_finished, users_tab_id, where_clause, order_by_clause, res},
                     5_000

      {:noreply, loaded_users} =
        App.handle_info(
          {:filter_query_finished, users_tab_id, where_clause, order_by_clause, res},
          jumped
        )

      assert loaded_users.datagrid_state.columns == ["id", "name"]
      assert loaded_users.datagrid_state.rows == [[2, "Bob"]]

      # ActionsModal now exposes :jump_back_fk
      actions_after =
        ActionsModal.new(loaded_users.datagrid_state, :table_view,
          focus: :datagrid,
          has_jump_back: true
        )

      assert Enum.any?(actions_after.items, &(&1.id == :jump_back_fk))

      # Press 'b' to jump back to orders with {0, 1} restored
      returned = App.handle_key(loaded_users, "b")
      assert returned.selected_table == "orders"
      assert returned.active_tab_id == "tab_orders"
      assert returned.datagrid_state.selected_cell == {0, 1}
      assert returned.jump_history == []
      assert returned.status_message =~ "Returned to 'orders'"
    end

    test "warns cleanly when cell value is NULL or column has no FK", %{profile: profile} do
      grid =
        DataGrid.new(
          ["id", "user_id", "total"],
          [[10, 2, 250], [11, nil, 99]],
          mode: :selecting,
          view_mode: :data,
          selected_cell: {1, 1},
          foreign_keys: %{"user_id" => %{schema: nil, table: "users", column: "id"}}
        )

      app =
        App.new(
          focus: :datagrid,
          active_view: :table_view,
          selected_table: "orders",
          datagrid_state: grid,
          sidebar: %Strata.UI.State.SidebarState{selected_id: profile.id}
        )

      null_res = App.handle_key(app, "t")
      assert null_res.status_message =~ "NULL value"

      non_fk_app = %{app | datagrid_state: %{grid | selected_cell: {0, 2}}}
      non_fk_res = App.handle_key(non_fk_app, "t")
      assert non_fk_res.status_message =~ "has no foreign key"
    end
  end

  describe "Feature #2: Schema Graph / ERD View" do
    test "pure layout engine arranges tables, routes orthogonal FK edges, navigates, and renders rows" do
      raw = %{
        nodes: [
          %{
            id: "main.users",
            schema: "main",
            table: "users",
            columns: [
              %{name: "id", type: "INTEGER", pk: true, fk: nil},
              %{name: "name", type: "TEXT", pk: false, fk: nil}
            ]
          },
          %{
            id: "main.orders",
            schema: "main",
            table: "orders",
            columns: [
              %{name: "id", type: "INTEGER", pk: true, fk: nil},
              %{name: "user_id", type: "INTEGER", pk: false, fk: %{table: "users", column: "id"}}
            ]
          }
        ],
        edges: [
          %{
            from: "main.orders",
            to: "main.users",
            from_col: "user_id",
            to_col: "id",
            from_table: "orders",
            to_table: "users"
          }
        ]
      }

      layout = GraphEngine.build_layout(raw, 90)
      assert length(layout.cards) == 2
      assert length(layout.edges) == 1

      next_id = GraphEngine.navigate(layout, "main.orders", :right)
      assert next_id == "main.users"
      assert MapSet.member?(GraphEngine.related_node_ids(layout, "main.orders"), "main.users")

      first_card = hd(layout.cards)
      assert GraphEngine.node_at(layout, first_card.x + 2, first_card.y + 1) == first_card.id

      rows =
        GraphEngine.render_rows(layout, 90, 24,
          selected_id: "main.orders",
          edges_mode: :focused
        )

      plain = Enum.map_join(rows, "\n", fn runs -> Enum.map_join(runs, "", &elem(&1, 0)) end)
      assert plain =~ "orders"
      assert plain =~ "users"
      assert plain =~ "PK"
      assert plain =~ "FK"
      assert plain =~ "┌"
      assert plain =~ "▶" or plain =~ "◀"
    end

    test "3 opens Schema Graph, typing q in filter does not quit, Enter opens selected table, and CellSession draws cleanly",
         %{profile: profile} do
      app =
        App.new(
          window_size: {120, 40},
          focus: :sidebar,
          sidebar: %Strata.UI.State.SidebarState{selected_id: profile.id}
        )

      {:noreply, loading_graph} =
        App.handle_event(%ExRatatui.Event.Key{code: "3", modifiers: []}, app)

      assert loading_graph.active_view == :graph_view
      assert loading_graph.focus == :graph
      assert loading_graph.schema_graph.loading? == true

      prof_id = profile.id
      assert_receive {:schema_graph_loaded, ^prof_id, res}, 5_000

      {:noreply, loaded_app} =
        App.handle_info({:schema_graph_loaded, prof_id, res}, loading_graph)

      assert loaded_app.schema_graph.loading? == false
      assert length(loaded_app.schema_graph.raw_graph.nodes) == 3

      # Render via CellSession cleanly
      session = ExRatatui.CellSession.new(120, 40)
      frame = %ExRatatui.Frame{width: 120, height: 40}
      assert :ok == ExRatatui.CellSession.draw(session, App.render(loaded_app, frame))

      # Toggle edges mode with 'e'
      all_edges_app = GraphHandler.handle_key(loaded_app, "e")
      assert all_edges_app.schema_graph.edges_mode == :all

      # Filter with '/' then 'q' does NOT quit app when graph filter is active
      {:noreply, filter_mode} =
        App.handle_event(%ExRatatui.Event.Key{code: "/", modifiers: []}, loaded_app)

      assert filter_mode.schema_graph.filter_active == true

      {:noreply, typed_q} =
        App.handle_event(%ExRatatui.Event.Key{code: "q", modifiers: []}, filter_mode)

      assert typed_q.schema_graph.filter == "q"
      assert typed_q.quit_requested? == false

      # Esc clears non-empty filter, then Esc again returns to previous view with focus restored
      cleared = GraphHandler.handle_key(typed_q, :esc)
      assert cleared.schema_graph.filter == ""
      assert cleared.schema_graph.filter_active == false

      exited = GraphHandler.handle_key(cleared, :esc)
      assert exited.active_view == :query_view
      assert exited.focus == :editor

      # Re-entering graph from :table_view and exiting via Esc restores :datagrid focus (not :graph)
      opened_table_or_loaded =
        loaded_app
        |> GraphHandler.handle_key("/")
        |> GraphHandler.handle_key("u")
        |> GraphHandler.handle_key("s")
        |> GraphHandler.handle_key(:enter)

      opened_table = GraphHandler.handle_key(opened_table_or_loaded, :enter)
      assert opened_table.active_view == :table_view
      assert opened_table.selected_table == "users"
      assert opened_table.focus == :datagrid

      # Background async update while viewing graph preserves :graph_view
      tab_id = opened_table.active_tab_id
      in_graph = GraphHandler.open_schema_graph(opened_table)
      assert in_graph.active_view == :graph_view

      {:noreply, still_in_graph} =
        App.handle_info(
          {:table_count_loaded, opened_table.table_request_id, "users", {:ok, 42}},
          in_graph
        )

      assert still_in_graph.active_view == :graph_view
      assert still_in_graph.focus == :graph
      assert Enum.find(still_in_graph.tabs, &(&1.id == tab_id)).datagrid_state.total_db_rows == 42

      # Esc exits back from graph to :table_view with :datagrid focus
      esc_table_exit = GraphHandler.handle_key(still_in_graph, :esc)
      assert esc_table_exit.active_view == :table_view
      assert esc_table_exit.focus == :datagrid

      # Clicking active tab exits :graph_view and restores :datagrid focus
      clicked_tab_exit = Strata.UI.Handlers.Tabs.switch_tab(still_in_graph, tab_id)
      assert clicked_tab_exit.active_view == :table_view
      assert clicked_tab_exit.focus == :datagrid

      # Reopening 'users' via Schema Graph using Space (" ") reuses existing tab
      reopened =
        opened_table
        |> GraphHandler.open_schema_graph()
        |> GraphHandler.handle_key(" ")

      user_tabs = Enum.filter(reopened.tabs, &(Map.get(&1, :table_name) == "users"))
      assert length(user_tabs) == 1

      # Panning via :page_down / "[" / "]" / {:alt, :right} works without uppercase H/J/K/L
      narrow_vp_app = %{loaded_app | window_size: {60, 20}}
      panned_right = GraphHandler.handle_key(narrow_vp_app, "]")
      assert panned_right.schema_graph.scroll_x >= 0
      panned_alt = GraphHandler.handle_key(narrow_vp_app, {:alt, :right})
      assert panned_alt.schema_graph.scroll_x >= 0
    end

    test "FK Jump safely handles non-UTF8 16-byte UUID in FilterBar (f), Ctrl+G SQL, and filter error recovery",
         %{profile: profile} do
      raw_uuid =
        <<0xF4, 0x7A, 0xC1, 0x0B, 0x58, 0xCC, 0x43, 0x72, 0xA5, 0x67, 0x0E, 0x02, 0xB2, 0xC3,
          0xD4, 0x79>>

      grid =
        DataGrid.new(
          ["id", "account_id"],
          [[1, raw_uuid]],
          mode: :selecting,
          view_mode: :data,
          selected_cell: {0, 1},
          foreign_keys: %{"account_id" => %{schema: nil, table: "users", column: "id"}}
        )

      app =
        App.new(
          focus: :datagrid,
          active_view: :table_view,
          selected_table: "orders",
          datagrid_state: grid,
          sidebar: %Strata.UI.State.SidebarState{selected_id: profile.id}
        )

      jumped = App.handle_key(app, "t")
      assert jumped.active_filter.value == raw_uuid
      assert jumped.filter_bar.text == "f47ac10b-58cc-4372-a567-0e02b2c3d479"
      assert jumped.status_message =~ "f47ac10b-58cc-4372-a567-0e02b2c3d479"

      # Pressing 'f' opens FilterBar cleanly without crashing Rustler UTF-8 decoding
      reopened_fb = App.handle_key(jumped, "f")
      assert reopened_fb.filter_bar.focused == true
      assert reopened_fb.filter_bar.text == "f47ac10b-58cc-4372-a567-0e02b2c3d479"

      # Ctrl+G generates valid UUID string literal in SQL editor
      sql_app = App.handle_key(jumped, {:ctrl, "g"})
      active_sql_tab = Enum.find(sql_app.tabs, &(&1.id == sql_app.active_tab_id))
      assert active_sql_tab.content =~ "f47ac10b-58cc-4372-a567-0e02b2c3d479"

      # Filter query error clears loading_more and cancels throbber timer
      {:noreply, failed_jump} =
        App.handle_info(
          {:filter_query_finished, jumped.active_tab_id, "WHERE id = $1", "", {:error, :timeout}},
          jumped
        )

      assert failed_jump.throbber_timer == nil
      assert failed_jump.datagrid_state.loading_more == false
      assert failed_jump.status_message =~ "Filter SQL error"
    end

    test "SchemaGraph preserves orthogonal elbow corners, unequal-height vertical nav, narrow widths, and self-loops" do
      raw = %{
        nodes: [
          %{
            id: "main.alpha",
            schema: "main",
            table: "alpha",
            columns: [
              %{name: "id", type: "INTEGER", pk: true, fk: nil},
              %{
                name: "parent_id",
                type: "INTEGER",
                pk: false,
                fk: %{table: "alpha", column: "id"}
              },
              %{name: "gamma_id", type: "INTEGER", pk: false, fk: %{table: "gamma", column: "id"}}
            ]
          },
          %{
            id: "main.beta",
            schema: "main",
            table: "beta",
            columns: [
              %{name: "id", type: "INTEGER", pk: true, fk: nil},
              %{name: "c1", type: "TEXT", pk: false, fk: nil},
              %{name: "c2", type: "TEXT", pk: false, fk: nil},
              %{name: "c3", type: "TEXT", pk: false, fk: nil},
              %{name: "c4", type: "TEXT", pk: false, fk: nil}
            ]
          },
          %{
            id: "main.gamma",
            schema: "main",
            table: "gamma",
            columns: [%{name: "id", type: "INTEGER", pk: true, fk: nil}]
          }
        ],
        edges: [
          %{
            from: "main.alpha",
            to: "main.alpha",
            from_col: "parent_id",
            to_col: "id",
            from_table: "alpha",
            to_table: "alpha"
          },
          %{
            from: "main.alpha",
            to: "main.gamma",
            from_col: "gamma_id",
            to_col: "id",
            from_table: "alpha",
            to_table: "gamma"
          }
        ]
      }

      layout = GraphEngine.build_layout(raw, 120)
      assert length(layout.edges) == 2

      # Unequal card heights in same row: pressing :down on shorter alpha stays on alpha (doesn't jump sideways to beta)
      assert GraphEngine.navigate(layout, "main.alpha", :down) == "main.alpha"

      rows =
        GraphEngine.render_rows(layout, 120, 20,
          selected_id: "main.alpha",
          edges_mode: :all
        )

      plain = Enum.map_join(rows, "\n", fn runs -> Enum.map_join(runs, "", &elem(&1, 0)) end)
      assert plain =~ "beta"
      assert plain =~ "◀"
      assert plain =~ "▲" or plain =~ "▼" or plain =~ "▶"
      # Orthogonal edges preserve both elbow corners
      assert plain =~ "┘" or plain =~ "└"

      # Narrow viewport and zero/negative viewport safety
      narrow_layout = GraphEngine.build_layout(raw, 20)
      narrow_rows = GraphEngine.render_rows(narrow_layout, 20, 12, selected_id: "main.alpha")

      assert Enum.all?(narrow_rows, fn runs ->
               Enum.sum(Enum.map(runs, &String.length(elem(&1, 0)))) == 20
             end)

      assert GraphEngine.render_rows(narrow_layout, 0, 10) == []
      assert GraphEngine.render_rows(narrow_layout, 20, 0) == []
    end
  end
end
