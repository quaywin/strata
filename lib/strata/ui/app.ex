defmodule Strata.UI.App do
  @moduledoc """
  Thin `ExRatatui.App` runtime coordinator for the Strata Database TUI.
  Owns the `%Strata.UI.App{}` state struct, delegates domain mutations and event
  dispatching to `Strata.UI.Handlers.*`, and exposes stable public delegates.
  """
  use ExRatatui.App
  use Strata.UI.State.TabAccess

  alias Strata.UI.Components.{
    DataGrid,
    Sidebar
  }

  alias Strata.UI.Handlers.{AI, FilterBar, Grid, Input, Inspector, Modals, SchemaGraph, Tabs}
  alias Strata.UI.Handlers.Sidebar, as: SidebarHandler

  alias Strata.UI.{Renderer, StateHelpers}

  @type focus_pane :: :sidebar | :editor | :datagrid | :ai_panel | :graph
  @type active_view :: :table_view | :query_view | :graph_view
  @type tab_kind :: :table | :query
  @type tab :: map()

  @type t :: %__MODULE__{
          focus: focus_pane(),
          active_view: active_view(),
          selected_table: String.t() | nil,
          selected_schema: String.t() | nil,
          table_request_id: integer() | nil,
          tabs: [tab()],
          active_tab_id: String.t() | nil,
          closed_tabs: [map()],
          modals: [map()],
          sidebar: Strata.UI.State.SidebarState.t(),
          datagrid_state: DataGrid.t() | nil,
          mouse_enabled: boolean(),
          window_size: {pos_integer(), pos_integer()},
          status_message: String.t(),
          scroll_lock: {atom(), integer(), integer()} | nil,
          connection_statuses: map(),
          schema_request_ids: map(),
          last_grid_click: {{non_neg_integer(), non_neg_integer()}, integer()} | nil,
          last_text_click:
            {{non_neg_integer(), non_neg_integer()}, pos_integer(), integer()} | nil,
          scrollbar_drag: map() | nil,
          scrollbar_hold: map() | nil,
          last_ui_render_ms: integer() | nil,
          pending_ui_render?: boolean(),
          ui_flush_timer: reference() | nil,
          terminal: boolean(),
          throbber_step: non_neg_integer(),
          throbber_timer: reference() | nil,
          inline_input_ref: reference() | nil,
          structure_restore_grid: DataGrid.t() | nil,
          active_filter: map() | nil,
          filter_bar: Strata.UI.State.FilterBarState.t(),
          ai: Strata.UI.State.AIState.t(),
          inspector: Strata.UI.State.InspectorState.t(),
          selection: Strata.UI.State.SelectionState.t(),
          schema_graph: Strata.UI.State.SchemaGraphState.t(),
          update_info: map() | nil,
          modal_dropdown: map() | nil,
          versions: Strata.UI.State.Versions.t(),
          pending_commit_action:
            {:close_tab, String.t()} | {:refresh_tab, String.t() | nil, String.t()} | :quit | nil,
          jump_history: [map()],
          live_bridge_pid: pid() | nil,
          quit_armed?: boolean(),
          quit_requested?: boolean()
        }

  defstruct focus: :sidebar,
            active_view: :query_view,
            selected_table: nil,
            selected_schema: nil,
            table_request_id: nil,
            tabs: [],
            active_tab_id: nil,
            closed_tabs: [],
            modals: [],
            sidebar: %Strata.UI.State.SidebarState{},
            datagrid_state: nil,
            mouse_enabled: true,
            window_size: {120, 40},
            status_message: "Ready",
            scroll_lock: nil,
            connection_statuses: %{},
            schema_request_ids: %{},
            last_grid_click: nil,
            last_text_click: nil,
            scrollbar_drag: nil,
            scrollbar_hold: nil,
            last_ui_render_ms: nil,
            pending_ui_render?: false,
            ui_flush_timer: nil,
            terminal: false,
            throbber_step: 0,
            throbber_timer: nil,
            inline_input_ref: nil,
            structure_restore_grid: nil,
            active_filter: nil,
            filter_bar: %Strata.UI.State.FilterBarState{},
            ai: %Strata.UI.State.AIState{},
            inspector: %Strata.UI.State.InspectorState{},
            selection: %Strata.UI.State.SelectionState{},
            schema_graph: %Strata.UI.State.SchemaGraphState{},
            update_info: nil,
            modal_dropdown: nil,
            versions: %Strata.UI.State.Versions{},
            pending_commit_action: nil,
            jump_history: [],
            live_bridge_pid: nil,
            quit_armed?: false,
            quit_requested?: false

  @env Application.compile_env(:strata, :env, :prod)
  @ui_frame_ms 16

  # --- Public API Delegates ---

  defdelegate active_tab(app), to: StateHelpers
  defdelegate push_modal(app, modal), to: StateHelpers
  defdelegate pop_modal(app), to: StateHelpers

  defdelegate cycle_focus(app, direction \\ :next), to: Tabs
  defdelegate switch_view(app, view), to: Tabs
  defdelegate set_focus(app, pane), to: Tabs
  defdelegate open_tab(app, opts \\ []), to: Tabs
  defdelegate close_tab(app, tab_id, opts \\ []), to: Tabs
  defdelegate switch_tab(app, tab_id), to: Tabs
  defdelegate cycle_tab(app, delta), to: Tabs
  defdelegate request_new_sql_tab(app), to: Tabs
  defdelegate reopen_closed_tab(app, closed_tab), to: Tabs

  def open_table_in_sql_editor(app),
    do: Tabs.open_table_in_sql_editor(app, &FilterBar.collapse_transient_filter_bar/1)

  def refresh_sidebar_selection(state),
    do: SidebarHandler.refresh_sidebar_selection(state, &Grid.load_table_async/3)

  defdelegate disconnect_selected_connection(state), to: SidebarHandler

  defdelegate load_table_async(app, table_name, opts \\ []), to: Grid
  defdelegate jump_to_foreign_key(app), to: Grid
  defdelegate jump_back_from_fk(app), to: Grid
  defdelegate refresh_active_table(app, opts \\ []), to: Grid
  defdelegate toggle_structure_view(app), to: Grid
  defdelegate sort_active_table_by_col(app, col_idx), to: Grid
  defdelegate clear_active_sort(app), to: Grid
  defdelegate start_inline_edit(app), to: Grid

  def handle_inline_edit_key(app, key),
    do: Grid.handle_inline_edit_key(app, key, &Input.paste_text/2)

  defdelegate commit_staged_changes(app), to: Grid
  defdelegate load_more_table_data(app), to: Grid
  defdelegate load_more_query_data(app), to: Grid
  defdelegate execute_sql_query_async(app), to: Grid
  defdelegate execute_sql_query(app), to: Grid

  defdelegate open_filter_bar(app, opts \\ []), to: FilterBar
  defdelegate open_sort_picker(app), to: FilterBar
  defdelegate filter_by_selected_cell(app), to: FilterBar

  def clear_table_filter(app),
    do: FilterBar.clear_table_filter(app, &Grid.refresh_active_table/2)

  def handle_filter_bar_key(app, key) do
    FilterBar.handle_filter_bar_key(app, key, %{
      refresh_table: &Grid.refresh_active_table/2,
      paste_text: &Input.paste_text/2,
      clear_sort: &Grid.clear_active_sort/1,
      sort_by_col: &Grid.sort_active_table_by_col/2
    })
  end

  defdelegate open_schema_graph(app, opts \\ []), to: SchemaGraph
  defdelegate toggle_inspector(app), to: Inspector
  defdelegate open_inspector(app), to: Inspector
  defdelegate dismiss_grid_overlays(app), to: Inspector
  defdelegate scroll_inspector(app, section, delta), to: Inspector
  defdelegate cycle_inspector_format(app), to: Inspector

  defdelegate open_ai_settings_modal(app), to: AI
  defdelegate open_ai_sql_prompt(app), to: AI
  defdelegate submit_ai_chat_input(app, opts \\ []), to: AI
  defdelegate apply_ai_history_turn(app, msg_idx), to: AI
  defdelegate reset_ai_tab_conversation(app), to: AI
  defdelegate matching_tab_session_id(tab, current_provider), to: AI

  defdelegate open_actions_modal(app), to: Modals
  defdelegate open_update_modal(app), to: Modals
  defdelegate check_updates_async(state, opts \\ []), to: Modals
  defdelegate install_update_async(state, opts \\ []), to: Modals

  defdelegate handle_key(app, key), to: Input
  defdelegate paste_text(app, text), to: Input
  defdelegate handle_mouse(app, event), to: Input

  # --- App Constructor ---

  @doc """
  Creates a new App state with default or custom options.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    nodes = Sidebar.load_nodes()

    first_id =
      case List.first(nodes) do
        nil -> nil
        n -> n.id
      end

    explicit_tabs? = Keyword.has_key?(opts, :tabs)

    has_table_opts? =
      Keyword.get(opts, :selected_table) != nil or
        (Keyword.get(opts, :active_view) == :table_view and
           Keyword.has_key?(opts, :datagrid_state))

    init_inspector =
      Keyword.get(opts, :inspector) ||
        %Strata.UI.State.InspectorState{open: Keyword.get(opts, :inspector_open, false)}

    {initial_tabs, initial_active_id, initial_view} =
      if explicit_tabs? do
        t_list = Keyword.get(opts, :tabs, [])
        a_id = Keyword.get(opts, :active_tab_id) || (List.first(t_list) && List.first(t_list).id)
        v = Keyword.get(opts, :active_view, :query_view)
        {t_list, a_id, v}
      else
        if has_table_opts? do
          tbl = Keyword.get(opts, :selected_table)

          t =
            StateHelpers.build_table_tab("tab_1", tbl || "Table",
              table_name: tbl,
              schema: Keyword.get(opts, :selected_schema),
              datagrid_state: Keyword.get(opts, :datagrid_state, DataGrid.new([], [])),
              active_filter: Keyword.get(opts, :active_filter),
              inspector: init_inspector
            )

          {[t], "tab_1", :table_view}
        else
          q =
            StateHelpers.build_query_tab("tab_1", "Query 1",
              datagrid_state: Keyword.get(opts, :datagrid_state),
              inspector: init_inspector
            )

          {[q], "tab_1", Keyword.get(opts, :active_view, :query_view)}
        end
      end

    base = %__MODULE__{
      active_view: initial_view,
      selected_table: Keyword.get(opts, :selected_table),
      selected_schema: Keyword.get(opts, :selected_schema),
      datagrid_state: Keyword.get(opts, :datagrid_state),
      inspector: init_inspector,
      tabs: initial_tabs,
      active_tab_id: initial_active_id,
      sidebar: %Strata.UI.State.SidebarState{
        nodes: nodes,
        selected_id: first_id
      }
    }

    struct(base, opts)
  end

  # --- ExRatatui.App Callbacks ---

  @impl true
  def mount(opts) do
    if Process.whereis(Strata.PubSub) do
      Phoenix.PubSub.subscribe(Strata.PubSub, "config:profiles")
      Phoenix.PubSub.subscribe(Strata.PubSub, "connections")
    end

    terminal? = Keyword.get(opts, :terminal, is_nil(Keyword.get(opts, :test_mode)))

    {w, h} =
      if terminal? do
        case ExRatatui.terminal_size() do
          {tw, th} when is_integer(tw) and is_integer(th) -> {tw, th}
          {:error, _} -> {120, 40}
        end
      else
        case Keyword.get(opts, :test_mode) do
          {tw, th} when is_integer(tw) and is_integer(th) -> {tw, th}
          _ -> {120, 40}
        end
      end

    state = new(window_size: {w, h}, terminal: terminal?)

    bridge_pid =
      if terminal? or Keyword.get(opts, :live_bridge, false) do
        bridge_opts =
          [app_pid: self()] ++
            if(Keyword.has_key?(opts, :live_socket_path),
              do: [socket_path: Keyword.fetch!(opts, :live_socket_path)],
              else: []
            )

        case Strata.LiveBridge.start_link(bridge_opts) do
          {:ok, pid} -> pid
          _ -> nil
        end
      else
        nil
      end

    state = %{state | live_bridge_pid: bridge_pid}

    if Keyword.get(opts, :bootstrap, true) do
      send(self(), :bootstrap)
    end

    {:ok, state}
  end

  @impl true
  def handle_event(%ExRatatui.Event.Resize{width: w, height: h}, state) do
    new_state =
      %{
        state
        | window_size: {w, h},
          scrollbar_drag: nil,
          selection: %Strata.UI.State.SelectionState{}
      }
      |> Strata.UI.Handlers.Mouse.cancel_scrollbar_hold()
      |> reset_pending_flush()

    {:noreply, new_state}
  end

  def handle_event(%ExRatatui.Event.Key{kind: "release"}, state) do
    {:noreply, state, render?: false}
  end

  def handle_event(%ExRatatui.Event.Key{code: code, modifiers: modifiers}, state) do
    mapped_key = Input.map_ex_ratatui_key(code, modifiers)
    Input.dispatch_key(state, mapped_key, async: true)
  end

  def handle_event(%ExRatatui.Event.Paste{content: text}, state) do
    {:noreply, Input.paste_text(state, text)}
  end

  def handle_event(%ExRatatui.Event.Mouse{x: col, y: row, kind: kind, button: button}, state) do
    col = col || 0
    row = row || 0
    kind_str = Input.normalize_mouse_kind(kind)
    left_button? = Input.left_mouse_button?(button)

    cond do
      kind_str == "moved" ->
        {:noreply, state, render?: false, pointer: Input.pointer_for_position(state, col, row)}

      kind_str in ["down", "click"] and left_button? ->
        case Strata.UI.Handlers.Mouse.try_scrollbar_down(state, col, row) do
          {:drag, sb_state} ->
            {:noreply, reset_pending_flush(sb_state), pointer: :grabbing}

          {:jump, sb_state} ->
            flushed = reset_pending_flush(sb_state)
            {:noreply, flushed, pointer: Input.pointer_for_position(flushed, col, row)}

          :none ->
            had_sel? = state.selection.text_selection != nil

            new_state =
              %{
                state
                | selection: %Strata.UI.State.SelectionState{drag_anchor: {col, row}},
                  scrollbar_drag: nil,
                  update_info: nil,
                  quit_armed?: false
              }
              |> Strata.UI.Handlers.Mouse.cancel_scrollbar_hold()

            new_state = if had_sel?, do: reset_pending_flush(new_state), else: new_state

            {:noreply, new_state,
             render?: had_sel?, pointer: Input.pointer_for_position(new_state, col, row)}
        end

      kind_str == "drag" and left_button? ->
        latest_drag = Input.drain_drag_events({:drag, col, row})
        {:drag, lx, ly} = latest_drag

        if state.scrollbar_drag != nil do
          new_state = Strata.UI.Handlers.Mouse.handle_scrollbar_drag(state, lx, ly)
          {coalesced, render?} = maybe_coalesce_render(new_state, new_state != state)
          {:noreply, coalesced, render?: render?, pointer: :grabbing}
        else
          new_state = Input.handle_drag_select(state, latest_drag)
          {coalesced, render?} = maybe_coalesce_render(new_state, new_state != state)

          {:noreply, coalesced,
           render?: render?, pointer: Input.pointer_for_position(coalesced, lx, ly)}
        end

      kind_str == "up" and left_button? ->
        state = Strata.UI.Handlers.Mouse.cancel_scrollbar_hold(state)

        if state.scrollbar_drag != nil do
          new_state =
            %{state | scrollbar_drag: nil, quit_armed?: false}
            |> reset_pending_flush()

          {:noreply, new_state, pointer: Input.pointer_for_position(new_state, col, row)}
        else
          new_state =
            state
            |> Map.put(:quit_armed?, false)
            |> Input.handle_drag_finish(col, row)
            |> reset_pending_flush()

          if new_state.quit_requested? do
            {:stop, new_state}
          else
            {:noreply, new_state, pointer: Input.pointer_for_position(new_state, col, row)}
          end
        end

      kind_str in ["down", "click", "drag", "up"] ->
        {:noreply, state, render?: false, pointer: Input.pointer_for_position(state, col, row)}

      true ->
        event =
          case kind_str do
            "scroll_up" -> {:scroll, :up, col, row}
            "scroll_down" -> {:scroll, :down, col, row}
            "scroll_left" -> {:scroll, :left, col, row}
            "scroll_right" -> {:scroll, :right, col, row}
            _ -> {:mouse_event, kind, col, row}
          end

        {new_state, should_render?} =
          case event do
            {:scroll, _dir, _x, _y} ->
              latest_event = Input.drain_scroll_events(event)

              base_state =
                if state.selection.text_selection != nil do
                  %{state | selection: %Strata.UI.State.SelectionState{}, quit_armed?: false}
                else
                  %{state | quit_armed?: false}
                end

              scrolled_state = Input.handle_mouse(base_state, latest_event)
              {scrolled_state, Input.scroll_visual_changed?(state, scrolled_state)}

            _other ->
              {Input.handle_mouse(state, event), true}
          end

        {coalesced, render?} = maybe_coalesce_render(new_state, should_render?)

        {:noreply, coalesced,
         render?: render?, pointer: Input.pointer_for_position(coalesced, col, row)}
    end
  end

  def handle_event(_event, state), do: {:noreply, state, render?: false}

  @impl true
  def handle_info(:bootstrap, state) do
    {state, restored?} = Tabs.restore_workspace_tabs(state)
    profiles = StateHelpers.safe_list_profiles()
    Modals.maybe_start_background_update_check(state, @env)
    auto_profiles = Enum.filter(profiles, &(Map.get(&1, :auto_connect, false) == true))

    state =
      if profiles == [] do
        put_in(state.sidebar.nodes, Sidebar.load_nodes())
      else
        SidebarHandler.start_schema_stream_tasks(state, auto_profiles)
      end

    if restored?, do: {:noreply, state}, else: {:noreply, state, render?: false}
  end

  def handle_info({:connection_schema_loaded, req_id, profile_id, new_node}, state)
      when is_binary(profile_id) do
    case SidebarHandler.handle_schema_loaded(state, req_id, profile_id, new_node) do
      {:apply, next_state} -> {:noreply, next_state}
      :stale -> {:noreply, state, render?: false}
    end
  end

  def handle_info({:connection_schema_loaded, profile_id, new_node}, state)
      when is_binary(profile_id) do
    {:noreply, SidebarHandler.handle_schema_loaded(state, profile_id, new_node)}
  end

  def handle_info({:columns_prefetched, profile_id, {:ok, entries}}, state)
      when is_binary(profile_id) and is_list(entries) do
    Enum.each(entries, fn {schema, table_name, cols} ->
      Strata.DataStore.put_columns_cache(profile_id, schema, table_name, cols)
    end)

    {:noreply, state, render?: false}
  end

  def handle_info({:columns_prefetched, _profile_id, _res}, state) do
    {:noreply, state, render?: false}
  end

  def handle_info({:profiles_updated, profiles}, state) when is_list(profiles) do
    {:noreply, SidebarHandler.handle_profiles_updated(state, profiles)}
  end

  def handle_info({:connection_status, profile_id, status}, state) do
    if status == :disconnected and
         SidebarHandler.idle_connection_node?(state.sidebar.nodes, profile_id) do
      {:noreply, state, render?: false}
    else
      statuses = Map.put(state.connection_statuses, profile_id, status)
      {:noreply, %{state | connection_statuses: statuses}, render?: false}
    end
  end

  def handle_info(:throbber_tick, state) do
    if match?(%DataGrid{loading_more: true}, state.datagrid_state) or state.ai.request != nil or
         get_in(state, [:schema_graph, :loading?]) == true do
      timer = Process.send_after(self(), :throbber_tick, 80)

      {:noreply,
       %{state | throbber_step: rem((state.throbber_step || 0) + 1, 64), throbber_timer: timer}}
    else
      {:noreply, %{state | throbber_timer: nil}, render?: false}
    end
  end

  def handle_info({:table_data_loaded, req_id, profile_id, schema, table_name, result}, state) do
    {:noreply,
     Grid.handle_table_data_loaded(state, req_id, profile_id, schema, table_name, result)}
  end

  def handle_info({:table_count_loaded, req_id, table_name, {:ok, total_count}}, state) do
    {:noreply, Grid.handle_table_count_loaded(state, req_id, table_name, total_count)}
  end

  def handle_info({:table_count_loaded, _req_id, _table_name, _err}, state) do
    {:noreply, state, render?: false}
  end

  def handle_info({:export_completed, format, file_path, result}, state) do
    {:noreply,
     Strata.UI.Handlers.GridEditing.apply_export_result(state, format, file_path, result)}
  end

  def handle_info(
        {:table_schema_loaded, _req_id, profile_id, schema, table_name, {:ok, schema_info}},
        state
      ) do
    {:noreply,
     Grid.handle_table_schema_loaded(state, profile_id, schema, table_name, schema_info),
     render?: state.inspector.open}
  end

  def handle_info({:table_schema_loaded, _req_id, _pid, _schema, _tbl, _err}, state) do
    {:noreply, state, render?: false}
  end

  def handle_info({:schema_graph_loaded, profile_id, res}, state) do
    {:noreply, SchemaGraph.handle_graph_loaded(state, profile_id, res)}
  end

  def handle_info({:structure_view_loaded, req_id, profile_id, schema, table_name, result}, state) do
    {:noreply,
     Grid.handle_structure_view_loaded(state, req_id, profile_id, schema, table_name, result)}
  end

  def handle_info({:table_sorted_loaded, req_id, table_name, sort_by, result}, state) do
    {:noreply, Grid.handle_table_sorted_loaded(state, req_id, table_name, sort_by, result)}
  end

  def handle_info({:commit_finished, _req_id, profile_id, schema, table_name, result}, state) do
    next_state = Grid.handle_commit_finished(state, profile_id, schema, table_name, result)
    if next_state.quit_requested?, do: {:stop, next_state}, else: {:noreply, next_state}
  end

  def handle_info({:connection_test_finished, res}, state) do
    {:noreply, Modals.handle_connection_test_finished(state, res)}
  end

  def handle_info({:connection_info_probed, profile_id, res}, state) do
    {:noreply, Modals.handle_connection_info_probed(state, profile_id, res)}
  end

  def handle_info({:ai_cli_test_finished, res}, state) do
    {:noreply, Modals.handle_ai_cli_test_finished(state, res)}
  end

  def handle_info({:startup_update_check_finished, res}, state) do
    Modals.handle_startup_update_check(state, res)
  end

  def handle_info({:update_check_finished, res}, state) do
    {:noreply, Modals.handle_update_check_finished(state, res)}
  end

  def handle_info({:update_install_finished, res}, state) do
    {:noreply, Modals.handle_update_install_finished(state, res)}
  end

  def handle_info({:ai_task_finished, req_id, :sql, tab_id, msg_id, res}, state) do
    AI.handle_ai_task_finished(state, req_id, tab_id, msg_id, res)
  end

  def handle_info({:filter_query_finished, tab_id, where_clause, order_by_clause, result}, state) do
    {:noreply,
     FilterBar.apply_filter_query_result(state, tab_id, where_clause, order_by_clause, result)}
  end

  def handle_info({:sql_query_finished, req_id, tab_id, elapsed, profile, ddl?, result}, state) do
    {:noreply,
     Grid.handle_sql_query_finished(state, req_id, tab_id, elapsed, profile, ddl?, result)}
  end

  def handle_info({:sql_query_finished, tab_id, elapsed, profile, ddl?, result}, state) do
    {:noreply, Grid.handle_sql_query_finished(state, tab_id, elapsed, profile, ddl?, result)}
  end

  def handle_info({:query_cancel_finished, tab_id, res}, state) do
    {:noreply, Strata.UI.Handlers.QueryExec.handle_cancel_finished(state, tab_id, res)}
  end

  def handle_info({:explain_query_finished, tab_id, result}, state) do
    {:noreply, Grid.handle_explain_query_finished(state, tab_id, result)}
  end

  def handle_info({:watch_tick, tab_id}, state) do
    {:noreply, Grid.handle_watch_tick(state, tab_id)}
  end

  def handle_info({:watch_notify, tab_id, payload}, state) do
    {:noreply, Grid.handle_watch_notify(state, tab_id, payload)}
  end

  def handle_info({:watch_result_loaded, tab_id, result}, state) do
    {:noreply, Grid.handle_watch_result(state, tab_id, result)}
  end

  def handle_info({:fanout_query_finished, tab_id, sql, elapsed, result}, state) do
    {:noreply, Grid.handle_fanout_query_finished(state, tab_id, sql, elapsed, result)}
  end

  def handle_info({:live_bridge_request, ref, reply_to, action, args}, state) do
    {reply, new_state} = Strata.LiveBridge.apply_ui_action(state, action, args)
    send(reply_to, {:live_bridge_reply, ref, reply})
    {:noreply, new_state}
  end

  def handle_info({:table_chunk_loaded, tab_id, table_name, _offset, result}, state) do
    {:noreply, Grid.apply_table_chunk_loaded(state, tab_id, table_name, result)}
  end

  def handle_info({:query_chunk_loaded, tab_id, req_id, _offset, result}, state) do
    {:noreply, Grid.apply_query_chunk_loaded(state, tab_id, req_id, result)}
  end

  def handle_info({:debounced_sql_lint, tab_id, ed_ver}, state) do
    case Enum.find(state.tabs, &(&1.id == tab_id)) do
      %{editor_version: ^ed_ver, content: sql, profile_id: profile_id} ->
        table_cols = Strata.DataStore.cached_columns(profile_id)

        diags =
          Strata.UI.Components.SQLLinter.check(sql || "",
            sidebar_nodes: state.sidebar.nodes,
            table_columns: table_cols
          )

        updated_tabs =
          Enum.map(state.tabs, fn t ->
            if t.id == tab_id, do: %{t | diagnostics: diags}, else: t
          end)

        {:noreply, %{state | tabs: updated_tabs} |> StateHelpers.bump_version(:editor)}

      _ ->
        {:noreply, state, render?: false}
    end
  end

  def handle_info({:scrollbar_hold_tick, ref}, state) do
    {next_state, render?} = Strata.UI.Handlers.Mouse.step_scrollbar_hold(state, ref)
    {:noreply, next_state, render?: render?}
  end

  def handle_info(:flush_ui_frame, state) do
    if state.pending_ui_render? do
      now = System.monotonic_time(:millisecond)

      {:noreply,
       %{state | ui_flush_timer: nil, pending_ui_render?: false, last_ui_render_ms: now}}
    else
      {:noreply, %{state | ui_flush_timer: nil}, render?: false}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state, render?: false}

  # Leading + trailing 16ms frame coalescing for high-frequency mouse bursts.
  defp reset_pending_flush(state) do
    if is_reference(state.ui_flush_timer), do: Process.cancel_timer(state.ui_flush_timer)

    %{
      state
      | last_ui_render_ms: System.monotonic_time(:millisecond),
        pending_ui_render?: false,
        ui_flush_timer: nil
    }
  end

  defp maybe_coalesce_render(state, false), do: {state, false}

  defp maybe_coalesce_render(state, true) do
    now = System.monotonic_time(:millisecond)
    last = state.last_ui_render_ms

    if is_nil(last) or now - last >= @ui_frame_ms do
      if is_reference(state.ui_flush_timer), do: Process.cancel_timer(state.ui_flush_timer)

      {%{state | last_ui_render_ms: now, pending_ui_render?: false, ui_flush_timer: nil}, true}
    else
      timer =
        if is_reference(state.ui_flush_timer) do
          state.ui_flush_timer
        else
          delay = max(1, @ui_frame_ms - (now - last))
          Process.send_after(self(), :flush_ui_frame, delay)
        end

      {%{state | pending_ui_render?: true, ui_flush_timer: timer}, false}
    end
  end

  @impl true
  def render(state, frame) do
    state =
      case frame do
        %ExRatatui.Frame{width: w, height: h} when w > 0 and h > 0 ->
          %{state | window_size: {w, h}}

        _ ->
          state
      end

    Renderer.render(state)
  end

  @impl true
  def terminate(_reason, state) do
    StateHelpers.flush_workspace(state)
    Strata.LiveBridge.stop(Map.get(state, :live_bridge_pid))

    if Map.get(state, :terminal, false) do
      self_pid = self()

      spawn(fn ->
        ref = Process.monitor(self_pid)

        receive do
          {:DOWN, ^ref, :process, ^self_pid, _reason} ->
            Process.sleep(50)
            System.halt(0)
        after
          2000 ->
            System.halt(0)
        end
      end)
    end

    :ok
  end
end
