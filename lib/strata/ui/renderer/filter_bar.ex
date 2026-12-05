defmodule Strata.UI.Renderer.FilterBar do
  @moduledoc """
  Rendering and hit-test geometry helpers for the Unified Filter & Sort Bar
  and its floating dropdowns (`:column`, `:op`, `:sort`).
  """

  alias ExRatatui.Style
  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Renderer.Layout

  @doc """
  Computes the floating dropdown geometry and items for the Unified Filter & Sort Bar
  (`:column`, `:op`, or `:sort`), returning `nil` when closed.
  """
  @spec filter_dropdown_data(map(), Layout.rect()) :: map() | nil
  def filter_dropdown_data(app, total_area) do
    kind = Map.get(app, :filter_dropdown)
    filter_open? = Map.get(app, :filter_bar_open, false)

    if kind in [:column, :op, :sort] and filter_open? do
      %{filter_area: f_area} = Layout.datagrid_areas(total_area, app)

      if f_area do
        build_dropdown_data(app, kind, f_area, total_area)
      else
        nil
      end
    else
      nil
    end
  end

  defp build_dropdown_data(app, kind, f_area, total_area) do
    rects = filter_bar_rects(f_area, app)

    anchor =
      case kind do
        :column -> rects.col_rect
        :op -> rects.op_rect
        :sort -> rects.sort_rect
      end

    grid = Map.get(app, :datagrid_state) || DataGrid.new()

    search =
      String.downcase(String.trim(to_string(Map.get(app, :filter_dropdown_search, ""))))

    items = dropdown_items(kind, grid, search)

    box_w = if kind == :op, do: 26, else: 32
    max_w = max(18, total_area.width - 2)
    w = min(box_w, max_w)
    x = min(anchor.x, max(total_area.x, total_area.x + total_area.width - w - 1))
    y = f_area.y + 3
    max_h = max(4, total_area.y + total_area.height - y)
    h = min(min(13, max_h), max(3, length(items) + 2))

    idx = min(max(0, Map.get(app, :filter_dropdown_idx, 0)), max(0, length(items) - 1))

    %{
      kind: kind,
      rect: %{x: x, y: y, width: w, height: h},
      items: items,
      selected_index: idx,
      search: Map.get(app, :filter_dropdown_search, "")
    }
  end

  defp dropdown_items(:column, grid, search) do
    cols = ["* All" | grid.columns || []]

    cols
    |> Enum.map(fn c ->
      val = to_string(c)
      lbl = if c == "* All", do: "* All (every column)", else: val
      %{value: val, label: lbl}
    end)
    |> Enum.filter(fn item ->
      search == "" or String.contains?(String.downcase(item.value), search)
    end)
    |> Enum.sort_by(fn item ->
      low = String.downcase(item.value)
      if search != "" and String.starts_with?(low, search), do: 0, else: 1
    end)
  end

  defp dropdown_items(:op, _grid, _search) do
    Enum.map(Strata.QueryBuilder.filter_operators(), fn op ->
      %{value: op, label: op_dropdown_label(op)}
    end)
  end

  defp dropdown_items(:sort, grid, search) do
    col_items =
      (grid.columns || [])
      |> Enum.with_index()
      |> Enum.map(fn {col_name, col_idx} ->
        name_str = to_string(col_name)

        dir_suffix =
          case grid.sort_by do
            {^name_str, :asc} -> "  ▲ (ASC)"
            {^name_str, :desc} -> "  ▼ (DESC)"
            _ -> ""
          end

        %{kind: :column, col_idx: col_idx, name: name_str, label: name_str <> dir_suffix}
      end)
      |> Enum.filter(fn item ->
        search == "" or String.contains?(String.downcase(item.name), search)
      end)
      |> Enum.sort_by(fn item ->
        low = String.downcase(item.name)
        if search != "" and String.starts_with?(low, search), do: 0, else: 1
      end)

    if grid.sort_by != nil and search == "" do
      col_items ++ [%{kind: :clear, col_idx: nil, name: "", label: "✕ Clear Sort"}]
    else
      col_items
    end
  end

  defp op_dropdown_label(:contains), do: "contains  (chứa)"
  defp op_dropdown_label(:starts_with), do: "starts with"
  defp op_dropdown_label(:=), do: "=   (equals)"
  defp op_dropdown_label(:!=), do: "!=  (not equals)"
  defp op_dropdown_label(:>), do: ">   (greater)"
  defp op_dropdown_label(:<), do: "<   (less)"
  defp op_dropdown_label(:>=), do: ">=  (greater/eq)"
  defp op_dropdown_label(:<=), do: "<=  (less/eq)"
  defp op_dropdown_label(:is_null), do: "IS NULL"
  defp op_dropdown_label(:is_not_null), do: "IS NOT NULL"
  defp op_dropdown_label(other), do: to_string(other)

  @doc """
  Renders the floating dropdown overlay for the Filter & Sort Bar if open.
  """
  def render_dropdown(app, total_area) do
    case filter_dropdown_data(app, total_area) do
      nil ->
        []

      %{kind: kind, rect: rect, items: items, selected_index: idx, search: search} ->
        dd_rect = Layout.to_rect(rect)
        clear_w = %ExRatatui.Widgets.Clear{}

        title =
          case kind do
            :column when search != "" -> " Column: #{search}▏ "
            :column -> " Select Column (type to search) "
            :op -> " Select Operator "
            :sort when search != "" -> " ↕ Sort: #{search}▏ "
            :sort -> " ↕ Sort by Column (Enter/Esc) "
          end

        list_items =
          if items == [] do
            ["(No matching columns)"]
          else
            Enum.map(items, & &1.label)
          end

        list_w = %ExRatatui.Widgets.List{
          items: list_items,
          selected: if(items == [], do: 0, else: idx),
          highlight_symbol: "▸ ",
          highlight_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
          block: %ExRatatui.Widgets.Block{
            title: title,
            borders: [:all],
            border_type: :rounded,
            border_style: %Style{fg: :yellow}
          }
        }

        [{clear_w, dd_rect}, {list_w, dd_rect}]
    end
  end

  defp sort_pill_text(app) do
    grid = Map.get(app, :datagrid_state)

    case grid && Map.get(grid, :sort_by) do
      {col, dir} ->
        arrow = if dir == :asc, do: "▲", else: "▼"
        short_col = truncate_label(to_string(col), 12)
        " ↕ #{short_col} #{arrow} ▾ "

      _ ->
        " ↕ Sort ▾ "
    end
  end

  defp truncate_label(str, max_len) do
    if String.length(str) > max_len do
      String.slice(str, 0, max(1, max_len - 1)) <> "…"
    else
      str
    end
  end

  @doc """
  Computes sub-widget rectangles inside the Unified Filter & Sort Bar.
  """
  @spec filter_bar_rects(Layout.rect(), map()) :: map()
  def filter_bar_rects(f_area, app) do
    inner_x = f_area.x + 1
    inner_y = f_area.y + 1
    clear_w = 3
    run_w = 5

    right_edge = f_area.x + f_area.width - 1
    clear_x = max(inner_x + 12, right_edge - clear_w)
    run_x = max(inner_x + 6, clear_x - 1 - run_w)

    sort_text = sort_pill_text(app)
    sort_w = min(max(10, div(f_area.width, 4)), max(10, String.length(sort_text)))
    sort_x = max(inner_x + 6, run_x - 1 - sort_w)

    clear_rect = %{x: clear_x, y: inner_y, width: clear_w, height: 1}
    run_rect = %{x: run_x, y: inner_y, width: run_w, height: 1}
    sort_rect = %{x: sort_x, y: inner_y, width: sort_w, height: 1}

    avail = max(6, sort_x - inner_x - 1)
    col_str = Map.get(app, :filter_bar_col, "* All") || "* All"
    op = Map.get(app, :filter_bar_op, :contains) || :contains
    op_label = Strata.QueryBuilder.operator_label(op)

    col_text = " #{col_str} ▾ "
    op_text = " #{op_label} ▾ "

    col_w = min(max(10, div(avail, 3)), max(9, String.length(col_text)))
    op_w = min(max(8, div(avail, 4) + 2), max(6, String.length(op_text)))
    val_x = inner_x + col_w + 1 + op_w + 1
    val_w = max(4, sort_x - val_x - 1)

    %{
      col_rect: %{x: inner_x, y: inner_y, width: col_w, height: 1},
      op_rect: %{x: inner_x + col_w + 1, y: inner_y, width: op_w, height: 1},
      val_rect: %{x: val_x, y: inner_y, width: val_w, height: 1},
      sort_rect: sort_rect,
      run_rect: run_rect,
      clear_rect: clear_rect
    }
  end

  @doc """
  Renders the inline Filter & Sort Bar widgets for `f_area`.
  """
  def render(_app, nil), do: []

  def render(app, f_area) do
    focused? = Map.get(app, :filter_bar_focused, false)
    focus_part = Map.get(app, :filter_bar_focus_part, :value)
    border_fg = if focused?, do: :yellow, else: :cyan

    title =
      if focused? do
        " 🔍 Filter & Sort (Enter/[Run] Apply · ↑ History · Tab Col/Op/Sort · Ctrl+G SQL Tab · Ctrl+L Reset) "
      else
        " 🔍 Active Filter & Sort ([f] Edit · [o] Sort · [Ctrl+G] SQL Tab · [Ctrl+L] Reset · [Esc] Hide) "
      end

    f_rect = Layout.to_rect(f_area)

    outer_block = %ExRatatui.Widgets.Block{
      title: title,
      borders: [:all],
      border_type: :rounded,
      border_style: %Style{fg: border_fg}
    }

    rects = filter_bar_rects(f_area, app)

    sort_style =
      cond do
        focused? and focus_part == :sort ->
          %Style{fg: :black, bg: :yellow, modifiers: [:bold]}

        get_in(app, [Access.key(:datagrid_state), Access.key(:sort_by)]) != nil ->
          %Style{fg: :black, bg: :cyan, modifiers: [:bold]}

        true ->
          %Style{fg: :white, bg: :dark_gray, modifiers: [:bold]}
      end

    action_widgets = [
      {%ExRatatui.Widgets.Paragraph{text: sort_pill_text(app), style: sort_style},
       Layout.to_rect(rects.sort_rect)},
      {%ExRatatui.Widgets.Paragraph{
         text: "[Run]",
         style: %Style{fg: :black, bg: :green, modifiers: [:bold]}
       }, Layout.to_rect(rects.run_rect)},
      {%ExRatatui.Widgets.Paragraph{
         text: "[×]",
         style: %Style{fg: :white, bg: :red, modifiers: [:bold]}
       }, Layout.to_rect(rects.clear_rect)}
    ]

    value_widgets = render_filter_value_widget(app, rects.val_rect, focused?, focus_part)

    col_str = Map.get(app, :filter_bar_col, "* All") || "* All"
    op = Map.get(app, :filter_bar_op, :contains) || :contains
    op_label = Strata.QueryBuilder.operator_label(op)

    col_style =
      if focused? and focus_part == :column,
        do: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
        else: %Style{fg: :white, bg: :dark_gray, modifiers: [:bold]}

    op_style =
      if focused? and focus_part == :op,
        do: %Style{fg: :black, bg: :yellow, modifiers: [:bold]},
        else: %Style{fg: :yellow, bg: :dark_gray, modifiers: [:bold]}

    left_widgets = [
      {%ExRatatui.Widgets.Paragraph{text: " #{col_str} ▾ ", style: col_style},
       Layout.to_rect(rects.col_rect)},
      {%ExRatatui.Widgets.Paragraph{text: " #{op_label} ▾ ", style: op_style},
       Layout.to_rect(rects.op_rect)}
    ]

    [{outer_block, f_rect}] ++ left_widgets ++ value_widgets ++ action_widgets
  end

  defp render_filter_value_widget(app, v_rect, focused?, focus_part) do
    op = Map.get(app, :filter_bar_op, :contains)
    no_val_needed? = op in [:is_null, :is_not_null]
    rect = Layout.to_rect(v_rect)

    cond do
      no_val_needed? ->
        [
          {%ExRatatui.Widgets.Paragraph{
             text: "(no value needed — Enter to apply)",
             style: %Style{fg: :dark_gray}
           }, rect}
        ]

      focused? and focus_part == :value and not is_nil(Map.get(app, :filter_bar_ref)) ->
        [
          {%ExRatatui.Widgets.TextInput{
             state: app.filter_bar_ref,
             style: %Style{fg: :white, bg: :dark_gray},
             cursor_style: %Style{fg: :black, bg: :yellow, modifiers: [:bold]}
           }, rect}
        ]

      true ->
        raw_txt = Map.get(app, :filter_bar_text, "")
        txt = if raw_txt == "", do: "type value to filter...", else: raw_txt

        style =
          if raw_txt == "",
            do: %Style{fg: :dark_gray},
            else: %Style{fg: :white}

        [{%ExRatatui.Widgets.Paragraph{text: txt, style: style}, rect}]
    end
  end
end
