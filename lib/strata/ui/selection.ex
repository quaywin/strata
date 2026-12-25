defmodule Strata.UI.Selection do
  @moduledoc """
  Handles drag-to-select text highlighting and automatic clipboard copy across
  TUI panes (`Inspector`, `SQL Editor`, `DataGrid`, `Sidebar`, and `Modals`)
  without requiring the user to hold `Shift`.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.Paragraph
  alias Strata.UI.Renderer

  @token_patterns [
    # UUID
    ~r/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/,
    # URL (exclude trailing sentence punctuation)
    ~r|https?://[^\s"'<>)\]}]*[^\s"'<>)\]},;.!?]|,
    # Bracketed IPv6 with optional port
    ~r/\[[0-9a-fA-F:]+\](?::\d{1,5})?/,
    # IPv4 (0..255 octets) with optional port or CIDR
    ~r/\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?::\d{1,5}|\/\d{1,2})?\b/,
    # Path (require left boundary so "a/b/c" does not match "/b/c")
    ~r/(?:^|[\s=:'"(,;\[\{])(\/(?:[^\s"'<>:,;)\]}]+))/
  ]

  @type point :: {non_neg_integer(), non_neg_integer()}
  @type bounds :: %{
          min_x: non_neg_integer(),
          max_x: non_neg_integer(),
          min_y: non_neg_integer(),
          max_y: non_neg_integer()
        }

  @doc """
  Captures a fast in-memory character grid of the currently rendered `app` screen
  using `ExRatatui.CellSession`, with any active selection overlay excluded.
  """
  @spec capture_screen(map()) :: map()
  def capture_screen(app) do
    {w, h} = Map.get(app, :window_size, {120, 40})
    w = max(1, w)
    h = max(1, h)

    clean_app =
      app
      |> Map.put(:selection, %Strata.UI.State.SelectionState{})
      |> Map.put(:selection_capture?, true)

    %{widgets: widgets, wrapped_regions: wrapped_regions} = Renderer.render_scene(clean_app)

    session = ExRatatui.CellSession.new(w, h)

    try do
      :ok = ExRatatui.CellSession.draw(session, widgets)
      snap = ExRatatui.CellSession.take_cells(session)

      non_ascii_syms =
        for cell <- snap.cells,
            not cell.skip,
            is_binary(cell.symbol),
            byte_size(cell.symbol) > 1 do
          cell.symbol
        end

      ensure_grapheme_widths_cached(non_ascii_syms)

      {rows, _prev_row, _skip_until} =
        Enum.reduce(snap.cells, {%{}, -1, -1}, fn cell, {acc, prev_row, skip_until} ->
          skip_until = if cell.row != prev_row, do: -1, else: skip_until

          {sym, next_skip_until} =
            if cell.skip or cell.col < skip_until do
              {"", skip_until}
            else
              s = cell.symbol || " "
              dw = grapheme_width(s)
              next_su = if dw > 1, do: cell.col + dw, else: skip_until
              {s, next_su}
            end

          row_map = Map.get(acc, cell.row, %{})
          {Map.put(acc, cell.row, Map.put(row_map, cell.col, sym)), cell.row, next_skip_until}
        end)

      wrap_regions =
        Map.new(wrapped_regions, fn %{bounds: b, rows: region_rows} ->
          resolved_rows =
            Map.new(region_rows, fn {row_y, %{continued?: cont?, text: text}} ->
              dw = display_width(text)

              end_x =
                if dw == 0,
                  do: b.min_x - 1,
                  else: min(b.max_x, b.min_x + dw - 1)

              {row_y, %{continued?: cont?, content_end_x: end_x}}
            end)

          {b, resolved_rows}
        end)

      %{width: w, height: h, rows: rows, wrap_regions: wrap_regions}
    after
      _ = ExRatatui.CellSession.close(session)
    end
  end

  @doc """
  Determines the inner content bounds `{min_x, max_x, min_y, max_y}` for a drag
  originating at `{ax, ay}` so multi-line selection stays cleanly inside one pane
  without bleeding across adjacent borders or panes.
  """
  @spec bounds_for_anchor(map(), point()) :: bounds()
  def bounds_for_anchor(app, {ax, ay}) do
    {w, h} = Map.get(app, :window_size, {120, 40})
    full = %{min_x: 0, max_x: max(0, w - 1), min_y: 0, max_y: max(0, h - 1)}

    cond do
      Map.get(app, :modals, []) != [] ->
        modal_area = Renderer.modal_area_for(app, {w, h})
        if inside_rect?(ax, ay, modal_area), do: inner_rect_bounds(modal_area), else: full

      true ->
        layout =
          Renderer.layout(
            {w, h},
            Map.get(app, :active_view, :table_view),
            ai_panel_open: get_in(app, [:ai, :panel_open]) == true
          )

        areas = Renderer.datagrid_areas(layout.datagrid, app)
        insp_areas = Renderer.inspector_areas(areas.inspector_area)
        filter_dd = Renderer.filter_dropdown_data(app, layout.datagrid)

        editor_comp =
          if layout.editor.height > 0,
            do: Renderer.editor_completion_rect(app, layout.editor),
            else: nil

        editor_rect = if layout.editor.height > 0, do: layout.editor, else: nil

        candidates =
          [
            filter_dd && filter_dd.rect,
            editor_comp,
            insp_areas && insp_areas.value_area,
            insp_areas && insp_areas.summary_area,
            areas.filter_area,
            areas.grid_area,
            Map.get(layout, :graph),
            Map.get(layout, :ai_panel),
            editor_rect,
            layout.tabs,
            layout.sidebar,
            layout.footer
          ]
          |> Enum.reject(&is_nil/1)

        case Enum.find(candidates, &inside_rect?(ax, ay, &1)) do
          nil ->
            full

          rect ->
            b = inner_rect_bounds(rect)

            # In SQL Editor, if drag starts in code region (past line-number gutter), keep selection inside code
            if rect == editor_rect do
              code_min_x = editor_code_min_x(app, editor_rect)

              if ax >= code_min_x and code_min_x <= b.max_x do
                %{b | min_x: code_min_x}
              else
                b
              end
            else
              b
            end
        end
    end
  end

  @doc """
  Computes ordered `{row_y, x_from, x_to}` line segments between `anchor` and `current`
  constrained inclusively within `bounds` so highlighted cells match mouse positions 1:1.
  """
  @spec selection_spans(point(), point(), bounds()) :: [{integer(), integer(), integer()}]
  def selection_spans({ax, ay}, {cx, cy}, bounds) do
    {sx, sy} = clamp_point({ax, ay}, bounds)
    {ex, ey} = clamp_point({cx, cy}, bounds)

    {{x0, y0}, {x1, y1}} =
      if sy < ey or (sy == ey and sx <= ex) do
        {{sx, sy}, {ex, ey}}
      else
        {{ex, ey}, {sx, sy}}
      end

    Enum.map(y0..y1, fn y ->
      cond do
        y0 == y1 -> {y, x0, x1}
        y == y0 -> {y, x0, bounds.max_x}
        y == y1 -> {y, bounds.min_x, x1}
        true -> {y, bounds.min_x, bounds.max_x}
      end
    end)
  end

  @doc """
  Extracts clean text from the captured `screen` across the dragged selection range,
  joining soft-wrapped continuation lines seamlessly while preserving real `\\n` breaks.
  """
  @spec extract_text(map(), point(), point(), bounds()) :: String.t()
  def extract_text(%{rows: rows} = screen, anchor, current, bounds) do
    region_rows = Map.get(Map.get(screen, :wrap_regions, %{}), bounds, %{})

    selection_spans(anchor, current, bounds)
    |> Enum.map(fn {y, x_from, x_to} ->
      row_map = Map.get(rows, y, %{})
      meta = Map.get(region_rows, y)

      {effective_to, trim_trailing?} =
        case meta do
          %{content_end_x: end_x} when x_to >= end_x -> {end_x, false}
          %{content_end_x: _end_x} -> {x_to, false}
          nil -> {x_to, true}
        end

      text =
        if effective_to < x_from do
          ""
        else
          {_adj_from, _adj_to, raw} =
            read_span_text(row_map, x_from, effective_to, bounds.min_x, bounds.max_x,
              overlay?: false
            )

          if trim_trailing?, do: String.trim_trailing(raw), else: raw
        end

      %{
        text: text,
        continued?: meta != nil and meta.continued?,
        reached_end?: meta != nil and x_to >= meta.content_end_x
      }
    end)
    |> trim_empty_edge_lines()
    |> join_extracted_lines()
  end

  defp join_extracted_lines([]), do: ""

  defp join_extracted_lines(items) do
    {joined, _last} =
      Enum.reduce(items, nil, fn item, acc ->
        case acc do
          nil ->
            {item.text, item}

          {buf, prev} ->
            sep = if item.continued? and prev.reached_end?, do: "", else: "\n"
            {buf <> sep <> item.text, item}
        end
      end)

    joined
  end

  @doc """
  Builds highlighted overlay Paragraph widgets showing the currently selected text range.
  """
  @spec render_overlays(map(), point(), point(), bounds()) :: [
          {Paragraph.t(), ExRatatui.Layout.Rect.t()}
        ]
  def render_overlays(%{rows: rows} = _screen, anchor, current, bounds) do
    hl_style = %Style{fg: :black, bg: :cyan, modifiers: [:bold]}

    selection_spans(anchor, current, bounds)
    |> Enum.map(fn {y, x_from, x_to} ->
      row_map = Map.get(rows, y, %{})

      {adj_from, adj_to, text} =
        read_span_text(row_map, x_from, x_to, bounds.min_x, bounds.max_x, overlay?: true)

      w = max(1, adj_to - adj_from + 1)

      widget = %Paragraph{
        text: [Line.new([Span.new(text, style: hl_style)])],
        style: hl_style
      }

      rect = %ExRatatui.Layout.Rect{x: adj_from, y: y, width: w, height: 1}
      {widget, rect}
    end)
  end

  defp read_span_text(row_map, x_from, x_to, min_x, max_x, opts) do
    overlay? = Keyword.get(opts, :overlay?, false)
    adj_from = adjust_wide_left(row_map, x_from, min_x)
    adj_to = adjust_wide_right(row_map, x_to, max_x)

    text =
      if overlay? do
        Enum.map_join(adj_from..adj_to, "", fn x ->
          cond do
            x == adj_from and Map.get(row_map, x, " ") == "" -> " "
            x == adj_to and adj_to == max_x and Map.get(row_map, adj_to + 1) == "" -> " "
            true -> Map.get(row_map, x, " ")
          end
        end)
      else
        Enum.map_join(adj_from..adj_to, "", fn x -> Map.get(row_map, x, " ") end)
      end

    {adj_from, adj_to, text}
  end

  defp adjust_wide_left(row_map, x, min_x) when x > min_x do
    if Map.get(row_map, x) == "" and Map.get(row_map, x - 1, "") != "", do: x - 1, else: x
  end

  defp adjust_wide_left(_row_map, x, _min_x), do: x

  defp adjust_wide_right(row_map, x, max_x) when x < max_x do
    if Map.get(row_map, x, " ") != "" and Map.get(row_map, x + 1) == "", do: x + 1, else: x
  end

  defp adjust_wide_right(_row_map, x, _max_x), do: x

  defp ensure_grapheme_widths_cached([]), do: :ok

  defp ensure_grapheme_widths_cached(syms) do
    {curr, old} = Process.get(:selection_grapheme_width, {%{}, %{}})

    uncached =
      syms
      |> Enum.uniq()
      |> Enum.reject(&(Map.has_key?(curr, &1) or Map.has_key?(old, &1)))

    if uncached != [] do
      uncached
      |> Enum.chunk_every(64)
      |> Enum.each(&measure_and_cache_chunk/1)
    end

    :ok
  end

  defp measure_and_cache_chunk(chunk) do
    alias ExRatatui.Layout.Rect
    row_count = length(chunk)
    session = ExRatatui.CellSession.new(8, row_count)

    try do
      lines = Enum.map(chunk, fn sym -> Line.new([Span.new(sym <> "X")]) end)

      :ok =
        ExRatatui.CellSession.draw(session, [
          {%Paragraph{text: lines}, %Rect{x: 0, y: 0, width: 8, height: row_count}}
        ])

      snap = ExRatatui.CellSession.take_cells(session)
      by_row = Enum.group_by(snap.cells, & &1.row)

      chunk
      |> Enum.with_index()
      |> Enum.each(fn {sym, row_idx} ->
        dw =
          by_row
          |> Map.get(row_idx, [])
          |> Enum.sort_by(& &1.col)
          |> Enum.find_value(1, fn cell ->
            if cell.symbol == "X", do: cell.col
          end)

        Strata.UI.Cache.fetch(:selection_grapheme_width, sym, 2_000, fn -> dw end)
      end)
    after
      _ = ExRatatui.CellSession.close(session)
    end
  end

  defp grapheme_width(sym) when byte_size(sym) <= 1, do: 1

  defp grapheme_width(sym) do
    Strata.UI.Cache.fetch(:selection_grapheme_width, sym, 2_000, fn -> 1 end)
  end

  defp display_width(""), do: 0

  defp display_width(text) when is_binary(text) do
    text
    |> String.graphemes()
    |> Enum.reduce(0, fn g, acc -> acc + grapheme_width(g) end)
  end

  defp editor_code_min_x(app, editor_body) do
    active_tab = Enum.find(Map.get(app, :tabs, []), &(&1.id == Map.get(app, :active_tab_id)))
    content = (active_tab && Map.get(active_tab, :content)) || ""
    line_count = content |> String.split("\n") |> length()
    digits = Strata.UI.Components.SQLEditor.gutter_digits(line_count)
    editor_body.x + 1 + digits + 3
  end

  defp clamp_point({x, y}, %{min_x: min_x, max_x: max_x, min_y: min_y, max_y: max_y}) do
    {max(min_x, min(max_x, x)), max(min_y, min(max_y, y))}
  end

  defp inner_rect_bounds(%{x: x, y: y, width: w, height: h}) do
    min_x = if w >= 3, do: x + 1, else: x
    max_x = if w >= 3, do: x + w - 2, else: x + max(0, w - 1)
    min_y = if h >= 3, do: y + 1, else: y
    max_y = if h >= 3, do: y + h - 2, else: y + max(0, h - 1)

    %{
      min_x: min_x,
      max_x: max(min_x, max_x),
      min_y: min_y,
      max_y: max(min_y, max_y)
    }
  end

  defp inside_rect?(x, y, %{x: rx, y: ry, width: rw, height: rh}) do
    rw > 0 and rh > 0 and x >= rx and x < rx + rw and y >= ry and y < ry + rh
  end

  defp trim_empty_edge_lines(lines) do
    lines
    |> Enum.drop_while(&(&1.text == ""))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1.text == ""))
    |> Enum.reverse()
  end

  @doc """
  Finds `{start_col, end_col_inclusive}` for the smart token under `col`
  (UUID -> URL -> IP -> Path -> `key=value` value -> word).
  """
  @spec smart_token_bounds(String.t(), integer()) :: {non_neg_integer(), non_neg_integer()} | nil
  def smart_token_bounds("", _col), do: nil

  def smart_token_bounds(text, col) when is_binary(text) and is_integer(col) do
    len = String.length(text)

    if len == 0 do
      nil
    else
      target = col |> max(0) |> min(len - 1)

      match_from_patterns(text, target) ||
        match_kv_value(text, target) ||
        match_word(text, target)
    end
  end

  @doc """
  Extracts text selected by a double-click (smart token) or triple-click (full line)
  at screen coordinates `{x, y}`, joining soft-wrapped continuation lines via
  `screen.wrap_regions` and mapping wide-character display columns accurately.
  """
  @spec extract_multi_click(map(), point(), 2 | 3) :: String.t()
  def extract_multi_click(app, {x, y}, click_count) when click_count in [2, 3] do
    screen = capture_screen(app)
    bounds = bounds_for_anchor(app, {x, y})

    if y < bounds.min_y or y > bounds.max_y or x < bounds.min_x or x > bounds.max_x do
      ""
    else
      region_rows = Map.get(Map.get(screen, :wrap_regions, %{}), bounds, %{})
      row_meta = Map.get(region_rows, y)

      if click_count == 2 and row_meta != nil and x > row_meta.content_end_x do
        ""
      else
        {start_y, end_y} = logical_line_row_range(region_rows, y, bounds)
        {logical_line, rel_col} = join_logical_line_with_col(screen.rows, region_rows, bounds, start_y, end_y, x, y)

        case click_count do
          3 ->
            String.trim(logical_line)

          2 ->
            case smart_token_bounds(logical_line, rel_col) do
              {s, e} -> logical_line |> String.slice(s, e - s + 1) |> String.trim()
              nil -> ""
            end
        end
      end
    end
  end

  defp logical_line_row_range(region_rows, y, bounds) do
    start_y = expand_wrap_up(region_rows, y, bounds.min_y)
    end_y = expand_wrap_down(region_rows, y, bounds.max_y)
    {start_y, end_y}
  end

  defp expand_wrap_up(region_rows, cur_y, min_y) when cur_y > min_y do
    case Map.get(region_rows, cur_y) do
      %{continued?: true} -> expand_wrap_up(region_rows, cur_y - 1, min_y)
      _ -> cur_y
    end
  end

  defp expand_wrap_up(_region_rows, cur_y, _min_y), do: cur_y

  defp expand_wrap_down(region_rows, cur_y, max_y) when cur_y < max_y do
    case Map.get(region_rows, cur_y + 1) do
      %{continued?: true} -> expand_wrap_down(region_rows, cur_y + 1, max_y)
      _ -> cur_y
    end
  end

  defp expand_wrap_down(_region_rows, cur_y, _max_y), do: cur_y

  defp join_logical_line_with_col(rows, region_rows, bounds, start_y, end_y, target_x, target_y) do
    {parts, rel_col, _offset} =
      Enum.reduce(start_y..end_y, {[], 0, 0}, fn ry, {acc, found_col, char_offset} ->
        row_map = Map.get(rows, ry, %{})
        meta = Map.get(region_rows, ry)
        row_end_x = if meta != nil, do: meta.content_end_x, else: bounds.max_x

        {seg_text, seg_len, seg_target_col} =
          read_row_with_col(row_map, bounds.min_x, row_end_x, ry == target_y, target_x)

        next_col =
          if ry == target_y do
            char_offset + seg_target_col
          else
            found_col
          end

        {[seg_text | acc], next_col, char_offset + seg_len}
      end)

    {parts |> Enum.reverse() |> IO.iodata_to_binary(), rel_col}
  end

  defp read_row_with_col(_row_map, min_x, end_x, _is_target?, _target_x) when end_x < min_x do
    {"", 0, 0}
  end

  defp read_row_with_col(row_map, min_x, end_x, is_target?, target_x) do
    {chars, len, target_col} =
      Enum.reduce(min_x..end_x, {[], 0, 0}, fn col, {acc, count, tcol} ->
        cell = Map.get(row_map, col, " ")

        cond do
          cell == "" ->
            {acc, count, tcol}

          is_target? and col <= target_x ->
            {[cell | acc], count + 1, count}

          true ->
            {[cell | acc], count + 1, tcol}
        end
      end)

    resolved_col =
      if is_target? and target_x > end_x, do: max(0, len - 1), else: target_col

    {chars |> Enum.reverse() |> IO.iodata_to_binary(), len, resolved_col}
  end

  defp match_from_patterns(text, target) do
    Enum.find_value(@token_patterns, fn regex ->
      case Regex.scan(regex, text, return: :index) do
        [] ->
          nil

        matches ->
          Enum.find_value(matches, fn
            [_full, {byte_start, byte_len} | _] when byte_start >= 0 and byte_len > 0 ->
              token_span_if_covers(text, byte_start, byte_len, target)

            [{byte_start, byte_len} | _] ->
              token_span_if_covers(text, byte_start, byte_len, target)

            _ ->
              nil
          end)
      end
    end)
  end

  defp token_span_if_covers(text, byte_start, byte_len, target) do
    start_col = byte_offset_to_col(text, byte_start)
    match_len = text |> binary_part(byte_start, byte_len) |> String.length()
    end_col = start_col + match_len - 1
    if target >= start_col and target <= end_col, do: {start_col, end_col}, else: nil
  end

  defp match_kv_value(text, target) do
    case Regex.scan(~r/[a-zA-Z0-9_.-]+=(?:"([^"]*)"|([^\s,;)\]}]+))/, text, return: :index) do
      [] ->
        nil

      matches ->
        Enum.find_value(matches, fn captures ->
          case captures |> Enum.drop(1) |> Enum.find(fn {pos, len} -> pos >= 0 and len > 0 end) do
            {byte_start, byte_len} ->
              token_span_if_covers(text, byte_start, byte_len, target)

            _ ->
              nil
          end
        end)
    end
  end

  defp match_word(text, target) do
    graphemes = text |> String.graphemes() |> List.to_tuple()
    len = tuple_size(graphemes)
    ch = if target < len, do: elem(graphemes, target), else: " "

    pred =
      cond do
        word_char?(ch) -> &word_char?/1
        String.trim(ch) == "" -> fn c -> String.trim(c) == "" end
        true -> fn c -> String.trim(c) != "" and not word_char?(c) end
      end

    {expand_left(graphemes, target, pred), expand_right(graphemes, target, len - 1, pred)}
  end

  defp word_char?(ch), do: Regex.match?(~r/^[\p{L}\p{N}_.-]$/u, ch)

  defp expand_left(graphemes, idx, pred) do
    if idx > 0 and pred.(elem(graphemes, idx - 1)),
      do: expand_left(graphemes, idx - 1, pred),
      else: idx
  end

  defp expand_right(graphemes, idx, max_idx, pred) do
    if idx < max_idx and pred.(elem(graphemes, idx + 1)),
      do: expand_right(graphemes, idx + 1, max_idx, pred),
      else: idx
  end

  defp byte_offset_to_col(_text, 0), do: 0

  defp byte_offset_to_col(text, byte_offset) do
    text |> binary_part(0, byte_offset) |> String.length()
  end
end
