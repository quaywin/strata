defmodule Strata.UI.Handlers.FilterBar do
  @moduledoc """
  Handlers for the Unified Filter & Sort Bar.
  Delegates dropdown pickers to `FilterDropdown` and query execution/clearing to `FilterQuery`.
  """

  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Handlers.{FilterDropdown, FilterQuery, Tabs}
  alias Strata.UI.State.FilterBarState
  alias Strata.UI.StateHelpers

  defdelegate apply_smart_filter(app), to: FilterQuery

  defdelegate apply_filter_query_result(state, tab_id, where_clause, order_by_clause, result),
    to: FilterQuery

  defdelegate clear_table_filter(app, refresh_table_fn), to: FilterQuery

  defdelegate run_filter_query(
                app,
                profile,
                tab_id,
                schema,
                table_name,
                columns,
                sample_row,
                sort_by,
                filter_spec
              ),
              to: FilterQuery

  defdelegate open_filter_dropdown(app, kind), to: FilterDropdown
  defdelegate select_filter_dropdown_item(app, item, callbacks), to: FilterDropdown

  @doc "Opens and focuses the Unified Filter & Sort Bar."
  def open_filter_bar(app, opts \\ [])

  def open_filter_bar(
        %{datagrid_state: %DataGrid{} = grid, filter_bar: %FilterBarState{} = fb} = app,
        opts
      ) do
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
          raw_val = Map.get(af, :value, "")
          safe_val = if is_nil(raw_val), do: "", else: Strata.Formatter.sanitize_cell(raw_val)
          {Map.get(af, :column, "* All"), Map.get(af, :op, :contains), safe_val}

        grid.mode == :selecting and grid.view_mode == :data and is_binary(selected_col) ->
          {selected_col, :contains, fb.text || ""}

        true ->
          {fb.col || "* All", fb.op || :contains, fb.text || ""}
      end

    ref = fb.ref || ExRatatui.text_input_new()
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
        "↕ Pick column to sort (↑/↓ enter · type to search · tab filter · esc close)"
      else
        "🔍 Filter & Sort: type value & enter · tab col/op/sort · ctrl+g sql tab · ctrl+l reset"
      end

    app
    |> StateHelpers.put_active_filter_bar(%{
      fb
      | open: true,
        focused: true,
        transient: transient?,
        focus_part: focus_part,
        col: col,
        op: op,
        ref: ref,
        text: to_string(initial_text),
        history_idx: nil,
        history_draft: nil,
        dropdown: explicit_dropdown,
        dropdown_idx: dropdown_idx,
        dropdown_search: ""
    })
    |> Map.merge(%{focus: :datagrid, status_message: status_msg})
  end

  def open_filter_bar(app, _opts), do: app

  @doc "Opens the Unified Filter & Sort Bar focused directly on the Sort column picker."
  def open_sort_picker(%{datagrid_state: %DataGrid{columns: cols}} = app) when cols != [] do
    open_filter_bar(app,
      focus: :sort,
      dropdown: :sort,
      transient: not app.filter_bar.open
    )
  end

  def open_sort_picker(app), do: app

  @doc "One-keystroke filter by the currently selected cell value (`=` / `Ctrl+F`)."
  def filter_by_selected_cell(
        %{datagrid_state: %DataGrid{mode: :selecting, view_mode: :data} = grid, filter_bar: fb} =
          app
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

      ref = fb.ref || ExRatatui.text_input_new()
      ExRatatui.text_input_set_value(ref, val_str)

      app
      |> StateHelpers.put_active_filter_bar(%{
        fb
        | open: true,
          focused: false,
          transient: false,
          focus_part: :value,
          col: col_name,
          op: op,
          ref: ref,
          text: val_str
      })
      |> apply_smart_filter()
    else
      open_filter_bar(app)
    end
  end

  def filter_by_selected_cell(app), do: open_filter_bar(app)

  @doc "Handles key events when the Unified Filter & Sort Bar has focus."
  def handle_filter_bar_key(%{filter_bar: %{dropdown: kind}} = app, key, callbacks)
      when kind in [:column, :op, :sort] do
    FilterDropdown.handle_filter_dropdown_key(app, key, callbacks)
  end

  def handle_filter_bar_key(%{filter_bar: fb} = app, key, callbacks) do
    case key do
      {:ctrl, "l"} ->
        clear_table_filter(app, callbacks.refresh_table)

      {:ctrl, "g"} ->
        Tabs.open_table_in_sql_editor(app, &collapse_transient_filter_bar/1)

      :tab ->
        FilterDropdown.cycle_filter_part(app, 1)

      :shift_tab ->
        FilterDropdown.cycle_filter_part(app, -1)

      {:ctrl, "v"} ->
        case Strata.Clipboard.paste() do
          {:ok, ""} -> app
          {:ok, text} -> callbacks.paste_text.(app, text)
          {:error, _} -> %{app | status_message: "📋 Paste failed (no OS clipboard tool)"}
        end

      :esc ->
        if fb.transient or (String.trim(fb.text || "") == "" and is_nil(app.active_filter)) do
          StateHelpers.put_active_filter_bar(app, %{
            fb
            | open: false,
              focused: false,
              transient: false,
              dropdown: nil
          })
        else
          StateHelpers.put_active_filter_bar(app, %{
            fb
            | focused: false,
              transient: false,
              dropdown: nil
          })
        end

      other ->
        case fb.focus_part do
          :column -> FilterDropdown.handle_filter_column_key(app, other)
          :op -> FilterDropdown.handle_filter_op_key(app, other)
          :sort -> FilterDropdown.handle_filter_sort_key(app, other)
          _ -> handle_filter_value_key(app, other, callbacks.refresh_table)
        end
    end
  end

  @doc "Collapses a transient sort-only filter bar."
  def collapse_transient_filter_bar(%{filter_bar: fb} = app) do
    if fb.transient do
      StateHelpers.put_active_filter_bar(app, %{
        fb
        | open: false,
          focused: false,
          transient: false,
          dropdown: nil,
          dropdown_search: ""
      })
    else
      StateHelpers.put_active_filter_bar(app, %{
        fb
        | focused: false,
          dropdown: nil,
          dropdown_search: ""
      })
    end
  end

  @doc "Processes a key press inside the filter value input."
  def handle_filter_value_key(%{filter_bar: fb} = app, key, refresh_table_fn) do
    case key do
      :enter ->
        raw =
          if fb.ref do
            ExRatatui.text_input_get_value(fb.ref)
          else
            fb.text || ""
          end

        trimmed = String.trim(raw)

        if trimmed == "" and fb.op not in [:is_null, :is_not_null] do
          clear_table_filter(app, refresh_table_fn)
        else
          app
          |> StateHelpers.put_active_filter_bar(%{
            fb
            | text: raw,
              focused: false,
              transient: false
          })
          |> apply_smart_filter()
        end

      :down ->
        if is_integer(fb.history_idx) do
          step_filter_history(app, -1)
        else
          app
          |> StateHelpers.put_active_filter_bar(%{fb | focused: false})
          |> Map.put(:status_message, "Grid focus (press [f] to edit filter)")
        end

      :up ->
        step_filter_history(app, 1)

      k when k in [{:ctrl, "u"}, {:ctrl, "k"}] ->
        if fb.ref, do: ExRatatui.text_input_set_value(fb.ref, "")
        StateHelpers.put_active_filter_bar(app, %{fb | text: "", history_idx: nil})

      other_key ->
        if fb.ref do
          if nif_key = StateHelpers.map_key_to_text_input(other_key) do
            ExRatatui.text_input_handle_key(fb.ref, nif_key)
          end

          new_text = ExRatatui.text_input_get_value(fb.ref)
          StateHelpers.put_active_filter_bar(app, %{fb | text: new_text, history_idx: nil})
        else
          app
        end
    end
  end

  defp step_filter_history(%{filter_bar: fb} = app, delta) do
    table_key = app.selected_table || "__query__"
    entries = Map.get(fb.history || %{}, table_key, [])

    if entries == [] do
      app
    else
      draft =
        fb.history_draft ||
          %{
            column: fb.col || "* All",
            op: fb.op || :contains,
            text: fb.text || ""
          }

      new_idx =
        case {fb.history_idx, delta} do
          {nil, 1} -> 0
          {nil, -1} -> nil
          {i, 1} -> min(length(entries) - 1, i + 1)
          {i, -1} -> if(i <= 0, do: nil, else: i - 1)
        end

      case new_idx do
        nil ->
          if fb.ref, do: ExRatatui.text_input_set_value(fb.ref, draft.text)

          StateHelpers.put_active_filter_bar(app, %{
            fb
            | history_idx: nil,
              history_draft: nil,
              col: draft.column,
              op: draft.op,
              text: draft.text
          })

        idx ->
          entry = Enum.at(entries, idx)
          if fb.ref, do: ExRatatui.text_input_set_value(fb.ref, entry.text)

          StateHelpers.put_active_filter_bar(app, %{
            fb
            | history_idx: idx,
              history_draft: draft,
              col: entry.column,
              op: entry.op,
              text: entry.text
          })
      end
    end
  end
end
