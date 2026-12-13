defmodule Strata.UI.Handlers.Tabs do
  @moduledoc """
  Workspace tab lifecycle, view switching, focus cycling, and workspace restore/quit handlers.
  """

  alias Strata.UI.Components.{ConfirmModal, DataGrid, Sidebar, SQLTabPickerModal}
  alias Strata.UI.StateHelpers

  @panes [:sidebar, :editor, :datagrid]

  @doc "Cycles keyboard focus across visible panes."
  def cycle_focus(%{focus: current, active_view: active_view} = app, direction \\ :next) do
    panes =
      cond do
        active_view == :graph_view -> [:sidebar, :graph]
        active_view == :table_view -> [:sidebar, :datagrid]
        app.ai.panel_open -> [:sidebar, :editor, :datagrid, :ai_panel]
        true -> @panes
      end

    idx = Enum.find_index(panes, &(&1 == current)) || 0
    cnt = length(panes)

    next_idx =
      case direction do
        :next -> rem(idx + 1, cnt)
        :prev -> rem(idx - 1 + cnt, cnt)
      end

    %{app | focus: Enum.at(panes, next_idx)}
  end

  @doc "Switches active workspace view between `:table_view` and `:query_view`."
  def switch_view(app, :table_view) do
    app = StateHelpers.persist_active_tab(app)

    case Enum.find(app.tabs, &(Map.get(&1, :kind, :query) == :table)) do
      %{} = table_tab ->
        app
        |> StateHelpers.hydrate_tab(table_tab)
        |> then(fn s -> if s.focus in [:editor, :graph], do: %{s | focus: :datagrid}, else: s end)

      nil ->
        new_focus = if app.focus in [:editor, :graph], do: :datagrid, else: app.focus
        %{app | active_view: :table_view, focus: new_focus}
    end
  end

  def switch_view(app, :query_view) do
    app = StateHelpers.persist_active_tab(app)

    case StateHelpers.active_tab(app) do
      %{kind: :query} ->
        %{app | active_view: :query_view, focus: :editor}

      _ ->
        case Enum.find(app.tabs, &(Map.get(&1, :kind, :query) == :query)) do
          %{} = query_tab ->
            app
            |> StateHelpers.hydrate_tab(query_tab)
            |> Map.put(:focus, :editor)

          nil ->
            open_tab(app)
        end
    end
  end

  def switch_view(app, :graph_view),
    do: Strata.UI.Handlers.SchemaGraph.open_schema_graph(app)

  def switch_view(app, _invalid_view), do: app

  @doc "Sets active focus pane if valid."
  def set_focus(app, pane) when pane in [:sidebar, :editor, :datagrid, :ai_panel, :graph],
    do: %{app | focus: pane}

  def set_focus(app, _invalid_pane), do: app

  @doc "Opens a new SQL Query tab and makes it active."
  def open_tab(app, tab_opts \\ []) do
    app = StateHelpers.persist_active_tab(app)
    tab_id = StateHelpers.next_tab_id(app.tabs)
    name = Keyword.get(tab_opts, :name) || StateHelpers.next_query_name(app.tabs)
    content = Keyword.get(tab_opts, :content, "")

    new_tab =
      StateHelpers.build_query_tab(tab_id, name,
        content: content,
        profile_id: Keyword.get(tab_opts, :profile_id, StateHelpers.current_profile_id(app)),
        cursor: Keyword.get(tab_opts, :cursor, {0, 0}),
        ai_session_id: Keyword.get(tab_opts, :ai_session_id),
        ai_session_provider: Keyword.get(tab_opts, :ai_session_provider),
        ai_applied_msg_id: Keyword.get(tab_opts, :ai_applied_msg_id),
        ai_messages: Keyword.get(tab_opts, :ai_messages, [])
      )

    %{app | tabs: app.tabs ++ [new_tab]}
    |> StateHelpers.hydrate_tab(new_tab)
    |> Map.put(:focus, :editor)
    |> StateHelpers.save_workspace_async()
  end

  @doc "Opens a new SQL tab or the closed-tab picker modal scoped to current DB."
  def request_new_sql_tab(app) do
    target_profile_id = StateHelpers.current_profile_id(app)

    scoped_closed =
      Enum.filter(app.closed_tabs || [], fn tab ->
        Map.get(tab, :profile_id) == target_profile_id
      end)

    if scoped_closed == [] do
      open_tab(app)
    else
      StateHelpers.push_modal(app, SQLTabPickerModal.new(scoped_closed))
    end
  end

  @doc "Reopens a previously closed SQL tab entry and removes it from `closed_tabs`."
  def reopen_closed_tab(app, closed_tab) when is_map(closed_tab) do
    closed_id = Map.get(closed_tab, :id)
    remaining_closed = Enum.reject(app.closed_tabs || [], &(Map.get(&1, :id) == closed_id))
    ai_messages = Map.get(closed_tab, :ai_messages, [])

    reopened =
      %{app | closed_tabs: remaining_closed}
      |> open_tab(
        name: Map.get(closed_tab, :name),
        profile_id: Map.get(closed_tab, :profile_id),
        content: Map.get(closed_tab, :content, ""),
        cursor: Map.get(closed_tab, :cursor, {0, 0}),
        ai_session_id: Map.get(closed_tab, :ai_session_id),
        ai_session_provider: Map.get(closed_tab, :ai_session_provider),
        ai_applied_msg_id: Map.get(closed_tab, :ai_applied_msg_id),
        ai_messages: ai_messages
      )

    reopened =
      if ai_messages != [] do
        %{reopened | ai: %{reopened.ai | panel_open: true}}
        |> StateHelpers.sync_ai_panel_scroll_to_bottom()
      else
        reopened
      end

    reopened
    |> Map.put(:status_message, "↺ Reopened SQL tab '#{Map.get(closed_tab, :name, "Query")}'")
    |> StateHelpers.save_workspace_sync()
  end

  @doc "Closes tab with given ID, prompting via `ConfirmModal` when dirty unless `force: true`."
  def close_tab(app, nil, _opts), do: %{app | active_tab_id: nil}

  def close_tab(%{active_tab_id: active_id} = app, tab_id, opts) do
    app = StateHelpers.persist_active_tab(app)
    closing_tab = Enum.find(app.tabs, &(&1.id == tab_id))
    force? = Keyword.get(opts, :force, false)
    {staged_count, inline_editing?} = StateHelpers.dirty_state_for_tab(app, closing_tab)

    if not force? and closing_tab != nil and (staged_count > 0 or inline_editing?) do
      modal =
        ConfirmModal.new(
          kind: :close_dirty_tab,
          tab_id: closing_tab.id,
          tab_name: closing_tab.name,
          dirty_count: staged_count,
          inline_editing?: inline_editing?,
          can_commit?: true,
          focused_field: :cancel_button
        )

      StateHelpers.push_modal(app, modal)
    else
      do_close_tab(app, active_id, tab_id, closing_tab)
    end
  end

  defp do_close_tab(app, active_id, tab_id, closing_tab) do
    Strata.UI.Handlers.Watch.stop_watch_for_tab(closing_tab)

    Strata.DataStore.delete_tab_grid(tab_id)
    closed_idx = Enum.find_index(app.tabs, &(&1.id == tab_id))
    remaining = Enum.reject(app.tabs, &(&1.id == tab_id))

    closing_tab_for_archive =
      if closing_tab && is_nil(Map.get(closing_tab, :profile_id)) do
        Map.put(closing_tab, :profile_id, StateHelpers.current_profile_id(app))
      else
        closing_tab
      end

    closed_entry =
      if closing_tab_for_archive,
        do: Strata.WorkspaceStore.build_closed_tab_entry(closing_tab_for_archive),
        else: nil

    updated_closed =
      Strata.WorkspaceStore.prepend_closed_tab(app.closed_tabs || [], closed_entry)

    app = %{app | closed_tabs: updated_closed}

    cond do
      is_nil(closed_idx) ->
        app

      active_id == tab_id ->
        case remaining do
          [] ->
            %{
              app
              | tabs: [],
                active_tab_id: nil,
                active_view: :table_view,
                selected_table: nil,
                selected_schema: nil,
                table_request_id: nil,
                datagrid_state: nil,
                structure_restore_grid: nil,
                active_filter: nil,
                filter_bar: %Strata.UI.State.FilterBarState{
                  ref: app.filter_bar.ref,
                  history: app.filter_bar.history
                },
                inspector: %Strata.UI.State.InspectorState{},
                focus: :sidebar
            }
            |> StateHelpers.save_workspace_sync()

          _ ->
            next_tab = Enum.at(remaining, min(closed_idx, length(remaining) - 1))

            %{app | tabs: remaining}
            |> StateHelpers.hydrate_tab(next_tab)
            |> then(fn s ->
              cond do
                next_tab.kind == :table and s.focus in [:editor, :graph] ->
                  %{s | focus: :datagrid}

                next_tab.kind == :query and s.focus in [:datagrid, :graph] ->
                  %{s | focus: :editor}

                true ->
                  s
              end
            end)
            |> StateHelpers.save_workspace_sync()
        end

      true ->
        %{app | tabs: remaining}
        |> StateHelpers.save_workspace_sync()
    end
  end

  @doc "Switches active tab to `tab_id`."
  def switch_tab(%{active_tab_id: tab_id, active_view: view} = app, tab_id)
      when view != :graph_view,
      do: app

  def switch_tab(app, tab_id) do
    app = StateHelpers.persist_active_tab(app)

    case Enum.find(app.tabs, &(&1.id == tab_id)) do
      nil ->
        app

      target ->
        app
        |> StateHelpers.hydrate_tab(target)
        |> then(fn s ->
          cond do
            Map.get(target, :kind, :query) == :table and s.focus in [:editor, :graph] ->
              %{s | focus: :datagrid}

            Map.get(target, :kind, :query) == :query and s.focus in [:datagrid, :graph] ->
              %{s | focus: :editor}

            true ->
              s
          end
        end)
        |> StateHelpers.save_workspace_async()
    end
  end

  @doc "Cycles across open tabs by `delta`."
  def cycle_tab(%{tabs: []} = app, _delta), do: app

  def cycle_tab(%{tabs: tabs, active_tab_id: active_id} = app, delta) do
    idx = Enum.find_index(tabs, &(&1.id == active_id)) || 0
    cnt = length(tabs)
    target = Enum.at(tabs, rem(idx + delta + cnt, cnt))
    if target, do: switch_tab(app, target.id), else: app
  end

  @doc "Restores persisted query tabs from `Strata.WorkspaceStore`."
  def restore_workspace_tabs(app) do
    case Strata.WorkspaceStore.load() do
      %{tabs: saved_tabs, active_tab_id: saved_active_id} = ws ->
        closed = Map.get(ws, :closed_tabs, [])
        ai_open? = Map.get(ws, :ai_panel_open, false) == true

        if is_list(saved_tabs) and saved_tabs != [] do
          restored =
            Enum.map(saved_tabs, fn t ->
              StateHelpers.build_query_tab(t.id, t.name,
                profile_id: t.profile_id,
                content: t.content,
                cursor: t.cursor,
                ai_session_id: t.ai_session_id,
                ai_session_provider: Map.get(t, :ai_session_provider),
                ai_applied_msg_id: t.ai_applied_msg_id,
                ai_messages: t.ai_messages
              )
            end)

          target_tab =
            Enum.find(restored, &(&1.id == saved_active_id)) || List.first(restored)

          restored_app =
            %{app | tabs: restored, closed_tabs: closed, ai: %{app.ai | panel_open: ai_open?}}
            |> StateHelpers.hydrate_tab(target_tab)

          {restored_app, true}
        else
          {%{app | closed_tabs: closed, ai: %{app.ai | panel_open: ai_open?}}, false}
        end

      _ ->
        {app, false}
    end
  end

  @doc "Prompts before quitting when one or more tabs have uncommitted edits."
  def handle_quit_request(state) do
    case dirty_tabs_info(state) do
      [] ->
        {:stop, state}

      [single] ->
        modal =
          ConfirmModal.new(
            kind: :quit_with_dirty_tabs,
            tab_id: single.tab.id,
            tab_name: single.tab.name,
            dirty_count: single.staged_count,
            inline_editing?: single.inline_editing?,
            can_commit?: true,
            focused_field: :cancel_button
          )

        {:noreply, StateHelpers.push_modal(state, modal)}

      many ->
        modal =
          ConfirmModal.new(
            kind: :quit_with_dirty_tabs,
            tab_id: nil,
            tab_name: Enum.map_join(many, ", ", & &1.tab.name),
            dirty_count: Enum.sum(Enum.map(many, & &1.staged_count)),
            inline_editing?: Enum.any?(many, & &1.inline_editing?),
            can_commit?: false,
            focused_field: :cancel_button
          )

        {:noreply, StateHelpers.push_modal(state, modal)}
    end
  end

  defp dirty_tabs_info(app) do
    persisted = StateHelpers.persist_active_tab(app)

    Enum.flat_map(persisted.tabs, fn tab ->
      {staged_count, inline_editing?} = StateHelpers.dirty_state_for_tab(persisted, tab)

      if staged_count > 0 or inline_editing? do
        [%{tab: tab, staged_count: staged_count, inline_editing?: inline_editing?}]
      else
        []
      end
    end)
  end

  @doc "Opens a new SQL Editor tab pre-filled with a SELECT matching the active table/filter/sort."
  def open_table_in_sql_editor(%{selected_table: tbl} = app, collapse_fn)
      when is_binary(tbl) and tbl != "" do
    tab = StateHelpers.active_tab(app)
    profile = StateHelpers.resolve_tab_profile(app, tab)
    driver = (profile && profile.driver) || :postgres
    schema = (tab && Map.get(tab, :schema)) || app.selected_schema
    grid = app.datagrid_state || DataGrid.new()
    qualified = Sidebar.qualify_table(driver, tbl, schema)

    filter_spec =
      cond do
        is_map(app.active_filter) ->
          app.active_filter

        app.filter_bar.open and
            (String.trim(app.filter_bar.text || "") != "" or
               app.filter_bar.op in [:is_null, :is_not_null]) ->
          %{
            mode: :builder,
            column: app.filter_bar.col || "* All",
            op: app.filter_bar.op || :contains,
            value: app.filter_bar.text || ""
          }

        true ->
          nil
      end

    sql = build_editable_table_sql(driver, qualified, grid, filter_spec)

    app
    |> collapse_fn.()
    |> open_tab(content: sql, profile_id: profile && profile.id)
    |> Map.put(:status_message, "Opened '#{tbl}' query in SQL Editor")
  end

  def open_table_in_sql_editor(app, _collapse_fn), do: open_tab(app)

  defp build_editable_table_sql(driver, qualified, grid, nil) do
    order_sql =
      case grid.sort_by do
        {col, dir} when is_binary(col) and dir in [:asc, :desc] ->
          "\nORDER BY #{Strata.Adapter.quote_identifier(driver, col)} #{if dir == :asc, do: "ASC", else: "DESC"}"

        _ ->
          ""
      end

    "SELECT *\nFROM #{qualified}#{order_sql}\nLIMIT 200;"
  end

  defp build_editable_table_sql(driver, qualified, grid, filter_spec) do
    sample_row = List.first(grid.rows) || []

    case Strata.QueryBuilder.build_filter_select(
           driver,
           qualified,
           grid.columns,
           filter_spec,
           order_by: grid.sort_by,
           sample_row: sample_row
         ) do
      {:ok, {sql, params}} ->
        inline_sql_params(driver, sql, params)

      {:error, _} ->
        build_editable_table_sql(driver, qualified, grid, nil)
    end
  end

  defp inline_sql_params(_driver, sql, []), do: sql

  defp inline_sql_params(driver, sql, params) do
    if Strata.Adapter.normalize_driver(driver) == :postgres do
      param_tuple = List.to_tuple(params)

      Regex.replace(~r/\$(\d+)\b/, sql, fn full, num_str ->
        idx = String.to_integer(num_str) - 1

        if idx >= 0 and idx < tuple_size(param_tuple) do
          format_sql_literal(elem(param_tuple, idx))
        else
          full
        end
      end)
    else
      [first | rest] = String.split(sql, "?")

      {acc, _remaining} =
        Enum.reduce(rest, {[first], params}, fn part, {chunks, rem_params} ->
          case rem_params do
            [val | tail] -> {[part, format_sql_literal(val) | chunks], tail}
            [] -> {[part, "?" | chunks], []}
          end
        end)

      acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp format_sql_literal(nil), do: "NULL"
  defp format_sql_literal(val) when is_integer(val) or is_float(val), do: to_string(val)
  defp format_sql_literal(true), do: "TRUE"
  defp format_sql_literal(false), do: "FALSE"

  defp format_sql_literal(val) when is_binary(val) do
    rendered = if String.valid?(val), do: val, else: Strata.Formatter.sanitize_cell(val)
    "'" <> String.replace(rendered, "'", "''") <> "'"
  end

  defp format_sql_literal(val), do: "'" <> String.replace(to_string(val), "'", "''") <> "'"
end
