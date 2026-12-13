defmodule Strata.UI.Handlers.ModalActions do
  @moduledoc """
  Modal openers, async connection/AI CLI test & self-update callbacks, and
  execution dispatch for the context-aware Actions Menu (`?` / `Ctrl+P`).
  """

  alias Strata.UI.Components.{
    ActionsModal,
    AISettingsModal,
    ConnectionInfoModal,
    ConnectionModal,
    DataGrid,
    ExportModal,
    FanoutPickerModal,
    QueryHistoryModal,
    SaveBookmarkModal,
    Sidebar,
    SQLEditor,
    UpdateModal
  }

  alias Strata.UI.Handlers.{AI, FilterBar, Grid, Inspector, SchemaGraph, Tabs}
  alias Strata.UI.Handlers.Sidebar, as: SidebarHandler
  alias Strata.UI.StateHelpers

  @doc "Opens the context-aware Actions menu popup (`?` or `Ctrl+P`)."
  def open_actions_modal(app) do
    grid = app.datagrid_state || DataGrid.new()

    modal =
      ActionsModal.new(grid, app.active_view,
        focus: app.focus,
        inspector_open: app.inspector.open,
        has_jump_back: (app.jump_history || []) != [],
        update_info: app.update_info
      )

    StateHelpers.push_modal(app, modal)
  end

  @doc "Opens the Connection Info & Copy modal for the selected sidebar or active tab profile."
  def open_connection_info_modal(app) do
    profile =
      Sidebar.resolve_profile_for_selection(app) ||
        StateHelpers.resolve_tab_profile(app, StateHelpers.active_tab(app))

    case profile do
      nil ->
        %{app | status_message: "No database connection selected"}

      %Strata.ConnectionProfile{} = prof ->
        conn_status = Map.get(app.connection_statuses || %{}, prof.id, :idle)
        modal = ConnectionInfoModal.new(prof, connection_status: conn_status)
        next_app = StateHelpers.push_modal(app, modal)

        if conn_status == :connected and Map.get(app, :terminal, false) do
          caller = self()

          Strata.TaskRunner.start(fn ->
            res = Strata.ConnectionWorker.live_diagnostics(prof)
            send(caller, {:connection_info_probed, prof.id, res})
          end)
        end

        next_app
    end
  end

  @doc "Starts an async probe for the active `%ConnectionInfoModal{}`."
  def probe_connection_info_async(%{modals: [%ConnectionInfoModal{} = cim | rest]} = state) do
    profile = cim.profile
    caller = self()

    Strata.TaskRunner.start(fn ->
      res = Strata.ConnectionWorker.probe_connection(profile)
      send(caller, {:connection_info_probed, profile.id, res})
    end)

    updated_cim = %{cim | status: :probing, status_message: "⏳ Probing connection..."}
    %{state | modals: [updated_cim | rest]}
  end

  def probe_connection_info_async(state), do: state

  @doc "Applies an async probe or live diagnostics result onto `%ConnectionInfoModal{}`."
  def handle_connection_info_probed(state, profile_id, res) do
    case state.modals do
      [%ConnectionInfoModal{profile: %{id: ^profile_id}} = cim | rest] ->
        updated_cim = ConnectionInfoModal.apply_probe_result(cim, res)
        %{state | modals: [updated_cim | rest]}

      _ ->
        state
    end
  end

  @doc "Opens the App Update modal and triggers an update check if needed."
  def open_update_modal(app) do
    modal = UpdateModal.new(update_info: app.update_info)
    app_with_modal = StateHelpers.push_modal(app, modal)

    if app.update_info == nil do
      check_updates_async(app_with_modal)
    else
      app_with_modal
    end
  end

  @doc "Opens the searchable Query History & Saved Queries modal (`Ctrl+H`)."
  def open_query_history_modal(app, opts \\ []) do
    StateHelpers.push_modal(app, QueryHistoryModal.new(opts))
  end

  @doc "Opens the Save Bookmark modal (`Ctrl+B`) prefilled with active SQL & suggested title."
  def open_save_bookmark_modal(app) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)
    sql = if tab, do: String.trim(Map.get(tab, :content, "")), else: ""

    if sql == "" do
      %{app | status_message: "⚠️ Cannot save empty SQL query"}
    else
      profile = StateHelpers.resolve_tab_profile(app, tab)
      default_title = Map.get(tab || %{}, :name) || "Saved Query"

      modal =
        SaveBookmarkModal.new(
          title: default_title,
          sql: sql,
          profile_id: profile && profile.id,
          profile_name: (profile && profile.name) || "Query"
        )

      StateHelpers.push_modal(app, modal)
    end
  end

  @doc "Opens `FanoutPickerModal` when 2+ profiles exist, or executes fan-out directly."
  def open_fanout_picker_modal(app, opts \\ []) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)

    sql =
      if tab,
        do: String.trim(Map.get(tab, :content) || Map.get(tab, :executed_sql) || ""),
        else: ""

    profiles =
      Keyword.get_lazy(opts, :profiles, fn ->
        if Process.whereis(Strata.ConfigStore), do: Strata.ConfigStore.list_profiles(), else: []
      end)

    cond do
      sql == "" ->
        %{app | status_message: "⚠️ Enter a read-only SELECT query before Fan-out"}

      not Strata.Core.SafeMode.classify_sql(sql).read_only? ->
        %{app | status_message: "🔒 Fan-out query only permits read-only SELECT statements"}

      length(profiles) <= 1 ->
        Grid.fanout_active_sql(app, profiles: profiles)

      true ->
        modal =
          FanoutPickerModal.new(profiles,
            connection_statuses: Map.get(app, :connection_statuses, %{}),
            sql: sql,
            tab_id: tab && tab.id
          )

        StateHelpers.push_modal(app, modal)
    end
  end

  @doc "Loads a saved or historical query entry into the active SQL editor tab (or opens a new tab)."
  def open_history_entry(app, entry) do
    sql = entry.sql || ""
    active = StateHelpers.active_tab(app)

    app =
      if active && active.kind == :query do
        Tabs.switch_view(app, :query_view)
      else
        Tabs.open_tab(app,
          kind: :query,
          name: entry.title || "History Query",
          profile_id: entry.profile_id || StateHelpers.current_profile_id(app),
          content: ""
        )
      end

    target_tab = StateHelpers.active_tab(app)
    lines = String.split(sql, "\n")
    last_row = max(0, length(lines) - 1)
    last_col = String.length(List.last(lines) || "")

    updated_app =
      if target_tab do
        app
        |> StateHelpers.update_tab_by_id(target_tab.id, fn t ->
          Map.merge(t, %{
            content: sql,
            cursor: {last_row, last_col},
            profile_id: entry.profile_id || Map.get(t, :profile_id),
            editor_version: Map.get(t, :editor_version, 0) + 1
          })
        end)
        |> StateHelpers.hydrate_tab(target_tab)
        |> then(fn a ->
          a
          |> Map.put(:focus, :editor)
          |> StateHelpers.bump_version(:editor)
        end)
      else
        app
      end

    if target_tab do
      reloaded = Enum.find(updated_app.tabs, &(&1.id == target_tab.id))
      if reloaded, do: StateHelpers.hydrate_tab(updated_app, reloaded), else: updated_app
    else
      updated_app
    end
    |> Map.put(:status_message, "📜 Loaded query from history")
  end

  @doc "Starts an asynchronous update check when `%UpdateModal{}` is active."
  def check_updates_async(state, opts \\ [])

  def check_updates_async(%{modals: [%UpdateModal{} = um | rest]} = state, opts) do
    caller = self()

    Strata.TaskRunner.start(fn ->
      res = Strata.Updater.check_for_update(opts)
      send(caller, {:update_check_finished, res})
    end)

    updated_um = %{
      um
      | status: :checking,
        status_message: "⏳ Checking GitHub Releases for updates..."
    }

    %{state | modals: [updated_um | rest]}
  end

  def check_updates_async(state, _opts), do: state

  @doc "Starts an asynchronous self-update download and install when `%UpdateModal{}` is active."
  def install_update_async(state, opts \\ [])

  def install_update_async(%{modals: [%UpdateModal{} = um | rest]} = state, opts) do
    case um.update_info do
      %{status: :update_available} = info ->
        caller = self()

        Strata.TaskRunner.start(fn ->
          res = Strata.Updater.apply_update(info, opts)
          send(caller, {:update_install_finished, res})
        end)

        updated_um = %{
          um
          | status: :updating,
            status_message: "⏳ Downloading and installing v#{info.latest_version}..."
        }

        %{state | modals: [updated_um | rest]}

      _ ->
        updated_um = %{
          um
          | status: :error,
            status_message: "❌ No available update to install. Check for updates first."
        }

        %{state | modals: [updated_um | rest]}
    end
  end

  def install_update_async(state, _opts), do: state

  @doc "Starts an async connection test from `%ConnectionModal{}`."
  def test_connection_async(%{modals: [%ConnectionModal{} = cm | rest]} = state) do
    profile = ConnectionModal.to_profile(cm)
    caller = self()

    Strata.TaskRunner.start(fn ->
      res = Strata.ConnectionWorker.probe_connection(profile)
      send(caller, {:connection_test_finished, res})
    end)

    updated_cm = %{cm | status: :testing, status_message: "⏳ Testing connection..."}
    %{state | modals: [updated_cm | rest]}
  end

  def test_connection_async(state), do: state

  @doc "Starts an async AI CLI test from `%AISettingsModal{}`."
  def test_ai_cli_async(%{modals: [%AISettingsModal{} = am | rest]} = state) do
    settings = AISettingsModal.to_settings(am)
    caller = self()

    Strata.TaskRunner.start(fn ->
      res = Strata.AI.Client.test_cli(settings)
      send(caller, {:ai_cli_test_finished, res})
    end)

    updated_am = %{
      am
      | status: :testing,
        status_message: "⏳ Testing #{Strata.AISettings.cli_command(settings.provider)} CLI..."
    }

    %{state | modals: [updated_am | rest]}
  end

  def test_ai_cli_async(state), do: state

  @doc "Starts a background startup update check when running in terminal mode."
  def maybe_start_background_update_check(state, env) do
    if env != :test and Map.get(state, :terminal, false) and
         System.get_env("STRATA_CHECK_UPDATES") != "false" do
      caller = self()

      Strata.TaskRunner.start(fn ->
        res = Strata.Updater.check_for_update()
        send(caller, {:startup_update_check_finished, res})
      end)
    end
  end

  # --- Async Result Handlers ---

  @doc "Applies an async connection test result to `%ConnectionModal{}`."
  def handle_connection_test_finished(state, res) do
    case state.modals do
      [%ConnectionModal{} = cm | rest] ->
        updated_cm = ConnectionModal.apply_test_result(cm, res)
        %{state | modals: [updated_cm | rest]}

      _ ->
        state
    end
  end

  @doc "Applies an async AI CLI test result to `%AISettingsModal{}`."
  def handle_ai_cli_test_finished(state, res) do
    case state.modals do
      [%AISettingsModal{} = am | rest] ->
        updated_am =
          case res do
            {:ok, msg} ->
              %{am | status: :ok, status_message: msg}

            {:error, reason} ->
              msg = Strata.Formatter.format_error(reason)
              %{am | status: :error, status_message: "❌ AI CLI test failed: " <> msg}
          end

        %{state | modals: [updated_am | rest]}

      _ ->
        state
    end
  end

  @doc "Handles the background update check completed at TUI startup."
  def handle_startup_update_check(state, {:ok, %{status: :update_available} = info}) do
    status_msg =
      if state.status_message in [nil, "", "Ready"] do
        "🆕 Strata v#{info.latest_version} available — press [?] → Check for Updates"
      else
        state.status_message
      end

    {:noreply, %{state | update_info: info, status_message: status_msg}}
  end

  def handle_startup_update_check(state, {:ok, info}) do
    {:noreply, %{state | update_info: info}, render?: false}
  end

  def handle_startup_update_check(state, _res) do
    {:noreply, state, render?: false}
  end

  @doc "Applies an interactive update check result to `%UpdateModal{}` and app state."
  def handle_update_check_finished(state, res) do
    state =
      case res do
        {:ok, info} -> %{state | update_info: info}
        _ -> state
      end

    case state.modals do
      [%UpdateModal{} = um | rest] ->
        updated_um = UpdateModal.apply_check_result(um, res)
        %{state | modals: [updated_um | rest]}

      _ ->
        state
    end
  end

  @doc "Applies the outcome of an interactive self-update installation."
  def handle_update_install_finished(state, res) do
    case state.modals do
      [%UpdateModal{} = um | rest] ->
        updated_um = UpdateModal.apply_install_result(um, res)
        next_state = %{state | modals: [updated_um | rest]}

        case res do
          {:ok, result} ->
            %{
              next_state
              | update_info: nil,
                status_message:
                  "✅ Updated to v#{result.version} — quit (ctrl+q / q×2) and restart strata"
            }

          _ ->
            next_state
        end

      _ ->
        state
    end
  end

  @doc "Executes an action item selected from `ActionsModal` or Filter Bar sort clear."
  def execute_actions_modal_item(app, action_id, key_dispatch_fn) do
    grid = app.datagrid_state || DataGrid.new()

    case action_id do
      :commit_changes ->
        Grid.commit_staged_changes(app)

      :revert_changes ->
        app
        |> StateHelpers.put_active_grid(DataGrid.revert_staged_changes(grid))
        |> Map.put(:status_message, "Reverted all staged changes")

      :edit_cell ->
        Grid.start_inline_edit(app)

      :insert_row ->
        StateHelpers.put_active_grid(app, DataGrid.insert_blank_row(grid))

      :delete_row ->
        {r, _c} = grid.selected_cell
        StateHelpers.put_active_grid(app, DataGrid.toggle_delete_row(grid, r))

      :sort_col ->
        if grid.mode == :selecting do
          {_r, c} = grid.selected_cell
          Grid.sort_active_table_by_col(app, c)
        else
          FilterBar.open_sort_picker(app)
        end

      :clear_sort ->
        Grid.clear_active_sort(app)

      :toggle_select_mode ->
        next_mode = if grid.mode == :selecting, do: :browsing, else: :selecting

        msg =
          if next_mode == :selecting,
            do:
              "SELECT MODE: ↑/↓/←/→ move · [e] edit · [i] insert · [d] delete · [c] copy · [y] row · [esc] exit",
            else: "BROWSING MODE: Press [v] or click cell for Select Mode · [?] actions"

        app
        |> StateHelpers.put_active_grid(%{grid | mode: next_mode})
        |> Map.put(:status_message, msg)

      :sidebar_add_conn ->
        StateHelpers.push_modal(app, ConnectionModal.new())

      :sidebar_edit_conn ->
        Sidebar.handle_key(%{app | focus: :sidebar}, "e")

      :sidebar_conn_info ->
        open_connection_info_modal(app)

      :sidebar_copy_uri ->
        Sidebar.handle_key(%{app | focus: :sidebar}, "y")

      :sidebar_duplicate_conn ->
        Sidebar.handle_key(%{app | focus: :sidebar}, "p")

      :sidebar_delete_conn ->
        Sidebar.handle_key(%{app | focus: :sidebar}, "d")

      :sidebar_refresh ->
        SidebarHandler.refresh_sidebar_selection(app, &Grid.load_table_async/3)

      :sidebar_disconnect ->
        SidebarHandler.disconnect_selected_connection(app)

      :sidebar_filter ->
        Sidebar.handle_key(%{app | focus: :sidebar}, "/")

      :sidebar_expand_all ->
        Sidebar.handle_key(app, "o")

      :sidebar_collapse_all ->
        Sidebar.handle_key(app, "c")

      :run_query ->
        if Map.get(app, :terminal, false) do
          Grid.execute_sql_query_async(app)
        else
          Grid.execute_sql_query(app)
        end

      :explain_query ->
        Grid.explain_active_sql(app)

      :fanout_query ->
        open_fanout_picker_modal(app)

      :toggle_watch ->
        Grid.toggle_watch_mode(app)

      :query_history ->
        open_query_history_modal(app)

      :save_current_query ->
        open_save_bookmark_modal(app)

      :redo_edit ->
        SQLEditor.handle_key(%{app | focus: :editor}, {:alt, "z"})
        |> StateHelpers.save_workspace_async()

      :trigger_autocomplete ->
        SQLEditor.handle_key(%{app | focus: :editor}, {:ctrl, "space"})

      :clear_editor ->
        SQLEditor.handle_key(%{app | focus: :editor}, {:alt, "k"})
        |> StateHelpers.save_workspace_async()

      :graph_open_table ->
        SchemaGraph.handle_key(app, :enter)

      :graph_toggle_edges ->
        SchemaGraph.handle_key(app, "e")

      :graph_filter ->
        SchemaGraph.handle_key(app, "/")

      :graph_refresh ->
        SchemaGraph.handle_key(app, "r")

      :ai_reset ->
        AI.handle_ai_panel_key(app, {:ctrl, "l"})

      :focus_grid ->
        Tabs.set_focus(app, :datagrid)

      :switch_table_view ->
        Tabs.switch_view(app, :table_view)

      :switch_query_view ->
        Tabs.switch_view(app, :query_view)

      :switch_graph_view ->
        SchemaGraph.open_schema_graph(app)

      :open_schema_graph ->
        SchemaGraph.open_schema_graph(app)

      :cycle_inspector_format ->
        opened = if app.inspector.open, do: app, else: Inspector.open_inspector(app)
        Inspector.cycle_inspector_format(opened)

      :toggle_structure ->
        Grid.toggle_structure_view(app)

      :open_in_sql ->
        Tabs.open_table_in_sql_editor(app, &FilterBar.collapse_transient_filter_bar/1)

      :jump_foreign_key ->
        Grid.jump_to_foreign_key(app)

      :jump_back_fk ->
        Grid.jump_back_from_fk(app)

      :filter_table ->
        FilterBar.open_filter_bar(app)

      :filter_by_cell ->
        FilterBar.filter_by_selected_cell(app)

      :clear_filter ->
        FilterBar.clear_table_filter(app, &Grid.refresh_active_table/2)

      :toggle_inspector ->
        Inspector.toggle_inspector(app)

      :export_data ->
        StateHelpers.push_modal(app, ExportModal.new())

      :copy_cell ->
        key_dispatch_fn.(
          %{app | focus: :datagrid, datagrid_state: %{grid | mode: :selecting}},
          "c"
        )

      :copy_row ->
        key_dispatch_fn.(
          %{app | focus: :datagrid, datagrid_state: %{grid | mode: :selecting}},
          "y"
        )

      :refresh ->
        if StateHelpers.active_tab_kind(app) == :query do
          if Map.get(app, :terminal, false),
            do: Grid.execute_sql_query_async(app),
            else: Grid.execute_sql_query(app)
        else
          Grid.refresh_active_table(app)
        end

      :new_sql_tab ->
        Tabs.request_new_sql_tab(app)

      :close_tab ->
        Tabs.close_tab(app, app.active_tab_id, [])

      :next_tab ->
        Tabs.cycle_tab(app, 1)

      :ai_settings ->
        AI.open_ai_settings_modal(app)

      :check_updates ->
        open_update_modal(app)

      :ai_sql_assistant ->
        AI.open_ai_sql_prompt(app)

      _ ->
        app
    end
  end
end
