defmodule Strata.UI.Handlers.FilterDropdown do
  @moduledoc """
  Filter & Sort Bar dropdown pickers (`:column`, `:op`, `:sort`) and part-cycling
  handlers for `Strata.UI.Handlers.FilterBar`.
  """

  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Handlers.FilterQuery
  alias Strata.UI.{Renderer, StateHelpers}

  @doc "Opens the filter bar dropdown (`:column`, `:op`, or `:sort`)."
  def open_filter_dropdown(%{filter_bar: fb} = app, kind) when kind in [:column, :op, :sort] do
    grid = app.datagrid_state || DataGrid.new()

    idx =
      case kind do
        :column ->
          cols = ["* All" | grid.columns || []]
          Enum.find_index(cols, &(&1 == fb.col)) || 0

        :op ->
          ops = Strata.QueryBuilder.filter_operators()
          Enum.find_index(ops, &(&1 == fb.op)) || 0

        :sort ->
          case grid.sort_by do
            {col, _dir} -> Enum.find_index(grid.columns || [], &(to_string(&1) == col)) || 0
            _ -> 0
          end
      end

    StateHelpers.put_active_filter_bar(app, %{
      fb
      | open: true,
        focused: true,
        focus_part: kind,
        dropdown: kind,
        dropdown_idx: idx,
        dropdown_search: ""
    })
  end

  @doc "Applies a selected filter/sort dropdown item."
  def select_filter_dropdown_item(%{filter_bar: %{dropdown: :sort} = fb} = app, nil, _callbacks) do
    next_fb =
      if fb.transient do
        %{fb | open: false, focused: false, transient: false, dropdown: nil, dropdown_search: ""}
      else
        %{fb | dropdown: nil, dropdown_search: ""}
      end

    StateHelpers.put_active_filter_bar(app, next_fb)
  end

  def select_filter_dropdown_item(%{filter_bar: fb} = app, nil, _callbacks) do
    StateHelpers.put_active_filter_bar(app, %{fb | dropdown: nil, dropdown_search: ""})
  end

  def select_filter_dropdown_item(
        %{filter_bar: %{dropdown: :column} = fb} = app,
        %{value: val},
        _callbacks
      ) do
    StateHelpers.put_active_filter_bar(app, %{
      fb
      | col: val,
        transient: false,
        dropdown: nil,
        dropdown_search: "",
        focus_part: if(fb.op in [:is_null, :is_not_null], do: :op, else: :value)
    })
  end

  def select_filter_dropdown_item(
        %{filter_bar: %{dropdown: :op} = fb} = app,
        %{value: op},
        _callbacks
      ) do
    updated_fb = %{fb | op: op, transient: false, dropdown: nil, dropdown_search: ""}

    if op in [:is_null, :is_not_null] do
      app
      |> StateHelpers.put_active_filter_bar(%{updated_fb | focused: false, focus_part: :op})
      |> FilterQuery.apply_smart_filter()
    else
      StateHelpers.put_active_filter_bar(app, %{updated_fb | focus_part: :value})
    end
  end

  def select_filter_dropdown_item(
        %{filter_bar: %{dropdown: :sort} = fb} = app,
        %{kind: :clear},
        callbacks
      ) do
    next_fb =
      if fb.transient do
        %{fb | open: false, focused: false, transient: false, dropdown: nil, dropdown_search: ""}
      else
        %{fb | focus_part: :value, dropdown: nil, dropdown_search: ""}
      end

    app
    |> StateHelpers.put_active_filter_bar(next_fb)
    |> callbacks.clear_sort.()
  end

  def select_filter_dropdown_item(
        %{filter_bar: %{dropdown: :sort} = fb} = app,
        %{kind: :column, col_idx: col_idx},
        callbacks
      )
      when is_integer(col_idx) do
    next_fb =
      if fb.transient do
        %{fb | open: false, focused: false, transient: false, dropdown: nil, dropdown_search: ""}
      else
        %{fb | focus_part: :value, dropdown: nil, dropdown_search: ""}
      end

    app
    |> StateHelpers.put_active_filter_bar(next_fb)
    |> callbacks.sort_by_col.(col_idx)
  end

  @doc "Handles keys while a filter bar dropdown (`:column`, `:op`, `:sort`) is open."
  def handle_filter_dropdown_key(%{filter_bar: fb} = app, key, callbacks) do
    layout = Renderer.layout(app.window_size, app.active_view)
    dd = Renderer.filter_dropdown_data(app, layout.datagrid)
    items = (dd && dd.items) || []
    max_idx = max(0, length(items) - 1)

    case key do
      :esc ->
        next_fb =
          if fb.transient do
            %{
              fb
              | open: false,
                focused: false,
                transient: false,
                dropdown: nil,
                dropdown_search: ""
            }
          else
            %{fb | dropdown: nil, dropdown_search: ""}
          end

        StateHelpers.put_active_filter_bar(app, next_fb)

      :tab ->
        app
        |> StateHelpers.put_active_filter_bar(%{fb | dropdown: nil, dropdown_search: ""})
        |> cycle_filter_part(1)

      :shift_tab ->
        app
        |> StateHelpers.put_active_filter_bar(%{fb | dropdown: nil, dropdown_search: ""})
        |> cycle_filter_part(-1)

      :up ->
        next = if fb.dropdown_idx <= 0, do: max_idx, else: fb.dropdown_idx - 1
        StateHelpers.put_active_filter_bar(app, %{fb | dropdown_idx: next})

      :down ->
        next = if fb.dropdown_idx >= max_idx, do: 0, else: fb.dropdown_idx + 1
        StateHelpers.put_active_filter_bar(app, %{fb | dropdown_idx: next})

      :home ->
        StateHelpers.put_active_filter_bar(app, %{fb | dropdown_idx: 0})

      :end ->
        StateHelpers.put_active_filter_bar(app, %{fb | dropdown_idx: max_idx})

      k
      when k == :enter or
             (k in [:space, " "] and (fb.dropdown == :op or fb.dropdown_search in ["", nil])) ->
        item = Enum.at(items, min(fb.dropdown_idx, max_idx))
        select_filter_dropdown_item(app, item, callbacks)

      k when k in [:space, " "] and fb.dropdown in [:column, :sort] ->
        StateHelpers.put_active_filter_bar(app, %{
          fb
          | dropdown_search: (fb.dropdown_search || "") <> " ",
            dropdown_idx: 0
        })

      :backspace when fb.dropdown in [:column, :sort] ->
        s = fb.dropdown_search || ""
        new_s = String.slice(s, 0, max(0, String.length(s) - 1))
        StateHelpers.put_active_filter_bar(app, %{fb | dropdown_search: new_s, dropdown_idx: 0})

      k when is_binary(k) and fb.dropdown in [:column, :sort] ->
        if String.length(k) == 1 do
          StateHelpers.put_active_filter_bar(app, %{
            fb
            | dropdown_search: (fb.dropdown_search || "") <> k,
              dropdown_idx: 0
          })
        else
          app
        end

      {:ctrl, "l"} ->
        FilterQuery.clear_table_filter(app, callbacks.refresh_table)

      _ ->
        app
    end
  end

  @doc "Cycles focused filter bar control part (`:column`, `:op`, `:value`, `:sort`)."
  def cycle_filter_part(%{filter_bar: fb} = app, delta) do
    parts =
      if fb.op in [:is_null, :is_not_null],
        do: [:column, :op, :sort],
        else: [:column, :op, :value, :sort]

    idx = Enum.find_index(parts, &(&1 == fb.focus_part)) || 0
    next = Enum.at(parts, rem(idx + delta + length(parts), length(parts)))
    StateHelpers.put_active_filter_bar(app, %{fb | focus_part: next, transient: false})
  end

  @doc "Handles keys when `:column` pill is focused."
  def handle_filter_column_key(%{filter_bar: fb} = app, key) do
    cols = ["* All" | (app.datagrid_state && app.datagrid_state.columns) || []]

    case key do
      :left ->
        StateHelpers.put_active_filter_bar(app, %{fb | col: cycle_list_item(cols, fb.col, -1)})

      :right ->
        StateHelpers.put_active_filter_bar(app, %{fb | col: cycle_list_item(cols, fb.col, 1)})

      k when k in [:down, :up, :enter, :space, " "] ->
        open_filter_dropdown(app, :column)

      ch when is_binary(ch) ->
        if String.length(ch) == 1 do
          app
          |> open_filter_dropdown(:column)
          |> then(fn next_app ->
            StateHelpers.put_active_filter_bar(next_app, %{
              next_app.filter_bar
              | dropdown_search: ch,
                dropdown_idx: 0
            })
          end)
        else
          app
        end

      _ ->
        app
    end
  end

  @doc "Handles keys when `:op` pill is focused."
  def handle_filter_op_key(%{filter_bar: fb} = app, key) do
    ops = Strata.QueryBuilder.filter_operators()

    case key do
      :left ->
        StateHelpers.put_active_filter_bar(app, %{fb | op: cycle_list_item(ops, fb.op, -1)})

      :right ->
        StateHelpers.put_active_filter_bar(app, %{fb | op: cycle_list_item(ops, fb.op, 1)})

      k when k in [:down, :up, :enter, :space, " "] ->
        open_filter_dropdown(app, :op)

      _ ->
        app
    end
  end

  @doc "Handles keys when `:sort` pill is focused."
  def handle_filter_sort_key(app, key) do
    case key do
      k when k in [:down, :up, :enter, :space, " "] ->
        open_filter_dropdown(app, :sort)

      ch when is_binary(ch) ->
        if String.length(ch) == 1 do
          app
          |> open_filter_dropdown(:sort)
          |> then(fn next_app ->
            StateHelpers.put_active_filter_bar(next_app, %{
              next_app.filter_bar
              | dropdown_search: ch,
                dropdown_idx: 0
            })
          end)
        else
          app
        end

      _ ->
        app
    end
  end

  defp cycle_list_item(list, current, delta) do
    idx = Enum.find_index(list, &(&1 == current)) || 0
    cnt = length(list)
    Enum.at(list, rem(idx + delta + cnt, cnt))
  end
end
