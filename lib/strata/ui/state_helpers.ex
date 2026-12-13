defmodule Strata.UI.StateHelpers do
  @moduledoc """
  Shared state navigation, tab hydration/persistence, profile resolution,
  timer management, and geometry helpers used across `Strata.UI.Handlers.*`.
  """

  alias Strata.UI.Components.{AIChatPanel, ConfirmModal, DataGrid, Sidebar}
  alias Strata.UI.Renderer
  alias Strata.UI.State.{FilterBarState, InspectorState, QueryTab, TableTab, Versions}

  @doc "Returns the currently active tab map, or `nil`."
  def active_tab(%{tabs: tabs, active_tab_id: active_id}) do
    Enum.find(tabs, &(&1.id == active_id))
  end

  @doc "Returns `:table` or `:query` for the active tab."
  def active_tab_kind(app) do
    case active_tab(app) do
      %{kind: kind} -> kind
      nil -> if app.active_view == :query_view, do: :query, else: :table
    end
  end

  @doc "Returns the active tab's SQL editor scroll offset."
  def active_tab_scroll_offset(%{tabs: tabs, active_tab_id: active_id}) do
    case Enum.find(tabs, &(&1.id == active_id)) do
      %{} = tab -> Map.get(tab, :scroll_offset, 0)
      nil -> 0
    end
  end

  @doc "Builds a new `:table` tab struct."
  def build_table_tab(id, name, opts) do
    %TableTab{
      id: id,
      kind: :table,
      name: name,
      table_name: Keyword.get(opts, :table_name, name),
      schema: Keyword.get(opts, :schema),
      profile_id: Keyword.get(opts, :profile_id),
      table_request_id: Keyword.get(opts, :table_request_id),
      datagrid_state: Keyword.get(opts, :datagrid_state),
      structure_restore_grid: Keyword.get(opts, :structure_restore_grid),
      active_filter: Keyword.get(opts, :active_filter),
      filter_bar:
        Keyword.get(opts, :filter_bar) ||
          %FilterBarState{
            open: Keyword.get(opts, :filter_bar_open, false),
            focused: Keyword.get(opts, :filter_bar_focused, false),
            transient: Keyword.get(opts, :filter_bar_transient, false),
            focus_part: Keyword.get(opts, :filter_bar_focus_part, :value),
            col: Keyword.get(opts, :filter_bar_col, "* All"),
            op: Keyword.get(opts, :filter_bar_op, :contains),
            text: Keyword.get(opts, :filter_bar_text, "")
          },
      inspector:
        Keyword.get(opts, :inspector) ||
          %InspectorState{
            open: Keyword.get(opts, :inspector_open, false),
            value_scroll: Keyword.get(opts, :inspector_value_scroll, 0),
            summary_scroll: Keyword.get(opts, :inspector_summary_scroll, 0),
            format: Keyword.get(opts, :inspector_format, :auto)
          }
    }
  end

  @doc "Builds a new `:query` tab struct."
  def build_query_tab(id, name, opts) do
    %QueryTab{
      id: id,
      kind: :query,
      name: name,
      profile_id: Keyword.get(opts, :profile_id),
      content: Keyword.get(opts, :content, ""),
      cursor: Keyword.get(opts, :cursor, {0, 0}),
      scroll_offset: Keyword.get(opts, :scroll_offset, nil),
      undo_stack: Keyword.get(opts, :undo_stack, []),
      redo_stack: Keyword.get(opts, :redo_stack, []),
      diagnostics: Keyword.get(opts, :diagnostics, []),
      executed_sql: Keyword.get(opts, :executed_sql),
      query_request_id: Keyword.get(opts, :query_request_id),
      ai_session_id: Keyword.get(opts, :ai_session_id),
      ai_session_provider: Keyword.get(opts, :ai_session_provider),
      ai_applied_msg_id: Keyword.get(opts, :ai_applied_msg_id),
      ai_messages: Keyword.get(opts, :ai_messages, []),
      last_query_error: Keyword.get(opts, :last_query_error),
      completion:
        Keyword.get(opts, :completion, %{
          active?: false,
          suggestions: [],
          selected_index: 0,
          prefix: ""
        }),
      datagrid_state: Keyword.get(opts, :datagrid_state),
      inspector:
        Keyword.get(opts, :inspector) ||
          %InspectorState{
            open: Keyword.get(opts, :inspector_open, false),
            value_scroll: Keyword.get(opts, :inspector_value_scroll, 0),
            summary_scroll: Keyword.get(opts, :inspector_summary_scroll, 0),
            format: Keyword.get(opts, :inspector_format, :auto)
          }
    }
  end

  @doc "Generates the next unique tab ID (`tab_N`)."
  def next_tab_id(tabs) do
    max_num =
      tabs
      |> Enum.map(fn t ->
        case Regex.run(~r/^tab_(\d+)$/, to_string(t.id)) do
          [_, n] -> String.to_integer(n)
          _ -> 0
        end
      end)
      |> Enum.max(fn -> 0 end)

    "tab_#{max_num + 1}"
  end

  @doc "Generates the next sequential SQL tab display name (`Query N`)."
  def next_query_name(tabs) do
    q_count = Enum.count(tabs, &(Map.get(&1, :kind, :query) == :query))
    "Query #{q_count + 1}"
  end

  @doc "Finds an open `:table` tab matching `{profile_id, schema, table_name}`."
  def find_table_tab(tabs, profile_id, schema, table_name) do
    Enum.find(tabs, fn t ->
      Map.get(t, :kind) == :table and
        Map.get(t, :table_name) == table_name and
        Map.get(t, :schema) == schema and
        (Map.get(t, :profile_id) == profile_id or is_nil(Map.get(t, :profile_id)) or
           is_nil(profile_id))
    end)
  end

  @doc "Finds a `:table` tab matching `{req_id, table_name}`."
  def find_tab_by_request(tabs, req_id, table_name) do
    Enum.find(tabs, fn t ->
      Map.get(t, :kind) == :table and
        Map.get(t, :table_request_id) == req_id and
        Map.get(t, :table_name) == table_name
    end)
  end

  @doc "Persists top-level active tab mirrors back into `app.tabs`."
  def persist_active_tab(%{active_tab_id: nil} = app), do: app

  def persist_active_tab(%{tabs: tabs, active_tab_id: active_id} = app) do
    updated_tabs =
      Enum.map(tabs, fn tab ->
        if tab.id == active_id do
          kind = Map.get(tab, :kind, :query)

          base =
            Map.merge(tab, %{
              datagrid_state: app.datagrid_state,
              inspector: app.inspector
            })

          if kind == :table do
            Map.merge(base, %{
              table_name: app.selected_table || Map.get(tab, :table_name),
              schema: app.selected_schema || Map.get(tab, :schema),
              table_request_id: app.table_request_id,
              structure_restore_grid: app.structure_restore_grid,
              active_filter: app.active_filter,
              filter_bar: app.filter_bar
            })
          else
            base
          end
        else
          tab
        end
      end)

    %{app | tabs: updated_tabs}
  end

  @doc "Hydrates top-level `app` fields from the given `tab`."
  def hydrate_tab(app, tab, opts \\ []) do
    kind = Map.get(tab, :kind, :query)
    view = if kind == :table, do: :table_view, else: :query_view

    preserve_graph? =
      Keyword.get(opts, :preserve_graph?, false) and app.active_view == :graph_view

    next_view = if preserve_graph?, do: :graph_view, else: view

    base = %{
      app
      | active_tab_id: tab.id,
        active_view: next_view,
        datagrid_state: Map.get(tab, :datagrid_state),
        inspector:
          Map.get(tab, :inspector) ||
            %InspectorState{
              open: Map.get(tab, :inspector_open, false),
              value_scroll: Map.get(tab, :inspector_value_scroll, 0),
              summary_scroll: Map.get(tab, :inspector_summary_scroll, 0),
              format: Map.get(tab, :inspector_format, :auto)
            },
        inline_input_ref: nil,
        selection: %Strata.UI.State.SelectionState{}
    }

    if kind == :table do
      tab_fb =
        Map.get(tab, :filter_bar) ||
          %FilterBarState{
            open: Map.get(tab, :filter_bar_open, false),
            focused: Map.get(tab, :filter_bar_focused, false),
            transient: Map.get(tab, :filter_bar_transient, false),
            focus_part: Map.get(tab, :filter_bar_focus_part, :value),
            col: Map.get(tab, :filter_bar_col, "* All"),
            op: Map.get(tab, :filter_bar_op, :contains),
            text: Map.get(tab, :filter_bar_text, "")
          }

      f_text = tab_fb.text || ""
      if base.filter_bar.ref, do: ExRatatui.text_input_set_value(base.filter_bar.ref, f_text)

      next_focus =
        cond do
          preserve_graph? -> base.focus
          base.focus in [:ai_panel, :graph] -> :datagrid
          true -> base.focus
        end

      %{
        base
        | focus: next_focus,
          selected_table: Map.get(tab, :table_name),
          selected_schema: Map.get(tab, :schema),
          table_request_id: Map.get(tab, :table_request_id),
          structure_restore_grid: Map.get(tab, :structure_restore_grid),
          active_filter: Map.get(tab, :active_filter),
          filter_bar: %{
            tab_fb
            | ref: base.filter_bar.ref,
              history: base.filter_bar.history,
              history_idx: nil,
              history_draft: nil,
              text: f_text
          }
      }
    else
      msgs = Map.get(tab, :ai_messages, [])

      next_focus =
        cond do
          preserve_graph? -> base.focus
          base.focus == :graph -> :editor
          true -> base.focus
        end

      %{
        base
        | focus: next_focus,
          selected_table: nil,
          selected_schema: nil,
          table_request_id: nil,
          structure_restore_grid: nil,
          active_filter: nil,
          filter_bar: %FilterBarState{
            ref: base.filter_bar.ref,
            history: base.filter_bar.history
          },
          ai: %{base.ai | selected_msg_idx: if(msgs == [], do: nil, else: length(msgs) - 1)}
      }
      |> sync_ai_panel_scroll_to_bottom()
    end
  end

  @doc """
  Atomically updates fields on both the active tab in `app.tabs` and their
  top-level mirror fields on `app`, eliminating two-way state drift.
  """
  def put_active_tab_fields(app, attrs) when is_map(attrs) do
    active_id = app.active_tab_id

    updated_tabs =
      if is_binary(active_id) do
        Enum.map(app.tabs, fn tab ->
          if tab.id == active_id do
            tab_attrs =
              if Map.get(tab, :kind, :query) == :table do
                Map.take(attrs, [
                  :datagrid_state,
                  :inspector,
                  :table_request_id,
                  :structure_restore_grid,
                  :active_filter,
                  :filter_bar
                ])
              else
                Map.take(attrs, [:datagrid_state, :inspector])
              end

            if map_size(tab_attrs) > 0, do: Map.merge(tab, tab_attrs), else: tab
          else
            tab
          end
        end)
      else
        app.tabs
      end

    app =
      app
      |> Map.merge(attrs)
      |> Map.put(:tabs, updated_tabs)

    app = if Map.has_key?(attrs, :datagrid_state), do: bump_version(app, :grid), else: app
    app = if Map.has_key?(attrs, :inspector), do: bump_version(app, :inspector), else: app
    if Map.has_key?(attrs, :filter_bar), do: bump_version(app, :filter), else: app
  end

  @doc "Updates `datagrid_state` atomically on both `app` and the active tab."
  def put_active_grid(app, grid), do: put_active_tab_fields(app, %{datagrid_state: grid})

  @doc "Updates `inspector` atomically on both `app` and the active tab."
  def put_active_inspector(app, inspector),
    do: put_active_tab_fields(app, %{inspector: inspector})

  @doc "Updates `filter_bar` atomically on both `app` and the active tab."
  def put_active_filter_bar(app, filter_bar),
    do: put_active_tab_fields(app, %{filter_bar: filter_bar})

  @doc "Updates a tab in `app.tabs` by `tab_id` and re-hydrates if it is currently active."
  def update_tab_by_id(app, tab_id, fun) do
    app = persist_active_tab(app)

    case Enum.find(app.tabs, &(&1.id == tab_id)) do
      nil ->
        app

      tab ->
        updated_tab =
          tab
          |> fun.()
          |> bump_tab_version()

        updated_tabs = Enum.map(app.tabs, fn t -> if t.id == tab_id, do: updated_tab, else: t end)
        app = %{app | tabs: updated_tabs} |> bump_version(:grid)

        if app.active_tab_id == tab_id do
          hydrate_tab(app, updated_tab, preserve_graph?: true)
        else
          app
        end
    end
  end

  @doc "Bumps a monotonic domain version key inside `app.versions`."
  def bump_version(%{versions: %Versions{} = v} = app, domain)
      when domain in [:grid, :editor, :filter, :sidebar, :inspector] do
    %{app | versions: Map.update!(v, domain, &(&1 + 1))}
  end

  def bump_version(app, _domain), do: app

  defp bump_tab_version(%{version: v} = tab) when is_integer(v), do: %{tab | version: v + 1}
  defp bump_tab_version(tab), do: tab

  @doc "Resolves a connection profile by ID from `Strata.ConfigStore`."
  def resolve_profile_by_id(nil), do: nil

  def resolve_profile_by_id(profile_id) do
    Strata.ConfigStore.get_profile(profile_id)
  catch
    _, _ -> nil
  end

  @doc "Resolves the effective connection profile for a tab or current sidebar selection."
  def resolve_tab_profile(app, nil), do: Sidebar.resolve_profile_for_selection(app)

  def resolve_tab_profile(app, tab) do
    resolve_profile_by_id(Map.get(tab, :profile_id)) || Sidebar.resolve_profile_for_selection(app)
  end

  @doc "Returns the current profile ID from sidebar selection or active tab."
  def current_profile_id(app) do
    case Sidebar.resolve_profile_for_selection(app) do
      %{id: id} ->
        id

      nil ->
        case active_tab(app) do
          %{} = tab -> Map.get(tab, :profile_id)
          nil -> nil
        end
    end
  end

  @doc "Safely lists all stored connection profiles."
  def safe_list_profiles do
    Strata.ConfigStore.list_profiles()
  catch
    _, _ -> []
  end

  @doc "Pushes a modal overlay onto the top of the modal stack."
  def push_modal(app, modal) when is_map(modal) do
    %{app | modals: [modal | app.modals], modal_dropdown: nil}
  end

  @doc "Pops the top modal from the modal stack."
  def pop_modal(%{modals: [top | rest]} = app) do
    {top, %{app | modals: rest, modal_dropdown: nil}}
  end

  def pop_modal(%{modals: []} = app) do
    {nil, %{app | modal_dropdown: nil}}
  end

  @doc "Pops a leading `%ConfirmModal{}` if present."
  def pop_confirm_modal_if_present(%{modals: [%ConfirmModal{} | _]} = state) do
    {_popped, popped_state} = pop_modal(state)
    popped_state
  end

  def pop_confirm_modal_if_present(state), do: state

  @doc "Returns true if `grid` has staged changes or an active inline edit."
  def dirty_grid?(%DataGrid{editing_cell: {_r, _c}}), do: true
  def dirty_grid?(%DataGrid{} = grid), do: DataGrid.dirty_count(grid) > 0
  def dirty_grid?(_), do: false

  @doc "Returns `{staged_count, inline_editing?}` for `tab`."
  def dirty_state_for_tab(_app, nil), do: {0, false}

  def dirty_state_for_tab(app, tab) do
    grid =
      if tab.id == app.active_tab_id do
        app.datagrid_state || Map.get(tab, :datagrid_state)
      else
        Map.get(tab, :datagrid_state)
      end

    staged_count = if match?(%DataGrid{}, grid), do: DataGrid.dirty_count(grid), else: 0

    inline_editing? =
      tab.id == app.active_tab_id and match?(%DataGrid{editing_cell: {_r, _c}}, grid)

    {staged_count, inline_editing?}
  end

  @doc "Cancels any active inline grid cell edit."
  def cancel_inline_edit_if_active(
        %{datagrid_state: %DataGrid{editing_cell: {_r, _c}} = grid} = app
      ) do
    %{app | datagrid_state: %{grid | editing_cell: nil}, inline_input_ref: nil}
  end

  def cancel_inline_edit_if_active(app), do: app

  @doc "Starts or restarts the 80ms loading throbber timer."
  def start_throbber_timer(app) do
    app = cancel_throbber_timer(app)
    timer = Process.send_after(self(), :throbber_tick, 80)
    %{app | throbber_timer: timer, throbber_step: 0}
  end

  @doc "Cancels the active loading throbber timer if any."
  def cancel_throbber_timer(%{throbber_timer: ref} = app) when is_reference(ref) do
    _ = Process.cancel_timer(ref)
    %{app | throbber_timer: nil}
  end

  def cancel_throbber_timer(app), do: app

  @doc "Schedules debounced workspace persistence via `Strata.WorkspaceStore`."
  def save_workspace_async(app) do
    if Process.whereis(Strata.WorkspaceStore) do
      persisted = persist_active_tab(app)

      Strata.WorkspaceStore.save(
        persisted.tabs,
        persisted.active_tab_id,
        app.closed_tabs,
        ai_panel_open: app.ai.panel_open
      )
    end

    app
  end

  @doc "Synchronously flushes workspace state to disk and returns `app`."
  def save_workspace_sync(app) do
    flush_workspace(app)
    app
  end

  @doc "Synchronously flushes workspace state to `Strata.WorkspaceStore`."
  def flush_workspace(app) do
    if Process.whereis(Strata.WorkspaceStore) do
      persisted = persist_active_tab(app)

      Strata.WorkspaceStore.save_sync(
        persisted.tabs,
        persisted.active_tab_id,
        app.closed_tabs,
        ai_panel_open: app.ai.panel_open
      )
    end

    :ok
  end

  @doc "Scrolls the right-hand AI chat panel history to the bottom turn."
  def sync_ai_panel_scroll_to_bottom(app) do
    areas = Renderer.layout_for(app)

    case Map.get(areas, :ai_panel) do
      %{} = ai_area ->
        %{history_area: hist_area} = AIChatPanel.areas(ai_area, input_text: app.ai.input_text)
        tab = active_tab(app)
        data = AIChatPanel.history_data(app, tab, hist_area)
        msgs = (tab && Map.get(tab, :ai_messages, [])) || []

        %{
          app
          | ai: %{
              app.ai
              | history_scroll: data.max_scroll,
                selected_msg_idx: if(msgs == [], do: nil, else: length(msgs) - 1)
            }
        }

      nil ->
        app
    end
  end

  @doc "Maps an ExRatatui key atom/binary to the input string expected by `ExRatatui.Widgets.TextInput`."
  def map_key_to_text_input(:backspace), do: "backspace"
  def map_key_to_text_input(:delete), do: "delete"
  def map_key_to_text_input(:left), do: "left"
  def map_key_to_text_input(:right), do: "right"
  def map_key_to_text_input(:home), do: "home"
  def map_key_to_text_input(:end), do: "end"
  def map_key_to_text_input(:space), do: " "

  def map_key_to_text_input(key) when is_binary(key) do
    if String.length(key) == 1, do: key, else: nil
  end

  def map_key_to_text_input(_), do: nil

  @doc "Strips leading/trailing newlines and collapses inner line breaks to spaces for single-line inputs."
  def clean_inline_paste(text) do
    text
    |> String.replace(~r/^[\r\n]+|[\r\n]+$/, "")
    |> String.replace(~r/[\r\n]+/, " ")
  end

  @doc "Returns true if `{x, y}` lies within the bounding rectangle."
  def inside_area?(x, y, %{x: ax, y: ay, width: aw, height: ah}) do
    x >= ax and x < ax + aw and y >= ay and y < ay + ah
  end
end
