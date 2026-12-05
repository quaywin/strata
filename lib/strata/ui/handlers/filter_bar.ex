defmodule Strata.UI.Handlers.FilterBar do
  @moduledoc """
  Handlers for the Unified Filter & Sort Bar, filter dropdowns, smart filter queries,
  and per-table filter history.
  """

  alias Strata.UI.Components.{DataGrid, Sidebar}
  alias Strata.UI.Handlers.Tabs
  alias Strata.UI.{Renderer, StateHelpers}

  @doc "Opens and focuses the Unified Filter & Sort Bar."
  def open_filter_bar(app, opts \\ [])

  def open_filter_bar(%{datagrid_state: %DataGrid{} = grid} = app, opts) do
    all_cols? = Keyword.get(opts, :all_columns, false)
    explicit_focus = Keyword.get(opts, :focus)
    explicit_dropdown = Keyword.get(opts, :dropdown)
    transient? = Keyword.get(opts, :transient, false)

    {_r, c} = grid.selected_cell
    selected_col = Enum.at(grid.columns, c)

    {col, op, initial_text} =
      cond do
        all_cols? ->
          {"* All", :contains, ""}

        is_map(app.active_filter) ->
          af = app.active_filter
          {Map.get(af, :column, "* All"), Map.get(af, :op, :contains), Map.get(af, :value, "")}

        grid.mode == :selecting and grid.view_mode == :data and is_binary(selected_col) ->
          {selected_col, :contains, app.filter_bar_text || ""}

        true ->
          {app.filter_bar_col || "* All", app.filter_bar_op || :contains,
           app.filter_bar_text || ""}
      end

    ref = app.filter_bar_ref || ExRatatui.text_input_new()
    ExRatatui.text_input_set_value(ref, to_string(initial_text))

    focus_part =
      explicit_focus ||
        if(op in [:is_null, :is_not_null], do: :op, else: :value)

    dropdown_idx =
      if explicit_dropdown == :sort do
        case grid.sort_by do
          {sort_col, _dir} -> Enum.find_index(grid.columns, &(to_string(&1) == sort_col)) || 0
          _ -> 0
        end
      else
        0
      end

    status_msg =
      if explicit_dropdown == :sort do
        "↕ Pick column to sort (↑/↓ Enter · type to search · Tab Filter · Esc close)"
      else
        "🔍 Filter & Sort: type value & Enter · Tab Col/Op/Sort · Ctrl+G SQL Tab · Ctrl+L Reset"
      end

    %{
      app
      | focus: :datagrid,
        filter_bar_open: true,
        filter_bar_focused: true,
        filter_bar_transient: transient?,
        filter_bar_focus_part: focus_part,
        filter_bar_col: col,
        filter_bar_op: op,
        filter_bar_ref: ref,
        filter_bar_text: to_string(initial_text),
        filter_history_idx: nil,
        filter_history_draft: nil,
        filter_dropdown: explicit_dropdown,
        filter_dropdown_idx: dropdown_idx,
        filter_dropdown_search: "",
        status_message: status_msg
    }
  end

  def open_filter_bar(app, _opts), do: app

  @doc "Opens the Unified Filter & Sort Bar focused directly on the Sort column picker."
  def open_sort_picker(%{datagrid_state: %DataGrid{columns: cols}} = app) when cols != [] do
    open_filter_bar(app,
      focus: :sort,
      dropdown: :sort,
      transient: not app.filter_bar_open
    )
  end

  def open_sort_picker(app), do: app

  @doc "One-keystroke filter by the currently selected cell value (`Shift+F`)."
  def filter_by_selected_cell(
        %{datagrid_state: %DataGrid{mode: :selecting, view_mode: :data} = grid} = app
      )
      when grid.columns != [] do
    {r, c} = grid.selected_cell
    row = DataGrid.effective_row_at(grid, r) || []
    col_name = Enum.at(grid.columns, c)
    raw_val = Enum.at(row, c, nil)

    if is_binary(col_name) do
      {op, val_str} =
        if is_nil(raw_val) do
          {:is_null, ""}
        else
          {:=, Strata.Formatter.sanitize_cell(raw_val)}
        end

      ref = app.filter_bar_ref || ExRatatui.text_input_new()
      ExRatatui.text_input_set_value(ref, val_str)

      app
      |> Map.put(:filter_bar_open, true)
      |> Map.put(:filter_bar_focused, false)
      |> Map.put(:filter_bar_transient, false)
      |> Map.put(:filter_bar_focus_part, :value)
      |> Map.put(:filter_bar_col, col_name)
      |> Map.put(:filter_bar_op, op)
      |> Map.put(:filter_bar_ref, ref)
      |> Map.put(:filter_bar_text, val_str)
      |> apply_smart_filter()
    else
      open_filter_bar(app)
    end
  end

  def filter_by_selected_cell(app), do: open_filter_bar(app)

  @doc "Handles key events when the Unified Filter & Sort Bar has focus."
  def handle_filter_bar_key(%{filter_dropdown: kind} = app, key, callbacks)
      when kind in [:column, :op, :sort] do
    handle_filter_dropdown_key(app, key, callbacks)
  end

  def handle_filter_bar_key(app, key, callbacks) do
    case key do
      {:ctrl, "l"} ->
        clear_table_filter(app, callbacks.refresh_table)

      {:ctrl, "g"} ->
        Tabs.open_table_in_sql_editor(app, &collapse_transient_filter_bar/1)

      :tab ->
        cycle_filter_part(app, 1)

      :shift_tab ->
        cycle_filter_part(app, -1)

      {:ctrl, "v"} ->
        case Strata.Clipboard.paste() do
          {:ok, ""} -> app
          {:ok, text} -> callbacks.paste_text.(app, text)
          {:error, _} -> %{app | status_message: "📋 Paste failed (no OS clipboard tool)"}
        end

      :esc ->
        if app.filter_bar_transient or
             (String.trim(app.filter_bar_text || "") == "" and is_nil(app.active_filter)) do
          %{
            app
            | filter_bar_open: false,
              filter_bar_focused: false,
              filter_bar_transient: false,
              filter_dropdown: nil
          }
        else
          %{app | filter_bar_focused: false, filter_bar_transient: false, filter_dropdown: nil}
        end

      other ->
        case app.filter_bar_focus_part do
          :column -> handle_filter_column_key(app, other)
          :op -> handle_filter_op_key(app, other)
          :sort -> handle_filter_sort_key(app, other)
          _ -> handle_filter_value_key(app, other, callbacks.refresh_table)
        end
    end
  end

  @doc "Applies the current filter bar spec against the DB or query state."
  def apply_smart_filter(app) do
    grid = app.datagrid_state || DataGrid.new()

    if app.active_view == :table_view and is_binary(app.selected_table) and
         StateHelpers.dirty_grid?(grid) do
      %{
        app
        | filter_bar_focused: false,
          status_message: "⚠️ Commit (Ctrl+S) or Revert (Ctrl+Z) changes before filtering"
      }
    else
      do_apply_smart_filter(app, grid)
    end
  end

  @doc "Applies `:filter_query_finished` async result onto the target tab."
  def apply_filter_query_result(state, tab_id, where_clause, order_by_clause, result) do
    target_tab = Enum.find(state.tabs, &(&1.id == tab_id))
    old_grid = (target_tab && target_tab.datagrid_state) || state.datagrid_state

    case result do
      {:ok, %{columns: cols, rows: rows}} ->
        existing_total = old_grid && old_grid.total_db_rows
        existing_pks = (old_grid && old_grid.primary_keys) || []
        existing_sort = old_grid && old_grid.sort_by
        {_old_r, old_c} = (old_grid && old_grid.selected_cell) || {0, 0}
        old_col_offset = (old_grid && old_grid.col_offset) || 0
        old_mode = (old_grid && old_grid.mode) || :browsing
        max_c = max(0, length(cols) - 1)

        grid =
          DataGrid.new(cols, rows,
            has_more: false,
            loading_more: false,
            total_db_rows: existing_total,
            primary_keys: existing_pks,
            sort_by: existing_sort,
            selected_cell: {0, min(old_c, max_c)},
            col_offset: min(old_col_offset, max_c),
            mode: old_mode
          )

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn tab -> %{tab | datagrid_state: grid} end)
        |> Map.put(
          :status_message,
          "Filter applied (#{length(rows)} rows): #{where_clause} #{order_by_clause}"
        )

      {:error, reason} ->
        msg = Strata.Formatter.format_error(reason)
        %{state | status_message: "❌ Filter SQL error: #{msg}"}
    end
  end

  @doc "Clears any active table filter and closes the inline filter bar."
  def clear_table_filter(app, refresh_table_fn) when is_function(refresh_table_fn, 2) do
    had_active_filter? = not is_nil(app.active_filter)

    if had_active_filter? and app.active_view == :table_view and is_binary(app.selected_table) and
         StateHelpers.dirty_grid?(app.datagrid_state) do
      %{
        app
        | filter_bar_focused: false,
          status_message: "⚠️ Commit (Ctrl+S) or Revert (Ctrl+Z) changes before clearing filter"
      }
    else
      if app.filter_bar_ref, do: ExRatatui.text_input_set_value(app.filter_bar_ref, "")

      base = %{
        app
        | active_filter: nil,
          filter_bar_open: false,
          filter_bar_focused: false,
          filter_bar_transient: false,
          filter_bar_focus_part: :value,
          filter_bar_col: "* All",
          filter_bar_op: :contains,
          filter_bar_text: "",
          filter_history_idx: nil,
          filter_history_draft: nil,
          filter_dropdown: nil,
          filter_dropdown_idx: 0,
          filter_dropdown_search: ""
      }

      if had_active_filter? and app.active_view == :table_view and is_binary(app.selected_table) do
        base
        |> refresh_table_fn.(force: true)
        |> Map.put(:status_message, "Filter cleared — showing full table")
      else
        %{base | status_message: "Filter bar closed"}
      end
    end
  end

  @doc "Collapses a transient sort-only filter bar."
  def collapse_transient_filter_bar(app) do
    if app.filter_bar_transient do
      %{
        app
        | filter_bar_open: false,
          filter_bar_focused: false,
          filter_bar_transient: false,
          filter_dropdown: nil,
          filter_dropdown_search: ""
      }
    else
      %{app | filter_bar_focused: false, filter_dropdown: nil, filter_dropdown_search: ""}
    end
  end

  @doc "Opens the filter bar dropdown (`:column`, `:op`, or `:sort`)."
  def open_filter_dropdown(app, kind) when kind in [:column, :op, :sort] do
    grid = app.datagrid_state || DataGrid.new()

    idx =
      case kind do
        :column ->
          cols = ["* All" | grid.columns || []]
          Enum.find_index(cols, &(&1 == app.filter_bar_col)) || 0

        :op ->
          ops = Strata.QueryBuilder.filter_operators()
          Enum.find_index(ops, &(&1 == app.filter_bar_op)) || 0

        :sort ->
          case grid.sort_by do
            {col, _dir} -> Enum.find_index(grid.columns || [], &(to_string(&1) == col)) || 0
            _ -> 0
          end
      end

    %{
      app
      | filter_bar_open: true,
        filter_bar_focused: true,
        filter_bar_focus_part: kind,
        filter_dropdown: kind,
        filter_dropdown_idx: idx,
        filter_dropdown_search: ""
    }
  end

  @doc "Applies a selected filter/sort dropdown item."
  def select_filter_dropdown_item(%{filter_dropdown: :sort} = app, nil, _callbacks) do
    base = %{app | filter_dropdown: nil, filter_dropdown_search: ""}

    if app.filter_bar_transient do
      %{base | filter_bar_open: false, filter_bar_focused: false, filter_bar_transient: false}
    else
      base
    end
  end

  def select_filter_dropdown_item(app, nil, _callbacks) do
    %{app | filter_dropdown: nil, filter_dropdown_search: ""}
  end

  def select_filter_dropdown_item(%{filter_dropdown: :column} = app, %{value: val}, _callbacks) do
    %{
      app
      | filter_bar_col: val,
        filter_bar_transient: false,
        filter_dropdown: nil,
        filter_dropdown_search: "",
        filter_bar_focus_part:
          if(app.filter_bar_op in [:is_null, :is_not_null], do: :op, else: :value)
    }
  end

  def select_filter_dropdown_item(%{filter_dropdown: :op} = app, %{value: op}, _callbacks) do
    updated = %{
      app
      | filter_bar_op: op,
        filter_bar_transient: false,
        filter_dropdown: nil,
        filter_dropdown_search: ""
    }

    if op in [:is_null, :is_not_null] do
      apply_smart_filter(%{updated | filter_bar_focused: false, filter_bar_focus_part: :op})
    else
      %{updated | filter_bar_focus_part: :value}
    end
  end

  def select_filter_dropdown_item(%{filter_dropdown: :sort} = app, %{kind: :clear}, callbacks) do
    app
    |> Map.put(:filter_dropdown, nil)
    |> Map.put(:filter_dropdown_search, "")
    |> then(fn a ->
      if a.filter_bar_transient do
        %{a | filter_bar_open: false, filter_bar_focused: false, filter_bar_transient: false}
      else
        %{a | filter_bar_focus_part: :value}
      end
    end)
    |> callbacks.clear_sort.()
  end

  def select_filter_dropdown_item(
        %{filter_dropdown: :sort} = app,
        %{kind: :column, col_idx: col_idx},
        callbacks
      )
      when is_integer(col_idx) do
    app
    |> Map.put(:filter_dropdown, nil)
    |> Map.put(:filter_dropdown_search, "")
    |> then(fn a ->
      if a.filter_bar_transient do
        %{a | filter_bar_open: false, filter_bar_focused: false, filter_bar_transient: false}
      else
        %{a | filter_bar_focus_part: :value}
      end
    end)
    |> callbacks.sort_by_col.(col_idx)
  end

  @doc "Processes a key press inside the filter value input."
  def handle_filter_value_key(app, key, refresh_table_fn) do
    case key do
      :enter ->
        raw =
          if app.filter_bar_ref do
            ExRatatui.text_input_get_value(app.filter_bar_ref)
          else
            app.filter_bar_text || ""
          end

        trimmed = String.trim(raw)

        if trimmed == "" and app.filter_bar_op not in [:is_null, :is_not_null] do
          clear_table_filter(app, refresh_table_fn)
        else
          app
          |> Map.put(:filter_bar_text, raw)
          |> Map.put(:filter_bar_focused, false)
          |> Map.put(:filter_bar_transient, false)
          |> apply_smart_filter()
        end

      :down ->
        if is_integer(app.filter_history_idx) do
          step_filter_history(app, -1)
        else
          %{
            app
            | filter_bar_focused: false,
              status_message: "Grid focus (press [f] to edit filter)"
          }
        end

      :up ->
        step_filter_history(app, 1)

      k when k in [{:ctrl, "u"}, {:ctrl, "k"}] ->
        if app.filter_bar_ref, do: ExRatatui.text_input_set_value(app.filter_bar_ref, "")
        %{app | filter_bar_text: "", filter_history_idx: nil}

      other_key ->
        if app.filter_bar_ref do
          if nif_key = StateHelpers.map_key_to_text_input(other_key) do
            ExRatatui.text_input_handle_key(app.filter_bar_ref, nif_key)
          end

          new_text = ExRatatui.text_input_get_value(app.filter_bar_ref)
          %{app | filter_bar_text: new_text, filter_history_idx: nil}
        else
          app
        end
    end
  end

  defp handle_filter_dropdown_key(app, key, callbacks) do
    layout = Renderer.layout(app.window_size, app.active_view)
    dd = Renderer.filter_dropdown_data(app, layout.datagrid)
    items = (dd && dd.items) || []
    max_idx = max(0, length(items) - 1)

    case key do
      :esc ->
        if app.filter_bar_transient do
          %{
            app
            | filter_bar_open: false,
              filter_bar_focused: false,
              filter_bar_transient: false,
              filter_dropdown: nil,
              filter_dropdown_search: ""
          }
        else
          %{app | filter_dropdown: nil, filter_dropdown_search: ""}
        end

      :tab ->
        %{app | filter_dropdown: nil, filter_dropdown_search: ""}
        |> cycle_filter_part(1)

      :shift_tab ->
        %{app | filter_dropdown: nil, filter_dropdown_search: ""}
        |> cycle_filter_part(-1)

      :up ->
        next = if app.filter_dropdown_idx <= 0, do: max_idx, else: app.filter_dropdown_idx - 1
        %{app | filter_dropdown_idx: next}

      :down ->
        next = if app.filter_dropdown_idx >= max_idx, do: 0, else: app.filter_dropdown_idx + 1
        %{app | filter_dropdown_idx: next}

      :home ->
        %{app | filter_dropdown_idx: 0}

      :end ->
        %{app | filter_dropdown_idx: max_idx}

      :backspace when app.filter_dropdown in [:column, :sort] ->
        s = app.filter_dropdown_search || ""
        new_s = String.slice(s, 0, max(0, String.length(s) - 1))
        %{app | filter_dropdown_search: new_s, filter_dropdown_idx: 0}

      k when is_binary(k) and app.filter_dropdown in [:column, :sort] ->
        if String.length(k) == 1 do
          %{
            app
            | filter_dropdown_search: (app.filter_dropdown_search || "") <> k,
              filter_dropdown_idx: 0
          }
        else
          app
        end

      k when k in [:enter, :space] ->
        item = Enum.at(items, min(app.filter_dropdown_idx, max_idx))
        select_filter_dropdown_item(app, item, callbacks)

      {:ctrl, "l"} ->
        clear_table_filter(app, callbacks.refresh_table)

      _ ->
        app
    end
  end

  defp cycle_filter_part(app, delta) do
    parts =
      if app.filter_bar_op in [:is_null, :is_not_null],
        do: [:column, :op, :sort],
        else: [:column, :op, :value, :sort]

    idx = Enum.find_index(parts, &(&1 == app.filter_bar_focus_part)) || 0
    next = Enum.at(parts, rem(idx + delta + length(parts), length(parts)))
    %{app | filter_bar_focus_part: next, filter_bar_transient: false}
  end

  defp handle_filter_column_key(app, key) do
    cols = ["* All" | (app.datagrid_state && app.datagrid_state.columns) || []]

    case key do
      :left ->
        %{app | filter_bar_col: cycle_list_item(cols, app.filter_bar_col, -1)}

      :right ->
        %{app | filter_bar_col: cycle_list_item(cols, app.filter_bar_col, 1)}

      k when k in [:down, :up, :enter, :space] ->
        open_filter_dropdown(app, :column)

      ch when is_binary(ch) ->
        if String.length(ch) == 1 do
          open_filter_dropdown(app, :column)
          |> Map.put(:filter_dropdown_search, ch)
          |> Map.put(:filter_dropdown_idx, 0)
        else
          app
        end

      _ ->
        app
    end
  end

  defp handle_filter_op_key(app, key) do
    ops = Strata.QueryBuilder.filter_operators()

    case key do
      :left -> %{app | filter_bar_op: cycle_list_item(ops, app.filter_bar_op, -1)}
      :right -> %{app | filter_bar_op: cycle_list_item(ops, app.filter_bar_op, 1)}
      k when k in [:down, :up, :enter, :space] -> open_filter_dropdown(app, :op)
      _ -> app
    end
  end

  defp handle_filter_sort_key(app, key) do
    case key do
      k when k in [:down, :up, :enter, :space] ->
        open_filter_dropdown(app, :sort)

      ch when is_binary(ch) ->
        if String.length(ch) == 1 do
          open_filter_dropdown(app, :sort)
          |> Map.put(:filter_dropdown_search, ch)
          |> Map.put(:filter_dropdown_idx, 0)
        else
          app
        end

      _ ->
        app
    end
  end

  defp step_filter_history(app, delta) do
    table_key = app.selected_table || "__query__"
    entries = Map.get(app.filter_history || %{}, table_key, [])

    if entries == [] do
      app
    else
      draft =
        app.filter_history_draft ||
          %{
            column: app.filter_bar_col || "* All",
            op: app.filter_bar_op || :contains,
            text: app.filter_bar_text || ""
          }

      new_idx =
        case {app.filter_history_idx, delta} do
          {nil, 1} -> 0
          {nil, -1} -> nil
          {i, 1} -> min(length(entries) - 1, i + 1)
          {i, -1} -> if(i <= 0, do: nil, else: i - 1)
        end

      case new_idx do
        nil ->
          if app.filter_bar_ref,
            do: ExRatatui.text_input_set_value(app.filter_bar_ref, draft.text)

          %{
            app
            | filter_history_idx: nil,
              filter_history_draft: nil,
              filter_bar_col: draft.column,
              filter_bar_op: draft.op,
              filter_bar_text: draft.text
          }

        idx ->
          entry = Enum.at(entries, idx)

          if app.filter_bar_ref,
            do: ExRatatui.text_input_set_value(app.filter_bar_ref, entry.text)

          %{
            app
            | filter_history_idx: idx,
              filter_history_draft: draft,
              filter_bar_col: entry.column,
              filter_bar_op: entry.op,
              filter_bar_text: entry.text
          }
      end
    end
  end

  defp cycle_list_item(list, current, delta) do
    idx = Enum.find_index(list, &(&1 == current)) || 0
    cnt = length(list)
    Enum.at(list, rem(idx + delta + cnt, cnt))
  end

  defp do_apply_smart_filter(app, grid) do
    col = app.filter_bar_col || "* All"
    op = app.filter_bar_op || :contains
    val = app.filter_bar_text || ""
    op_lbl = Strata.QueryBuilder.operator_label(op)

    summary =
      if op in [:is_null, :is_not_null],
        do: "#{col} #{op_lbl}",
        else: "#{col} #{op_lbl} #{val}"

    filter_spec = %{mode: :builder, column: col, op: op, value: val, summary: summary}

    tab = StateHelpers.active_tab(app)
    tab_id = tab && tab.id
    table_name = app.selected_table
    profile = StateHelpers.resolve_tab_profile(app, tab)
    schema = (tab && Map.get(tab, :schema)) || app.selected_schema

    app =
      app
      |> Map.put(:active_filter, filter_spec)
      |> push_filter_history(filter_spec)

    if is_binary(table_name) and profile != nil do
      qualified = Sidebar.qualify_table(profile.driver, table_name, schema)
      sample_row = List.first(grid.rows) || []

      case Strata.QueryBuilder.build_filter_select(
             profile.driver,
             qualified,
             grid.columns,
             filter_spec,
             order_by: grid.sort_by,
             sample_row: sample_row
           ) do
        {:ok, {sql, params}} ->
          caller = self()

          Strata.TaskRunner.start(fn ->
            res = Strata.ConnectionWorker.execute_query_for_profile(profile, sql, params)
            send(caller, {:filter_query_finished, tab_id, filter_spec.summary, "", res})
          end)

          %{app | status_message: "⏳ Filtering: #{filter_spec.summary}..."}

        {:error, reason} ->
          %{app | status_message: "❌ Filter error: #{Strata.Formatter.format_error(reason)}"}
      end
    else
      %{app | status_message: "Filter applied: #{filter_spec.summary}"}
    end
  end

  defp push_filter_history(app, filter_spec) do
    text = String.trim(to_string(filter_spec[:value] || ""))
    op = filter_spec[:op] || :contains

    if text == "" and op not in [:is_null, :is_not_null] do
      app
    else
      table_key = app.selected_table || "__query__"
      entry = %{column: filter_spec[:column] || "* All", op: op, text: text}
      existing = Map.get(app.filter_history || %{}, table_key, [])
      updated = [entry | Enum.reject(existing, &(&1 == entry))] |> Enum.take(10)

      %{
        app
        | filter_history: Map.put(app.filter_history || %{}, table_key, updated),
          filter_history_idx: nil
      }
    end
  end
end
