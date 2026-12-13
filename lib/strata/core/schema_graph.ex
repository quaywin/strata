defmodule Strata.Core.SchemaGraph do
  @moduledoc """
  Pure 2D layout, orthogonal FK edge routing, navigation, and viewport rendering
  engine for the TUI Schema Graph / ERD View (Class-Table Diagram).
  """

  @card_min_w 26
  @card_max_w 34
  @gap_x 6
  @gap_y 3
  @max_cols_per_card 7

  @doc """
  Computes 2D grid coordinates, card dimensions, and display rows for `raw_graph`
  within `canvas_width`, optionally filtering tables by substring `filter`.
  """
  @spec build_layout(map() | nil, pos_integer(), keyword()) :: map()
  def build_layout(raw_graph, canvas_width, opts \\ [])

  def build_layout(nil, _canvas_width, _opts) do
    %{cards: [], edges: [], width: 0, height: 0, total_tables: 0}
  end

  def build_layout(%{nodes: nodes, edges: edges}, canvas_width, opts) do
    filter = opts |> Keyword.get(:filter, "") |> to_string() |> String.trim() |> String.downcase()
    max_cols = Keyword.get(opts, :max_cols_per_card, @max_cols_per_card)

    filtered_nodes =
      if filter == "" do
        nodes
      else
        Enum.filter(nodes, fn n ->
          String.contains?(String.downcase(to_string(n.table)), filter) or
            String.contains?(String.downcase(to_string(n.schema || "")), filter)
        end)
      end

    sorted_nodes = sort_nodes_by_connectivity(filtered_nodes, edges)
    card_w = compute_card_width(sorted_nodes, canvas_width, max_cols)
    cols_per_row = max(1, div(max(card_w, canvas_width - 4) + @gap_x, card_w + @gap_x))

    {rev_cards, _row_idx, total_h} =
      sorted_nodes
      |> Enum.chunk_every(cols_per_row)
      |> Enum.reduce({[], 0, 1}, fn row_nodes, {acc_cards, r_idx, cur_y} ->
        built_row =
          row_nodes
          |> Enum.with_index()
          |> Enum.map(fn {node, c_idx} ->
            x = 2 + c_idx * (card_w + @gap_x)
            build_card(node, x, cur_y, card_w, max_cols)
          end)

        row_h = built_row |> Enum.map(& &1.height) |> Enum.max(fn -> 4 end)
        {Enum.reverse(built_row) ++ acc_cards, r_idx + 1, cur_y + row_h + @gap_y}
      end)

    cards = Enum.reverse(rev_cards)
    kept_ids = MapSet.new(cards, & &1.id)

    visible_edges =
      Enum.filter(edges, fn e ->
        MapSet.member?(kept_ids, e.from) and MapSet.member?(kept_ids, e.to)
      end)

    max_x =
      cards
      |> Enum.map(&(&1.x + &1.width + 3))
      |> Enum.max(fn -> 0 end)

    %{
      cards: cards,
      edges: visible_edges,
      width: max_x,
      height: if(cards == [], do: 0, else: max(0, total_h)),
      total_tables: length(nodes)
    }
  end

  defp sort_nodes_by_connectivity(nodes, edges) do
    degree_map =
      Enum.reduce(edges, %{}, fn e, acc ->
        acc
        |> Map.update(e.from, 1, &(&1 + 1))
        |> Map.update(e.to, 1, &(&1 + 1))
      end)

    Enum.sort_by(nodes, fn n ->
      {-Map.get(degree_map, n.id, 0), to_string(n.schema || ""), to_string(n.table)}
    end)
  end

  defp compute_card_width(nodes, canvas_width, max_cols) do
    longest_title =
      nodes
      |> Enum.map(&(String.length(to_string(&1.table)) + 4))
      |> Enum.max(fn -> 16 end)

    longest_col =
      nodes
      |> Enum.flat_map(fn n ->
        n
        |> Map.get(:columns, [])
        |> prioritize_columns()
        |> Enum.take(max_cols)
      end)
      |> Enum.map(&(String.length(to_string(&1.name)) + 14))
      |> Enum.max(fn -> 20 end)

    desired = max(longest_title, longest_col)
    avail = max(16, canvas_width - 4)
    min(avail, max(@card_min_w, min(@card_max_w, desired)))
  end

  defp prioritize_columns(all_cols) do
    Enum.sort_by(all_cols, fn col ->
      cond do
        Map.get(col, :pk, false) -> 0
        Map.get(col, :fk) != nil -> 1
        true -> 2
      end
    end)
  end

  defp build_card(node, x, y, card_w, max_cols) do
    all_cols = Map.get(node, :columns, [])
    prioritized = prioritize_columns(all_cols)

    shown_cols = Enum.take(prioritized, max_cols)
    hidden_cnt = max(0, length(all_cols) - length(shown_cols))
    inner_w = max(8, card_w - 2)
    content_w = max(1, inner_w - 2)

    col_rows =
      Enum.map(shown_cols, fn col ->
        {badge, role} =
          cond do
            Map.get(col, :pk, false) and Map.get(col, :fk) != nil -> {"PK/FK ", :pk}
            Map.get(col, :pk, false) -> {"PK ", :pk}
            Map.get(col, :fk) != nil -> {"FK ", :fk}
            true -> {"·  ", :col}
          end

        raw_type = short_type(Map.get(col, :type, ""))
        max_type_w = max(0, content_w - String.length(badge) - 2)
        type_str = truncate_str(raw_type, max_type_w)
        name_str = to_string(Map.get(col, :name, ""))
        type_extra = if type_str == "", do: 0, else: String.length(type_str) + 1
        avail_name = max(1, content_w - String.length(badge) - type_extra)
        trimmed_name = truncate_str(name_str, avail_name)

        pad =
          max(
            if(type_str == "", do: 0, else: 1),
            content_w - String.length(badge) - String.length(trimmed_name) -
              String.length(type_str)
          )

        %{
          badge: badge,
          name: trimmed_name,
          spacer: String.duplicate(" ", pad),
          type: type_str,
          role: role
        }
      end)

    # Top border + separator + column lines + optional "+N more" + bottom border
    col_line_cnt = max(1, length(col_rows)) + if(hidden_cnt > 0, do: 1, else: 0)
    height = 3 + col_line_cnt

    %{
      id: node.id,
      schema: Map.get(node, :schema),
      table: node.table,
      x: x,
      y: y,
      width: card_w,
      height: height,
      col_rows: col_rows,
      hidden_count: hidden_cnt,
      total_columns: length(all_cols)
    }
  end

  defp short_type(""), do: ""

  defp short_type(t) do
    t
    |> to_string()
    |> String.downcase()
    |> String.replace("character varying", "varchar")
    |> String.replace("timestamp without time zone", "timestamp")
    |> String.replace("timestamp with time zone", "timestamptz")
    |> String.replace("double precision", "float8")
    |> truncate_str(10)
  end

  defp truncate_str(str, max_len) when max_len <= 1, do: String.slice(str, 0, max(0, max_len))

  defp truncate_str(str, max_len) do
    if String.length(str) > max_len do
      String.slice(str, 0, max_len - 1) <> "…"
    else
      str
    end
  end

  @doc """
  Returns the `MapSet` of node IDs directly linked to `selected_id` via FK edges.
  """
  @spec related_node_ids(map(), String.t() | nil) :: MapSet.t()
  def related_node_ids(_layout, nil), do: MapSet.new()

  def related_node_ids(%{edges: edges}, selected_id) do
    Enum.reduce(edges, MapSet.new(), fn e, acc ->
      cond do
        e.from == selected_id -> MapSet.put(acc, e.to)
        e.to == selected_id -> MapSet.put(acc, e.from)
        true -> acc
      end
    end)
  end

  @doc """
  Moves focus between laid-out table cards using spatial `:up | :down | :left | :right`
  or linear `:next | :prev`.
  """
  @spec navigate(map(), String.t() | nil, atom()) :: String.t() | nil
  def navigate(%{cards: []}, _current_id, _dir), do: nil

  def navigate(%{cards: [first | _]}, nil, _dir), do: first.id

  def navigate(%{cards: cards}, current_id, dir) when dir in [:next, :prev] do
    idx = Enum.find_index(cards, &(&1.id == current_id)) || 0
    cnt = length(cards)
    delta = if dir == :next, do: 1, else: -1
    Enum.at(cards, rem(idx + delta + cnt, cnt)).id
  end

  def navigate(%{cards: cards}, current_id, dir) when dir in [:left, :right, :up, :down] do
    case Enum.find(cards, &(&1.id == current_id)) do
      nil ->
        hd(cards).id

      cur ->
        {cx, cy} = card_center(cur)

        candidates =
          Enum.filter(cards, fn other ->
            if other.id == cur.id do
              false
            else
              {ox, _oy} = card_center(other)

              case dir do
                :left -> ox < cx
                :right -> ox > cx
                :up -> other.y < cur.y
                :down -> other.y > cur.y
              end
            end
          end)

        case candidates do
          [] ->
            current_id

          _ ->
            candidates
            |> Enum.min_by(fn other ->
              {ox, oy} = card_center(other)
              dx = abs(ox - cx)
              dy = abs(oy - cy)

              if dir in [:left, :right],
                do: dy * 4 + dx,
                else: dx * 2 + dy
            end)
            |> Map.fetch!(:id)
        end
    end
  end

  def navigate(_layout, current_id, _dir), do: current_id

  defp card_center(card), do: {card.x + div(card.width, 2), card.y + div(card.height, 2)}

  @doc """
  Clamps `{scroll_x, scroll_y}` so the selected card stays inside `{vp_w, vp_h}`.
  """
  @spec ensure_visible(
          map(),
          String.t() | nil,
          integer(),
          integer(),
          pos_integer(),
          pos_integer()
        ) ::
          {non_neg_integer(), non_neg_integer()}
  def ensure_visible(layout, selected_id, scroll_x, scroll_y, vp_w, vp_h) do
    max_sx = max(0, layout.width - vp_w)
    max_sy = max(0, layout.height - vp_h)

    case Enum.find(layout.cards, &(&1.id == selected_id)) do
      nil ->
        {max(0, min(scroll_x, max_sx)), max(0, min(scroll_y, max_sy))}

      card ->
        sx =
          cond do
            card.x < scroll_x -> max(0, card.x - 1)
            card.x + card.width > scroll_x + vp_w -> card.x + card.width - vp_w + 1
            true -> scroll_x
          end
          |> max(0)
          |> min(max_sx)

        sy =
          cond do
            card.y < scroll_y -> max(0, card.y - 1)
            card.y + card.height > scroll_y + vp_h -> card.y + card.height - vp_h + 1
            true -> scroll_y
          end
          |> max(0)
          |> min(max_sy)

        {sx, sy}
    end
  end

  @doc """
  Returns the node ID at canvas coordinates `{cx, cy}`, or `nil`.
  """
  @spec node_at(map(), integer(), integer()) :: String.t() | nil
  def node_at(%{cards: cards}, cx, cy) do
    Enum.find_value(cards, fn c ->
      if cx >= c.x and cx < c.x + c.width and cy >= c.y and cy < c.y + c.height do
        c.id
      else
        nil
      end
    end)
  end

  @doc """
  Materializes visible viewport rows as `{char, style_role}` runs without ExRatatui deps.
  """
  @spec render_rows(map(), integer(), integer(), keyword()) :: [[{String.t(), atom()}]]
  def render_rows(layout, vp_w, vp_h, opts \\ [])
  def render_rows(_layout, vp_w, vp_h, _opts) when vp_w <= 0 or vp_h <= 0, do: []

  def render_rows(layout, vp_w, vp_h, opts) do
    selected_id = Keyword.get(opts, :selected_id)
    scroll_x = Keyword.get(opts, :scroll_x, 0)
    scroll_y = Keyword.get(opts, :scroll_y, 0)
    edges_mode = Keyword.get(opts, :edges_mode, :focused)
    related_ids = related_node_ids(layout, selected_id)
    card_by_id = Map.new(layout.cards, &{&1.id, &1})

    edges_to_draw =
      if edges_mode == :all do
        # Draw dim background edges first so focused in/out edges win shared corridors.
        Enum.sort_by(layout.edges, fn e ->
          if e.from == selected_id or e.to == selected_id, do: 1, else: 0
        end)
      else
        Enum.filter(layout.edges, &(&1.from == selected_id or &1.to == selected_id))
      end

    edge_cells =
      draw_edges(edges_to_draw, card_by_id, selected_id, scroll_x, scroll_y, vp_w, vp_h)

    card_cells =
      draw_cards(layout.cards, selected_id, related_ids, scroll_x, scroll_y, vp_w, vp_h)

    grid_cells = Map.merge(edge_cells, card_cells)

    for vy <- 0..(vp_h - 1) do
      row_chars =
        for vx <- 0..(vp_w - 1) do
          Map.get(grid_cells, {vx, vy}, {" ", :bg})
        end

      compress_runs(row_chars)
    end
  end

  defp draw_edges(edges, card_by_id, selected_id, sx, sy, vp_w, vp_h) do
    edges
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {edge, idx}, acc ->
      from_c = Map.get(card_by_id, edge.from)
      to_c = Map.get(card_by_id, edge.to)

      if from_c && to_c do
        role =
          cond do
            edge.from == selected_id -> :edge_out
            edge.to == selected_id -> :edge_in
            true -> :edge_dim
          end

        route_edge(from_c, to_c, idx, role, sx, sy, vp_w, vp_h, acc)
      else
        acc
      end
    end)
  end

  defp route_edge(from_c, to_c, idx, role, sx, sy, vp_w, vp_h, acc) do
    {fcx, fcy} = card_center(from_c)
    {tcx, tcy} = card_center(to_c)
    slot_y = rem(idx, 3) - 1
    slot_x = rem(idx, 5) - 2

    adjacent_right? =
      to_c.x >= from_c.x + from_c.width and to_c.x - (from_c.x + from_c.width) <= @gap_x + 2

    adjacent_left? =
      from_c.x >= to_c.x + to_c.width and from_c.x - (to_c.x + to_c.width) <= @gap_x + 2

    {_start_pt, end_pt, arrow_char, points} =
      cond do
        # Self-referencing FK: draw compact loop in right gutter beside card
        from_c.id == to_c.id ->
          x_edge = from_c.x + from_c.width
          y_top = clamp_card_y(from_c, fcy - 1)
          y_bot = min(from_c.y + from_c.height - 2, y_top + 2)

          pts =
            if y_bot > y_top do
              [
                {x_edge, y_top, "─"},
                {x_edge + 1, y_top, "─"},
                {x_edge + 2, y_top, "┐"},
                {x_edge + 2, y_top + 1, "│"},
                {x_edge + 2, y_bot, "┘"},
                {x_edge + 1, y_bot, "─"},
                {x_edge, y_bot, "◀"}
              ]
            else
              [{x_edge, y_top, "◀"}, {x_edge + 1, y_top, "─"}]
            end

          {{x_edge, y_top}, {x_edge, y_bot}, "◀", pts}

        # Horizontal routing between adjacent columns
        adjacent_right? ->
          y1 = clamp_card_y(from_c, fcy + slot_y)
          y2 = clamp_card_y(to_c, tcy + slot_y)
          x1 = from_c.x + from_c.width
          x2 = to_c.x - 1
          mid_x = x1 + max(1, div(x2 - x1, 2)) + rem(idx, 2)
          mid_x = min(max(x1, mid_x), x2)
          {{x1, y1}, {x2, y2}, "▶", l_shape_h(x1, y1, x2, y2, mid_x)}

        adjacent_left? ->
          y1 = clamp_card_y(from_c, fcy + slot_y)
          y2 = clamp_card_y(to_c, tcy + slot_y)
          x1 = from_c.x - 1
          x2 = to_c.x + to_c.width
          mid_x = x2 + max(1, div(x1 - x2, 2)) - rem(idx, 2)
          mid_x = min(max(x2, mid_x), x1)
          {{x1, y1}, {x2, y2}, "◀", l_shape_h(x1, y1, x2, y2, mid_x)}

        # Vertical-corridor routing for stacked rows or multi-column spans
        to_c.y >= from_c.y + from_c.height ->
          x1 = clamp_card_x(from_c, fcx + slot_x)
          x2 = clamp_card_x(to_c, tcx + slot_x)
          y1 = from_c.y + from_c.height
          y2 = to_c.y - 1
          mid_y = div(y1 + y2, 2)
          {{x1, y1}, {x2, y2}, "▼", l_shape_v(x1, y1, x2, y2, mid_y)}

        from_c.y >= to_c.y + to_c.height ->
          x1 = clamp_card_x(from_c, fcx + slot_x)
          x2 = clamp_card_x(to_c, tcx + slot_x)
          y1 = from_c.y - 1
          y2 = to_c.y + to_c.height
          mid_y = div(y1 + y2, 2)
          {{x1, y1}, {x2, y2}, "▲", l_shape_v(x1, y1, x2, y2, mid_y)}

        # Same visual row but > 1 column apart: dip into bottom gutter channel
        true ->
          x1 = clamp_card_x(from_c, fcx + slot_x)
          x2 = clamp_card_x(to_c, tcx + slot_x)
          y1 = from_c.y + from_c.height
          y2 = to_c.y + to_c.height
          mid_y = max(y1, y2) + 1 + rem(idx, 2)
          {{x1, y1}, {x2, y2}, "▲", l_shape_v(x1, y1, x2, y2, mid_y)}
      end

    Enum.reduce(points, acc, fn {gx, gy, ch}, m ->
      vx = gx - sx
      vy = gy - sy

      if vx >= 0 and vx < vp_w and vy >= 0 and vy < vp_h do
        final_ch = if {gx, gy} == end_pt, do: arrow_char, else: ch
        Map.put(m, {vx, vy}, {final_ch, role})
      else
        m
      end
    end)
  end

  defp clamp_card_y(c, y), do: max(c.y + 1, min(c.y + c.height - 2, y))
  defp clamp_card_x(c, x), do: max(c.x + 2, min(c.x + c.width - 3, x))

  defp range_seq(a, b) when a <= b, do: a..b//1
  defp range_seq(a, b), do: a..b//-1

  defp l_shape_h(x1, y1, x2, y2, mid_x) do
    h1 =
      for x <- range_seq(x1, mid_x), do: {x, y1, "─"}

    v =
      if y1 != y2 do
        for y <- range_seq(y1, y2) do
          ch =
            cond do
              y == y1 and y2 > y1 and x1 <= mid_x -> "┐"
              y == y1 and y2 < y1 and x1 <= mid_x -> "┘"
              y == y1 and y2 > y1 and x1 > mid_x -> "┌"
              y == y1 and y2 < y1 and x1 > mid_x -> "└"
              y == y2 and x2 >= mid_x and y2 > y1 -> "└"
              y == y2 and x2 >= mid_x and y2 < y1 -> "┌"
              y == y2 and x2 < mid_x and y2 > y1 -> "┘"
              y == y2 and x2 < mid_x and y2 < y1 -> "┐"
              true -> "│"
            end

          {mid_x, y, ch}
        end
      else
        []
      end

    h2 =
      for x <- range_seq(mid_x, x2), do: {x, y2, "─"}

    h1 ++ h2 ++ v
  end

  defp l_shape_v(x1, y1, x2, y2, mid_y) do
    v1 = for y <- range_seq(y1, mid_y), do: {x1, y, "│"}

    h =
      if x1 != x2 do
        for x <- range_seq(x1, x2) do
          ch =
            cond do
              x == x1 and x2 > x1 and y1 <= mid_y -> "└"
              x == x1 and x2 < x1 and y1 <= mid_y -> "┘"
              x == x1 and x2 > x1 and y1 > mid_y -> "┌"
              x == x1 and x2 < x1 and y1 > mid_y -> "┐"
              x == x2 and y2 >= mid_y and x2 > x1 -> "┐"
              x == x2 and y2 >= mid_y and x2 < x1 -> "┌"
              x == x2 and y2 < mid_y and x2 > x1 -> "┘"
              x == x2 and y2 < mid_y and x2 < x1 -> "└"
              true -> "─"
            end

          {x, mid_y, ch}
        end
      else
        []
      end

    v2 = for y <- range_seq(mid_y, y2), do: {x2, y, "│"}
    v1 ++ v2 ++ h
  end

  defp draw_cards(cards, selected_id, related_ids, sx, sy, vp_w, vp_h) do
    Enum.reduce(cards, %{}, fn card, acc ->
      if card.x + card.width <= sx or card.x >= sx + vp_w or
           card.y + card.height <= sy or card.y >= sy + vp_h do
        acc
      else
        do_draw_card(card, selected_id, related_ids, sx, sy, vp_w, vp_h, acc)
      end
    end)
  end

  defp do_draw_card(card, selected_id, related_ids, sx, sy, vp_w, vp_h, acc) do
    border_role =
      cond do
        card.id == selected_id -> :box_focused
        MapSet.member?(related_ids, card.id) -> :box_linked
        true -> :box_dim
      end

    title_role =
      cond do
        card.id == selected_id -> :title_focused
        MapSet.member?(related_ids, card.id) -> :title_linked
        true -> :title_dim
      end

    lines = format_card_lines(card, border_role, title_role)

    lines
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {segments, row_offset}, c_acc ->
      vy = card.y + row_offset - sy

      if vy >= 0 and vy < vp_h do
        {final_acc, _} =
          Enum.reduce(segments, {c_acc, 0}, fn {text, role}, {r_acc, col_off} ->
            graphemes = String.graphemes(text)

            Enum.reduce(Enum.with_index(graphemes), {r_acc, col_off}, fn {g, g_i}, {g_acc, _} ->
              vx = card.x + col_off + g_i - sx

              next =
                if vx >= 0 and vx < vp_w do
                  Map.put(g_acc, {vx, vy}, {g, role})
                else
                  g_acc
                end

              {next, col_off + g_i + 1}
            end)
          end)

        final_acc
      else
        c_acc
      end
    end)
  end

  defp format_card_lines(card, border_role, title_role) do
    inner_w = card.width - 2
    title = truncate_str(" #{card.table} ", inner_w)
    title_pad = max(0, inner_w - String.length(title))

    top = [
      {"┌", border_role},
      {title, title_role},
      {String.duplicate("─", title_pad) <> "┐", border_role}
    ]

    sep = [{"├" <> String.duplicate("─", inner_w) <> "┤", border_role}]

    col_lines =
      case card.col_rows do
        [] ->
          empty_txt = " (no columns)" |> truncate_str(inner_w) |> String.pad_trailing(inner_w)
          [[{"│", border_role}, {empty_txt, :muted}, {"│", border_role}]]

        rows ->
          Enum.map(rows, fn r ->
            [
              {"│ ", border_role},
              {r.badge, r.role},
              {r.name, :col_name},
              {r.spacer, :bg},
              {r.type, :muted},
              {" │", border_role}
            ]
          end)
      end

    more_line =
      if card.hidden_count > 0 do
        msg =
          " +#{card.hidden_count} more cols"
          |> truncate_str(inner_w)
          |> String.pad_trailing(inner_w)

        [[{"│", border_role}, {msg, :muted}, {"│", border_role}]]
      else
        []
      end

    bottom = [{"└" <> String.duplicate("─", inner_w) <> "┘", border_role}]

    [top, sep] ++ col_lines ++ more_line ++ [bottom]
  end

  defp compress_runs([]), do: []

  defp compress_runs([{ch, role} | rest]) do
    compress_runs(rest, role, [ch], [])
  end

  defp compress_runs([], role, buf, acc) do
    Enum.reverse([{IO.iodata_to_binary(Enum.reverse(buf)), role} | acc])
  end

  defp compress_runs([{ch, role} | rest], role, buf, acc) do
    compress_runs(rest, role, [ch | buf], acc)
  end

  defp compress_runs([{ch, new_role} | rest], role, buf, acc) do
    chunk = {IO.iodata_to_binary(Enum.reverse(buf)), role}
    compress_runs(rest, new_role, [ch], [chunk | acc])
  end
end
