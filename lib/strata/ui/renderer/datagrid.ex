defmodule Strata.UI.Renderer.DataGrid do
  @moduledoc """
  Rendering helpers for the DataGrid viewport, scrollbars, inline cell editor,
  and composition with FilterBar and Inspector overlays.
  """

  alias ExRatatui.Style
  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Renderer.{FilterBar, Inspector, Layout}

  @doc """
  Renders the DataGrid pane together with FilterBar, Inspector Drawer, and Filter dropdowns.
  """
  def render_with_meta(app, total_area) do
    %{filter_area: filter_area, grid_area: area, inspector_area: inspector_area} =
      Layout.datagrid_areas(total_area, app)

    grid = app.datagrid_state || DataGrid.new()
    base_len = DataGrid.base_row_count(grid)
    total_loaded_rows = DataGrid.effective_row_count(grid)
    {r_idx, c_idx} = grid.selected_cell
    fg = if app.focus == :datagrid, do: :yellow, else: :cyan

    title = build_grid_title(app, grid, total_loaded_rows)

    {viewport_h, max_width} = DataGrid.viewport_dims(area)
    max_top = max(0, total_loaded_rows - viewport_h)
    scroll_top = aligned_scroll_top(grid, r_idx, viewport_h, max_top)
    grid_ver = get_in(app, [:versions, :grid]) || 0

    rows_cache_key =
      {grid_ver, grid.version, grid.ets_tab_id, grid.ets_row_count, grid.total_rows, scroll_top,
       grid.col_offset, grid.mode, grid.view_mode, grid.sort_by, grid.columns, grid.pending_edits,
       grid.pending_inserts, grid.pending_deletes, grid.diff_cells,
       if(is_nil(grid.ets_tab_id), do: grid.rows, else: nil), max_width, viewport_h}

    {max_off, col_offset, visible_columns, visible_col_count, active_col_widths, widths,
     string_rows, string_header} =
      Strata.UI.Cache.fetch_latest(:strata_datagrid_rows_cache, rows_cache_key, fn ->
        display_rows = DataGrid.effective_rows_slice(grid, scroll_top, viewport_h)
        a_w = DataGrid.static_widths(grid)
        m_off = DataGrid.max_col_offset(a_w, max_width)
        c_off = min(grid.col_offset || 0, m_off)
        vis_raw_cols = Enum.slice(grid.columns, c_off, length(grid.columns))
        act_col_widths = DataGrid.column_widths_from_all_w(a_w, max_width, c_off)
        vis_col_count = length(act_col_widths)
        vis_cols = Enum.take(vis_raw_cols, vis_col_count)

        w_list = build_column_widths(vis_cols, act_col_widths)

        s_rows =
          format_visible_rows(
            display_rows,
            grid,
            scroll_top,
            base_len,
            c_off,
            vis_col_count,
            act_col_widths,
            max_width
          )

        s_header = format_header(vis_cols, grid.sort_by)
        {m_off, c_off, vis_cols, vis_col_count, act_col_widths, w_list, s_rows, s_header}
      end)

    local_row_idx = (r_idx || 0) - scroll_top
    local_col_idx = (c_idx || 0) - col_offset

    selected_row =
      if grid.mode == :selecting and string_rows != [] and local_row_idx >= 0 and
           local_row_idx < length(string_rows),
         do: local_row_idx,
         else: nil

    selected_col =
      if grid.mode == :selecting and visible_columns != [] and local_col_idx >= 0 and
           local_col_idx < length(visible_columns),
         do: local_col_idx,
         else: nil

    has_h_scrollbar? = length(grid.columns) > visible_col_count
    scroll_indicator = col_scroll_indicator(col_offset, visible_col_count, length(grid.columns))
    title_with_indicator = title <> scroll_indicator

    bottom_titles =
      if not has_h_scrollbar? and total_loaded_rows > viewport_h do
        [
          %ExRatatui.Widgets.Block.Title{
            content:
              " #{scroll_top + 1}-#{min(total_loaded_rows, scroll_top + viewport_h)}/#{total_loaded_rows} ",
            position: :bottom,
            alignment: :right,
            style: %Style{fg: :dark_gray}
          }
        ]
      else
        []
      end

    highlight_st =
      if grid.mode == :selecting, do: %Style{fg: :black, bg: :yellow}, else: %Style{}

    cell_highlight_st =
      if grid.mode == :selecting,
        do: %Style{fg: :white, bg: :green, modifiers: [:bold]},
        else: %Style{}

    widget = %ExRatatui.Widgets.Table{
      header: if(string_header != [], do: string_header, else: nil),
      rows: string_rows,
      widths: widths,
      selected: selected_row,
      selected_column: selected_col,
      highlight_symbol: "",
      highlight_spacing: :never,
      header_style: %Style{fg: :yellow, modifiers: [:bold]},
      highlight_style: highlight_st,
      cell_highlight_style: cell_highlight_st,
      block: %ExRatatui.Widgets.Block{
        title: " #{title_with_indicator} ",
        titles: bottom_titles,
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: fg}
      }
    }

    rect = Layout.to_rect(area)

    v_scrollbar =
      if total_loaded_rows > viewport_h do
        [
          {%ExRatatui.Widgets.Scrollbar{
             orientation: :vertical_right,
             content_length: max_top,
             position: scroll_top,
             thumb_symbol: "┃",
             track_symbol: "│",
             begin_symbol: "▲",
             end_symbol: "▼",
             thumb_style: %Style{fg: :yellow, modifiers: [:bold]},
             track_style: %Style{fg: :dark_gray}
           }, rect}
        ]
      else
        []
      end

    h_scrollbar =
      if length(grid.columns) > visible_col_count do
        [
          {%ExRatatui.Widgets.Scrollbar{
             orientation: :horizontal_bottom,
             content_length: max(1, max_off),
             position: col_offset,
             thumb_symbol: "━",
             track_symbol: "─",
             begin_symbol: "◀",
             end_symbol: "▶",
             thumb_style: %Style{fg: :yellow, modifiers: [:bold]},
             track_style: %Style{fg: :dark_gray}
           }, rect}
        ]
      else
        []
      end

    throbber_overlay = render_throbber_overlay(app, grid, area)

    inline_overlay =
      render_inline_cell_input(app, grid, area, scroll_top, col_offset, active_col_widths)

    filter_widgets = FilterBar.render(app, filter_area)
    {inspector_widgets, inspector_regions} = Inspector.render_with_meta(app, grid, inspector_area)
    dropdown_widgets = FilterBar.render_dropdown(app, total_area)

    widgets =
      filter_widgets ++
        [{widget, rect}] ++
        v_scrollbar ++
        h_scrollbar ++
        throbber_overlay ++
        inline_overlay ++
        inspector_widgets ++
        dropdown_widgets

    rendered =
      case widgets do
        [single] -> single
        list -> list
      end

    {rendered, inspector_regions}
  end

  defp build_grid_title(app, grid, total_loaded_rows) do
    dirty = DataGrid.dirty_count(grid)
    dirty_badge = if dirty > 0, do: " [💾 #{dirty} Pending]", else: ""
    filter_badge = if Map.get(app, :active_filter) != nil, do: " [🔍 FILTERED]", else: ""

    sort_badge =
      case grid.sort_by do
        {col, :asc} -> " [↕ #{col} ▲]"
        {col, :desc} -> " [↕ #{col} ▼]"
        _ -> ""
      end

    mode_badge =
      cond do
        grid.editing_cell != nil -> " [EDITING · enter stage · ctrl+n NULL · esc cancel]"
        grid.view_mode == :structure -> " [STRUCTURE]"
        grid.mode == :selecting -> " [SELECT]"
        true -> " [v:Select]"
      end

    loading_badge = if grid.loading_more, do: " [⏳ Loading...]", else: ""

    active_tab =
      Enum.find(Map.get(app, :tabs) || [], &(&1.id == Map.get(app, :active_tab_id)))

    watch_badge =
      if active_tab && Map.get(active_tab, :watch_enabled?, false), do: " [👁️ WATCH]", else: ""

    total_db_rows = grid.total_db_rows

    row_count_label =
      if is_integer(total_db_rows) and grid.view_mode == :data do
        "#{total_loaded_rows}/#{total_db_rows} rows"
      else
        "#{total_loaded_rows} rows"
      end

    more_status =
      cond do
        grid.view_mode == :structure -> "schema"
        grid.loading_more -> "loading..."
        grid.has_more -> "scroll for more"
        true -> "all loaded"
      end

    case Map.get(app, :active_view) do
      :table_view ->
        tbl = Map.get(app, :selected_table)

        if tbl,
          do:
            "TABLE: #{tbl} (#{row_count_label} - #{more_status})#{watch_badge}#{sort_badge}#{filter_badge}#{dirty_badge}#{loading_badge}#{mode_badge}",
          else: "TABLE VIEW#{watch_badge}#{loading_badge}#{mode_badge}"

      :query_view ->
        more_part = if grid.has_more or grid.loading_more, do: " - #{more_status}", else: ""

        "QUERY RESULT GRID (#{row_count_label}#{more_part})#{watch_badge}#{sort_badge}#{dirty_badge}#{loading_badge}#{mode_badge}"

      _ ->
        "RESULT DATA GRID (#{row_count_label})#{sort_badge}#{dirty_badge}#{mode_badge}"
    end
  end

  defp aligned_scroll_top(grid, r_idx, viewport_h, max_top) do
    if grid.mode == :selecting and r_idx != nil do
      cond do
        r_idx < (grid.scroll_offset || 0) -> max(0, r_idx)
        r_idx >= (grid.scroll_offset || 0) + viewport_h -> min(max_top, r_idx - viewport_h + 1)
        true -> min(grid.scroll_offset || 0, max_top)
      end
    else
      min(grid.scroll_offset || 0, max_top)
    end
  end

  defp build_column_widths([], _active_col_widths), do: [{:fill, 1}]

  defp build_column_widths(_visible_columns, active_col_widths) do
    {front, [_last_w]} = Enum.split(active_col_widths, -1)
    Enum.map(front, fn w -> {:length, w} end) ++ [{:fill, 1}]
  end

  defp format_visible_rows(
         display_rows,
         grid,
         scroll_top,
         base_len,
         col_offset,
         visible_col_count,
         active_col_widths,
         max_width
       ) do
    last_render_w = DataGrid.last_visible_col_width(active_col_widths, max_width)

    display_rows
    |> Enum.with_index()
    |> Enum.map(fn {row, rel_r} ->
      abs_r = scroll_top + rel_r
      deleted? = MapSet.member?(grid.pending_deletes, abs_r)
      inserted? = abs_r >= base_len
      visible_cells = Enum.slice(row, col_offset, visible_col_count)

      visible_cells
      |> Enum.zip(active_col_widths)
      |> Enum.with_index()
      |> Enum.map(fn {{cell_val, col_w}, local_c} ->
        abs_c = col_offset + local_c
        render_w = if local_c == visible_col_count - 1, do: last_render_w, else: col_w

        cond do
          deleted? ->
            format_staged_cell_span(cell_val, render_w, :deleted, local_c == 0)

          inserted? ->
            format_staged_cell_span(cell_val, render_w, :inserted, local_c == 0)

          Map.has_key?(grid.pending_edits, {abs_r, abs_c}) ->
            format_staged_cell_span(cell_val, render_w, :edited, true)

          MapSet.member?(grid.diff_cells || MapSet.new(), {abs_r, abs_c}) ->
            format_staged_cell_span(cell_val, render_w, :diff, true)

          true ->
            ellipsize_cell_span(Strata.Formatter.format_cell_span(cell_val, render_w), render_w)
        end
      end)
    end)
  end

  defp ellipsize_cell_span(%ExRatatui.Text.Span{content: text} = span, col_w)
       when is_binary(text) and col_w >= 4 do
    if String.length(text) > col_w do
      %{span | content: String.slice(text, 0, col_w - 1) <> "…"}
    else
      span
    end
  end

  defp ellipsize_cell_span(span, _col_w), do: span

  defp format_header(visible_columns, sort_by) do
    Enum.map(visible_columns, fn col_name ->
      name_str = to_string(col_name)

      case sort_by do
        {^name_str, :asc} -> name_str <> " ▲"
        {^name_str, :desc} -> name_str <> " ▼"
        _ -> name_str
      end
    end)
  end

  defp col_scroll_indicator(col_offset, visible_col_count, total_cols) do
    has_left_cols? = col_offset > 0
    has_right_cols? = col_offset + visible_col_count < total_cols

    cond do
      has_left_cols? and has_right_cols? ->
        " [◀ Cols #{col_offset + 1}-#{col_offset + visible_col_count}/#{total_cols} ▶]"

      has_left_cols? ->
        " [◀ Cols #{col_offset + 1}-#{col_offset + visible_col_count}/#{total_cols}]"

      has_right_cols? ->
        " [Cols 1-#{visible_col_count}/#{total_cols} ▶]"

      true ->
        ""
    end
  end

  defp render_throbber_overlay(app, grid, area) do
    if grid.loading_more and grid.columns == ["Status"] and area.width > 16 and area.height > 4 do
      t_rect = %ExRatatui.Layout.Rect{
        x: area.x + 2,
        y: area.y + 3,
        width: max(8, area.width - 4),
        height: 1
      }

      [
        {%ExRatatui.Widgets.Throbber{
           label: "Fetching data from database...",
           throbber_set: :braille,
           step: Map.get(app, :throbber_step, 0),
           style: %Style{fg: :yellow},
           throbber_style: %Style{fg: :cyan, modifiers: [:bold]}
         }, t_rect}
      ]
    else
      []
    end
  end

  defp format_staged_cell_span(val, col_w, kind, show_marker?) do
    style =
      case kind do
        :edited -> %Style{fg: :yellow, modifiers: [:bold]}
        :inserted -> %Style{fg: :green, modifiers: [:bold]}
        :deleted -> %Style{fg: :red, modifiers: [:crossed_out]}
        :diff -> %Style{fg: :cyan, modifiers: [:bold]}
      end

    marker =
      if show_marker? and col_w >= 4 do
        case kind do
          :edited -> "* "
          :inserted -> "+ "
          :deleted -> "- "
          :diff -> "Δ "
        end
      else
        ""
      end

    inner_w = max(1, col_w - String.length(marker))
    base_span = Strata.Formatter.format_cell_span(val, inner_w)

    ExRatatui.Text.Span.new(marker <> base_span.content, style: style)
    |> ellipsize_cell_span(col_w)
  end

  defp render_inline_cell_input(
         %{inline_input_ref: ref},
         %DataGrid{editing_cell: {edit_r, edit_c}},
         area,
         scroll_top,
         col_offset,
         active_col_widths
       )
       when not is_nil(ref) do
    edit_rel_r = edit_r - scroll_top
    edit_local_c = edit_c - col_offset
    viewport_h = max(1, area.height - 3)

    if edit_rel_r >= 0 and edit_rel_r < viewport_h and edit_local_c >= 0 and
         edit_local_c < length(active_col_widths) do
      offset_x =
        active_col_widths
        |> Enum.take(edit_local_c)
        |> Enum.reduce(0, fn w, acc -> acc + w + 1 end)

      cell_x = area.x + 1 + offset_x
      cell_y = area.y + 2 + edit_rel_r
      right_edge = area.x + area.width - 1

      raw_w =
        if edit_local_c == length(active_col_widths) - 1 do
          max(4, right_edge - cell_x)
        else
          Enum.at(active_col_widths, edit_local_c, 12)
        end

      cell_w = min(max(2, raw_w), max(2, right_edge - cell_x))

      input_rect = %ExRatatui.Layout.Rect{
        x: cell_x,
        y: cell_y,
        width: cell_w,
        height: 1
      }

      clear_widget = %ExRatatui.Widgets.Clear{}

      input_widget = %ExRatatui.Widgets.TextInput{
        state: ref,
        style: %Style{fg: :black, bg: :yellow},
        cursor_style: %Style{fg: :black, bg: :white, modifiers: [:bold]}
      }

      [{clear_widget, input_rect}, {input_widget, input_rect}]
    else
      []
    end
  end

  defp render_inline_cell_input(_app, _grid, _area, _scroll_top, _col_offset, _widths), do: []
end
