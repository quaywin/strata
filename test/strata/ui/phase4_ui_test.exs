defmodule Strata.UI.Phase4UITest do
  use ExUnit.Case, async: false

  alias Strata.{CLI, ConfigStore, ConnectionProfile, ConnectionSupervisor}
  alias Strata.UI.App
  alias Strata.UI.Components.{ConfirmModal, ConnectionModal, DataGrid, QueryHistoryModal}
  alias Strata.UI.Handlers.{Grid, Modals}

  test "CLI parses mcp subcommand and ConnectionModal persists safety_mode + shows Env hint" do
    assert {:mcp, []} == CLI.parse_args(["mcp"])

    modal =
      ConnectionModal.new(
        name: "Prod",
        driver: :postgres,
        host: "${PROD_PG_HOST}",
        focused_field: :safety_mode
      )

    # Cycle :unrestricted -> :confirm_writes -> :read_only
    m1 = ConnectionModal.handle_key(modal, :right)
    assert m1.safety_mode == :confirm_writes
    m2 = ConnectionModal.handle_key(m1, :right)
    assert m2.safety_mode == :read_only

    rendered = ConnectionModal.render(m2, %{width: 72, height: 22})
    assert String.contains?(rendered.status_message, "${VAR}")

    prof = ConnectionModal.to_profile(m2)
    assert prof.options[:safety_mode] == :read_only

    # Verify ConfigStore round-trips safety_mode across ETS / JSON serialization
    ConfigStore.put_profile(prof)
    loaded = Enum.find(ConfigStore.list_profiles(), &(&1.id == prof.id))
    assert loaded.options[:safety_mode] == :read_only
    ConfigStore.delete_profile(prof.id)
  end

  test "SafeMode blocks read_only mutations and pushes ConfirmModal for :confirm_writes" do
    db_path =
      Path.join(System.tmp_dir!(), "strata_p4_safe_#{System.unique_integer([:positive])}.db")

    on_exit(fn ->
      _ = ConnectionSupervisor.stop_worker("safe_ro")
      _ = ConnectionSupervisor.stop_worker("safe_cw")
      File.rm(db_path)
    end)

    cw_prof = %ConnectionProfile{
      id: "safe_cw",
      name: "ConfirmDB",
      driver: :sqlite,
      database: db_path,
      options: %{safety_mode: :confirm_writes}
    }

    ro_prof = %ConnectionProfile{
      id: "safe_ro",
      name: "ReadOnlyDB",
      driver: :sqlite,
      database: db_path,
      options: %{safety_mode: :read_only}
    }

    Strata.ConnectionWorker.execute_query_for_profile(
      cw_prof,
      "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)"
    )

    ConfigStore.put_profile(cw_prof)
    ConfigStore.put_profile(ro_prof)

    on_exit(fn ->
      ConfigStore.delete_profile("safe_cw")
      ConfigStore.delete_profile("safe_ro")
    end)

    ro_app =
      App.new(
        tabs: [
          %{
            id: "q1",
            name: "SQL",
            kind: :query,
            profile_id: "safe_ro",
            content: "DELETE FROM items"
          }
        ],
        active_tab_id: "q1",
        active_view: :query_view
      )

    blocked = Grid.execute_sql_query(ro_app)
    assert String.contains?(blocked.status_message, "🔒")
    assert blocked.modals == []

    cw_app =
      App.new(
        tabs: [
          %{
            id: "q2",
            name: "SQL",
            kind: :query,
            profile_id: "safe_cw",
            content: "INSERT INTO items (name) VALUES ('ok')"
          }
        ],
        active_tab_id: "q2",
        active_view: :query_view
      )

    prompted = Grid.execute_sql_query(cw_app)
    assert [%ConfirmModal{kind: :confirm_safe_write_sql}] = prompted.modals

    confirmed = App.handle_key(prompted, "y")
    assert confirmed.modals == []
    assert String.contains?(confirmed.status_message, "executed successfully")
  end

  test "QueryHistoryModal, Explain Query, Watch Mode, and Fan-out Query UI flows" do
    db_path =
      Path.join(System.tmp_dir!(), "strata_p4_ui_#{System.unique_integer([:positive])}.db")

    on_exit(fn ->
      _ = ConnectionSupervisor.stop_worker("p4_ui")
      File.rm(db_path)
    end)

    prof = %ConnectionProfile{id: "p4_ui", name: "UI DB", driver: :sqlite, database: db_path}

    Strata.ConnectionWorker.execute_query_for_profile(
      prof,
      "CREATE TABLE metrics (id INTEGER PRIMARY KEY, val INTEGER)"
    )

    Strata.ConnectionWorker.execute_query_for_profile(
      prof,
      "INSERT INTO metrics (val) VALUES (10), (20)"
    )

    ConfigStore.put_profile(prof)
    on_exit(fn -> ConfigStore.delete_profile("p4_ui") end)

    # QueryHistoryModal open + search + open entry into editor
    entries = [
      %{
        id: "h1",
        sql: "SELECT * FROM metrics",
        title: "All Metrics",
        profile_id: "p4_ui",
        profile_name: "UI DB",
        elapsed_ms: 4,
        row_count: 2,
        saved?: true,
        status: :ok
      }
    ]

    app =
      App.new(
        tabs: [%{id: "q1", name: "SQL", kind: :query, profile_id: "p4_ui", content: ""}],
        active_tab_id: "q1",
        active_view: :query_view
      )

    with_hist = Modals.open_query_history_modal(app, entries: entries)
    assert [%QueryHistoryModal{}] = with_hist.modals

    after_enter = App.handle_key(with_hist, :enter)
    assert after_enter.modals == []
    assert after_enter.tabs |> hd() |> Map.get(:content) == "SELECT * FROM metrics"

    # Watch Mode tick + cell diff computation
    grid = DataGrid.new(["id", "val"], [[1, 10], [2, 20]], primary_keys: ["id"])

    t_app =
      App.new(
        tabs: [
          %{
            id: "t1",
            name: "metrics",
            kind: :table,
            table_name: "metrics",
            profile_id: "p4_ui",
            datagrid_state: grid
          }
        ],
        active_tab_id: "t1",
        active_view: :table_view,
        selected_table: "metrics",
        datagrid_state: grid
      )

    watching = Grid.toggle_watch_mode(t_app, interval_ms: 5000)
    assert hd(watching.tabs).watch_enabled?

    updated =
      Grid.handle_watch_result(
        watching,
        "t1",
        {:ok, %{columns: ["id", "val"], rows: [[1, 10], [2, 99]], has_more: false}}
      )

    assert MapSet.member?(updated.datagrid_state.diff_cells, {1, 1})
    assert String.contains?(updated.status_message, "1 cell(s) changed")

    paused = Grid.toggle_watch_mode(updated)
    refute hd(paused.tabs).watch_enabled?
    assert MapSet.size(paused.datagrid_state.diff_cells) == 0

    # Explain hotspots & Fan-out result handlers
    explained =
      Grid.handle_explain_query_finished(
        app,
        "q1",
        {:ok,
         %{
           columns: ["detail"],
           rows: [["SCAN metrics"], ["SEARCH idx USING INDEX i"]],
           elapsed_ms: 2,
           explain_sql: "EXPLAIN QUERY PLAN SELECT 1;"
         }}
      )

    assert String.contains?(explained.status_message, "EXPLAIN QUERY PLAN")
    assert String.contains?(explained.status_message, "1 hotspot(s)")
    assert MapSet.member?(hd(explained.tabs).datagrid_state.diff_cells, {0, 0})
    refute MapSet.member?(hd(explained.tabs).datagrid_state.diff_cells, {1, 0})

    fan_res =
      {:ok,
       [
         %{
           profile_id: "p4_ui",
           profile_name: "UI DB",
           status: :ok,
           columns: ["val"],
           rows: [[10]],
           row_count: 1,
           elapsed_ms: 3,
           error: nil
         }
       ]}

    fanned = Grid.handle_fanout_query_finished(app, "q1", "SELECT val FROM metrics", 5, fan_res)
    assert hd(fanned.tabs).datagrid_state.columns == ["_connection", "val"]

    # Editor Ctrl+Z undo + Alt+Z / Ctrl+Shift+Z redo + clear redo on new typing
    editor_app =
      app
      |> Map.put(:focus, :editor)
      |> App.handle_key("S")
      |> App.handle_key("E")
      |> App.handle_key("L")

    assert hd(editor_app.tabs).content == "SEL"
    undone_1 = App.handle_key(editor_app, {:ctrl, "z"})
    assert hd(undone_1.tabs).content == "SE"
    redone_1 = App.handle_key(undone_1, {:alt, "z"})
    assert hd(redone_1.tabs).content == "SEL"

    undone_2 =
      redone_1
      |> App.handle_key({:ctrl, "z"})
      |> App.handle_key({:ctrl, "z"})
      |> App.handle_key({:ctrl, "z"})

    assert hd(undone_2.tabs).content == ""
    no_more = App.handle_key(undone_2, {:ctrl, "z"})
    assert String.contains?(no_more.status_message, "Nothing to undo")

    # SaveBookmarkModal via Ctrl+B lets user customize bookmark title
    bm_open =
      redone_1
      |> App.handle_key({:ctrl, "b"})

    assert [%Strata.UI.Components.SaveBookmarkModal{}] = bm_open.modals

    bm_saved =
      bm_open
      |> App.handle_key(:backspace)
      |> App.handle_key(:backspace)
      |> App.handle_key(:backspace)
      |> App.handle_key("Top Metrics")
      |> App.handle_key(:enter)

    assert bm_saved.modals == []
    assert String.contains?(bm_saved.status_message, "Top Metrics")

    # FanoutPickerModal allows selecting subset of DB targets cleanly
    prof2 = %ConnectionProfile{id: "p4_ui_2", name: "Shard 2", driver: :sqlite, database: db_path}

    # FanoutPickerModal blocks non-read-only SQL and opens checklist for valid SELECT across 2+ DBs
    blocked_fanout = Modals.open_fanout_picker_modal(redone_1, profiles: [prof, prof2])
    assert String.contains?(blocked_fanout.status_message, "read-only SELECT")

    select_tab_app =
      redone_1
      |> Strata.UI.StateHelpers.update_tab_by_id(
        "q1",
        &Map.put(&1, :content, "SELECT * FROM metrics")
      )

    picker_app =
      Modals.open_fanout_picker_modal(
        %{select_tab_app | connection_statuses: %{"p4_ui" => :connected}},
        profiles: [prof, prof2]
      )

    assert [%Strata.UI.Components.FanoutPickerModal{} = picker] = picker_app.modals

    assert Enum.map(Strata.UI.Components.FanoutPickerModal.selected_profiles(picker), & &1.id) ==
             ["p4_ui"]

    # Toggle second DB on and off with Space / 'a'
    toggled =
      picker
      |> Strata.UI.Components.FanoutPickerModal.handle_key(:down)
      |> Strata.UI.Components.FanoutPickerModal.handle_key(:space)

    assert Enum.map(Strata.UI.Components.FanoutPickerModal.selected_profiles(toggled), & &1.id) ==
             ["p4_ui", "p4_ui_2"]

    # Watch Mode PG notification trigger coalescing
    notified = Grid.handle_watch_notify(watching, "t1", "row_updated")
    assert hd(notified.tabs).watch_pending? == true

    # Table View chunk pagination auto-promotion into ETS past 200 rows
    chunk_init = DataGrid.new(["id", "v"], for(i <- 1..150, do: [i, "a"]), batch_size: 100)

    chunk_app =
      App.new(
        tabs: [
          %{
            id: "tbl_ets",
            name: "metrics",
            kind: :table,
            table_name: "metrics",
            profile_id: "p4_ui",
            datagrid_state: chunk_init
          }
        ],
        active_tab_id: "tbl_ets",
        active_view: :table_view,
        selected_table: "metrics",
        datagrid_state: chunk_init
      )

    promoted_app =
      Grid.apply_table_chunk_loaded(
        chunk_app,
        "tbl_ets",
        "metrics",
        {:ok, ["id", "v"], for(i <- 151..250, do: [i, "b"])}
      )

    assert promoted_app.datagrid_state.ets_tab_id == "tbl_ets"
    assert DataGrid.base_row_count(promoted_app.datagrid_state) == 250
    assert String.contains?(promoted_app.status_message, "Total: 250 rows")
    Strata.DataStore.delete_tab_grid("tbl_ets")

    # Watch Mode configurable cap, Safe Mode guard, coalesced tick/notify, and resource stop
    fake_listener =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    fake_timer = Process.send_after(self(), :never_fires, 60_000)

    watch_tab = %{
      id: "w_edge",
      name: "metrics",
      kind: :table,
      table_name: "metrics",
      profile_id: "p4_ui",
      watch_enabled?: true,
      watch_pending?: true,
      watch_interval_ms: 3_000,
      watch_limit: 250,
      watch_timer: fake_timer,
      watch_listener_pid: fake_listener,
      datagrid_state: DataGrid.new(["id", "val"], [[1, 10]])
    }

    watch_app =
      App.new(
        tabs: [watch_tab],
        active_tab_id: "w_edge",
        active_view: :table_view,
        selected_table: "metrics"
      )

    # In-flight watch notification coalesces and preserves current timer without launching a duplicate task
    coalesced = Grid.handle_watch_notify(watch_app, "w_edge", "row_change")
    coalesced_tab = hd(coalesced.tabs)
    assert coalesced_tab.watch_pending? == true
    assert coalesced_tab.watch_timer == fake_timer

    # Watch preserves structured active_filter with bound params
    prof = %ConnectionProfile{id: "p4_ui", name: "PG", driver: :postgres, database: "app"}

    filtered_tab =
      Map.put(watch_tab, :active_filter, %{
        mode: :builder,
        column: "val",
        op: :>,
        value: "5"
      })

    assert {w_sql, [5]} = Strata.UI.Handlers.Watch.build_watch_query(filtered_tab, prof, 100)
    assert w_sql =~ ~s|WHERE "val" > $1|
    assert w_sql =~ "LIMIT 101"

    # FilterQuery.execute_filter_page enforces limit + 1 slicing even when params == [] (IS NULL)
    tmp_db =
      Path.join(System.tmp_dir!(), "strata_null_page_#{System.unique_integer([:positive])}.db")

    on_exit(fn ->
      _ = Strata.ConnectionSupervisor.stop_worker("sq_null_page")
      File.rm(tmp_db)
    end)

    sq_prof = %ConnectionProfile{
      id: "sq_null_page",
      name: "SQ",
      driver: :sqlite,
      database: tmp_db
    }

    {:ok, _} =
      Strata.ConnectionWorker.execute_query_for_profile(
        sq_prof,
        "CREATE TABLE items (id INTEGER PRIMARY KEY, note TEXT)"
      )

    Enum.each(1..4, fn i ->
      {:ok, _} =
        Strata.ConnectionWorker.execute_query_for_profile(
          sq_prof,
          "INSERT INTO items (id, note) VALUES (#{i}, NULL)"
        )
    end)

    assert {:ok, %{rows: page_rows, has_more: true}} =
             Strata.UI.Handlers.FilterQuery.execute_filter_page(
               sq_prof,
               "main",
               "items",
               ["id", "note"],
               %{mode: :builder, column: "note", op: :is_null, value: ""},
               batch_size: 2,
               offset: 0
             )

    assert length(page_rows) == 2

    # Cancelled query_request_id ignores late :sql_query_finished completions
    cancelled_tab = %{
      id: "cq1",
      name: "Query",
      kind: :query,
      query_request_id: :cancelled,
      query_running?: false,
      datagrid_state: DataGrid.new(["status"], [["cancelled"]])
    }

    cq_app = App.new(tabs: [cancelled_tab], active_tab_id: "cq1", status_message: "Cancelled")

    after_late =
      Strata.UI.Handlers.QueryExec.handle_sql_query_finished(
        cq_app,
        999,
        "cq1",
        50,
        prof,
        false,
        {:ok, %{columns: ["id"], rows: [[1]]}}
      )

    assert after_late.status_message == "Cancelled"
    assert hd(after_late.tabs).datagrid_state.columns == ["status"]

    # Rescheduling tick while pending replaces timer cleanly
    ticked = Grid.handle_watch_tick(coalesced, "w_edge")
    ticked_tab = hd(ticked.tabs)
    assert ticked_tab.watch_timer != fake_timer
    assert is_reference(ticked_tab.watch_timer)

    # stop_watch_for_tab cancels timer and stops listener process
    assert :ok == Strata.UI.Handlers.Watch.stop_watch_for_tab(ticked_tab)
    Process.sleep(20)
    refute Process.alive?(fake_listener)
    assert Process.read_timer(ticked_tab.watch_timer) == false

    # Custom watch_limit is preserved on query Watch Mode, and Safe Mode blocks mutations
    bad_watch_app =
      App.new(
        tabs: [
          %{
            id: "wq_bad",
            name: "Bad",
            kind: :query,
            profile_id: "p4_ui",
            content: "DELETE FROM metrics;"
          }
        ],
        active_tab_id: "wq_bad",
        active_view: :query_view
      )

    blocked_watch = Grid.toggle_watch_mode(bad_watch_app, watch_limit: 250)
    assert String.contains?(blocked_watch.status_message, "read-only SELECT")
  end
end
