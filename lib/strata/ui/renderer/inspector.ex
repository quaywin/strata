defmodule Strata.UI.Renderer.Inspector do
  @moduledoc """
  Rendering and memoized formatting helpers for the right-hand Cell/Row Inspector Drawer.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Renderer.Layout

  @doc """
  Computes `{value_lines, summary_lines}` and scroll bounds for the Inspector Drawer.
  """
  def inspector_data(app, grid, i_area) do
    {r_idx, _c_idx} = grid.selected_cell
    row_vals = DataGrid.effective_row_at(grid, r_idx) || []
    total_rows = max(1, DataGrid.effective_row_count(grid))
    build_inspector_data(app, grid, row_vals, total_rows, i_area)
  end

  def inspector_data(app, grid, all_rows, i_area) when is_list(all_rows) do
    {r_idx, _c_idx} = grid.selected_cell
    row_vals = Enum.at(all_rows, r_idx, [])
    total_rows = max(1, length(all_rows))
    build_inspector_data(app, grid, row_vals, total_rows, i_area)
  end

  @doc """
  Renders the right-hand Inspector drawer widgets along with soft-wrap regions.
  """
  def render_with_meta(_app, _grid, nil), do: {[], []}

  def render_with_meta(app, grid, i_area) do
    data = inspector_data(app, grid, i_area)
    v_area = data.areas.value_area
    s_area = data.areas.summary_area

    v_scroll = min(get_in(app, [:inspector, :value_scroll]) || 0, data.max_value_scroll)

    v_visible_metas =
      data.value_line_metas |> Enum.drop(v_scroll) |> Enum.take(data.val_viewport_h)

    v_visible = Enum.map(v_visible_metas, & &1.line)

    v_titles =
      if data.max_value_scroll > 0 do
        [
          %ExRatatui.Widgets.Block.Title{
            content: " #{v_scroll + 1}/#{length(data.value_lines)} ",
            position: :bottom,
            alignment: :right,
            style: %Style{fg: :yellow}
          }
        ]
      else
        []
      end

    fk_hint =
      case data.fk_target do
        %{table: ref_t, column: ref_c} -> " 🔗→#{ref_t}.#{ref_c} [t]"
        _ -> ""
      end

    value_widget = %ExRatatui.Widgets.Paragraph{
      text: v_visible,
      block: %ExRatatui.Widgets.Block{
        title: " 🔍 #{data.col_name} [#{data.fmt_badge}]#{fk_hint} [p/esc] ",
        titles: v_titles,
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      }
    }

    v_rect = Layout.to_rect(v_area)

    value_scrollbar =
      if data.max_value_scroll > 0 do
        [
          {%ExRatatui.Widgets.Scrollbar{
             orientation: :vertical_right,
             content_length: max(1, data.max_value_scroll),
             position: v_scroll,
             thumb_symbol: "┃",
             track_symbol: "│",
             thumb_style: %Style{fg: :yellow},
             track_style: %Style{fg: :dark_gray}
           }, v_rect}
        ]
      else
        []
      end

    summary_widgets = render_summary_panel(app, data, s_area)
    regions = Layout.wrapped_region_for_rect(v_area, v_visible_metas)
    {[{value_widget, v_rect}] ++ value_scrollbar ++ summary_widgets, regions}
  end

  defp render_summary_panel(_app, _data, nil), do: []

  defp render_summary_panel(app, data, s_area) do
    s_scroll = min(get_in(app, [:inspector, :summary_scroll]) || 0, data.max_summary_scroll)
    s_visible = data.summary_lines |> Enum.drop(s_scroll) |> Enum.take(data.sum_viewport_h)
    s_rect = Layout.to_rect(s_area)

    s_titles =
      if data.max_summary_scroll > 0 do
        [
          %ExRatatui.Widgets.Block.Title{
            content: " #{s_scroll + 1}/#{length(data.summary_lines)} ",
            position: :bottom,
            alignment: :right,
            style: %Style{fg: :yellow}
          }
        ]
      else
        []
      end

    sum_widget = %ExRatatui.Widgets.Paragraph{
      text: s_visible,
      block: %ExRatatui.Widgets.Block{
        title: " 📋 Row #{data.row_idx + 1}/#{data.total_rows} Summary ",
        titles: s_titles,
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: :cyan}
      }
    }

    sum_scrollbar =
      if data.max_summary_scroll > 0 do
        [
          {%ExRatatui.Widgets.Scrollbar{
             orientation: :vertical_right,
             content_length: max(1, data.max_summary_scroll),
             position: s_scroll,
             thumb_symbol: "┃",
             track_symbol: "│",
             thumb_style: %Style{fg: :yellow},
             track_style: %Style{fg: :dark_gray}
           }, s_rect}
        ]
      else
        []
      end

    [{sum_widget, s_rect}] ++ sum_scrollbar
  end

  defp build_inspector_data(app, grid, row_vals, total_rows, i_area) do
    areas = Layout.inspector_areas(i_area)
    {r_idx, c_idx} = grid.selected_cell
    raw_cell = Enum.at(row_vals, c_idx, nil)
    col_name = Enum.at(grid.columns, c_idx, "Cell")
    max_line_w = max(8, i_area.width - 3)
    fmt = get_in(app, [:inspector, :format]) || :auto

    {value_metas, fmt_badge} =
      cached_inspector_value_lines(raw_cell, col_name, r_idx, fmt, max_line_w)

    value_lines = Enum.map(value_metas, & &1.line)
    summary_lines = cached_inspector_summary_lines(grid.columns, row_vals, c_idx, max_line_w)
    fk_target = Map.get(Map.get(grid, :foreign_keys) || %{}, col_name)

    val_vp = max(1, areas.value_area.height - 2)
    sum_vp = if areas.summary_area, do: max(1, areas.summary_area.height - 2), else: 1

    %{
      areas: areas,
      col_name: col_name,
      fk_target: fk_target,
      fmt_badge: fmt_badge,
      row_idx: r_idx,
      total_rows: total_rows,
      col_idx: c_idx,
      total_cols: max(1, length(grid.columns)),
      value_lines: value_lines,
      value_line_metas: value_metas,
      summary_lines: summary_lines,
      max_value_scroll: max(0, length(value_lines) - val_vp),
      max_summary_scroll: max(0, length(summary_lines) - sum_vp),
      val_viewport_h: val_vp,
      sum_viewport_h: sum_vp
    }
  end

  defp cached_inspector_summary_lines(columns, row_vals, c_idx, max_line_w) do
    Strata.UI.Cache.fetch(
      :strata_inspector_sum_cache,
      {columns, row_vals, c_idx, max_line_w},
      64,
      fn ->
        if columns != [] and row_vals != [] do
          columns
          |> Enum.zip(row_vals)
          |> Enum.with_index()
          |> Enum.map(fn {{c, v}, idx} ->
            active? = idx == c_idx
            prefix = if active?, do: "▸ ", else: "  "
            col_str = "#{c}: "
            avail_val = max(4, max_line_w - String.length(prefix) - String.length(col_str))
            val_str = Strata.Formatter.sanitize_cell_preview(v, avail_val)

            clipped_val =
              if String.length(val_str) > avail_val,
                do: String.slice(val_str, 0, avail_val - 1) <> "…",
                else: val_str

            val_style =
              cond do
                active? -> %Style{fg: :yellow, modifiers: [:bold]}
                is_nil(v) -> %Style{fg: :dark_gray}
                is_number(v) -> %Style{fg: :magenta}
                true -> %Style{fg: :white}
              end

            col_style =
              if active?, do: %Style{fg: :yellow, modifiers: [:bold]}, else: %Style{fg: :cyan}

            Line.new([
              Span.new(prefix, style: col_style),
              Span.new(col_str, style: col_style),
              Span.new(clipped_val, style: val_style)
            ])
          end)
        else
          [Line.new([Span.new("(No row selected)", style: %Style{fg: :dark_gray})])]
        end
      end
    )
  end

  defp cached_inspector_value_lines(raw_cell, col_name, r_idx, fmt, max_line_w) do
    Strata.UI.Cache.fetch(:strata_inspector_val_cache, {:v2, raw_cell, fmt, max_line_w}, 64, fn ->
      compute_inspector_value_lines(raw_cell, col_name, r_idx, fmt, max_line_w)
    end)
  end

  defp compute_inspector_value_lines(raw_cell, _col_name, _r_idx, fmt, max_line_w) do
    {detected_type, formatted_value} = Strata.Formatter.inspect_cell_value(raw_cell)

    cond do
      fmt == :raw ->
        {Strata.Formatter.wrap_text_lines_with_meta(inspect(raw_cell, pretty: true), max_line_w),
         "raw"}

      fmt == :text ->
        {Strata.Formatter.wrap_text_lines_with_meta(
           Strata.Formatter.format_cell_detail(raw_cell),
           max_line_w
         ), "text"}

      detected_type == :json ->
        {Strata.Formatter.highlight_json_lines_with_meta(formatted_value, max_line_w), "JSON"}

      detected_type == nil ->
        {[
           %{
             line:
               Line.new([Span.new("<NULL>", style: %Style{fg: :dark_gray, modifiers: [:bold]})]),
             continued?: false,
             text: "<NULL>"
           }
         ], "NULL"}

      detected_type == :uuid ->
        {Strata.Formatter.wrap_text_lines_with_meta(
           formatted_value,
           max_line_w,
           %Style{fg: :cyan}
         ), "UUID"}

      true ->
        {Strata.Formatter.wrap_text_lines_with_meta(
           formatted_value,
           max_line_w,
           %Style{fg: :white}
         ), to_string(detected_type)}
    end
  end
end
