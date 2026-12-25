defmodule Strata.UI.Renderer.SchemaGraph do
  @moduledoc """
  ExRatatui renderer for the Schema Graph / ERD View canvas, converting
  `Strata.Core.SchemaGraph` rows into styled Unicode box & FK connector widgets.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Strata.Core.SchemaGraph, as: GraphEngine
  alias Strata.UI.Renderer.Layout
  alias Strata.UI.State.SchemaGraphState

  @doc "Returns `{clamped_scroll_y, max_scroll_y}` for `area`, reusing the cached graph layout."
  @spec scroll_bounds(map(), map()) :: {non_neg_integer(), non_neg_integer()}
  def scroll_bounds(app, %{width: w, height: h}) when w > 0 and h > 0 do
    sg = Map.get(app, :schema_graph) || %SchemaGraphState{}

    if sg.loading? or is_binary(sg.error) or is_nil(sg.raw_graph) or
         Map.get(sg.raw_graph, :nodes, []) == [] do
      {0, 0}
    else
      vp_w = max(10, w - 2)
      vp_h = max(4, h - 2)
      layout = cached_layout(sg, vp_w)

      if layout.cards == [] do
        {0, 0}
      else
        max_sy = max(0, layout.height - vp_h)
        sy = max(0, min(max_sy, sg.scroll_y || 0))
        {sy, max_sy}
      end
    end
  end

  def scroll_bounds(_app, _area), do: {0, 0}

  defp cached_layout(sg, vp_w) do
    Strata.UI.Cache.fetch_latest(
      :strata_schema_graph_layout_cache,
      {sg.profile_id, sg.raw_graph, vp_w, sg.filter || ""},
      fn -> GraphEngine.build_layout(sg.raw_graph, vp_w, filter: sg.filter || "") end
    )
  end

  @doc "Renders the Schema Graph canvas widget list for `area`."
  def render(_app, nil), do: []

  def render(app, area) do
    sg = Map.get(app, :schema_graph) || %SchemaGraphState{}
    border_fg = if app.focus == :graph, do: :yellow, else: :cyan
    vp_w = max(10, area.width - 2)
    vp_h = max(4, area.height - 2)

    title = build_title(sg)

    {content_lines, max_scroll_y, clamped_sy} =
      cond do
        sg.loading? ->
          {[
             Line.new([
               Span.new("  ⏳ Inspecting schema tables and foreign keys...",
                 style: %Style{fg: :yellow}
               )
             ])
           ], 0, 0}

        is_binary(sg.error) ->
          {[Line.new([Span.new("  ❌ #{sg.error}", style: %Style{fg: :red, modifiers: [:bold]})])],
           0, 0}

        is_nil(sg.raw_graph) or Map.get(sg.raw_graph, :nodes, []) == [] ->
          {[
             Line.new([
               Span.new("  (No tables found in this connection)", style: %Style{fg: :dark_gray})
             ])
           ], 0, 0}

        true ->
          layout = cached_layout(sg, vp_w)

          if layout.cards == [] do
            {[
               Line.new([
                 Span.new("  No tables match filter '#{sg.filter}'", style: %Style{fg: :yellow})
               ])
             ], 0, 0}
          else
            max_sy = max(0, layout.height - vp_h)
            sy = max(0, min(max_sy, sg.scroll_y || 0))
            max_sx = max(0, layout.width - vp_w)
            sx = max(0, min(max_sx, sg.scroll_x || 0))

            rows =
              GraphEngine.render_rows(layout, vp_w, vp_h,
                selected_id: sg.selected_id,
                scroll_x: sx,
                scroll_y: sy,
                edges_mode: sg.edges_mode
              )

            lines =
              Enum.map(rows, fn runs ->
                spans =
                  Enum.map(runs, fn {text, role} ->
                    Span.new(text, style: style_for_role(role))
                  end)

                Line.new(spans)
              end)

            {lines, max_sy, sy}
          end
      end

    widget = %ExRatatui.Widgets.Paragraph{
      text: content_lines,
      block: %ExRatatui.Widgets.Block{
        title: title,
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: border_fg}
      }
    }

    rect = Layout.to_rect(area)

    scrollbar =
      if max_scroll_y > 0 do
        [
          {%ExRatatui.Widgets.Scrollbar{
             orientation: :vertical_right,
             content_length: max(1, max_scroll_y),
             position: clamped_sy,
             thumb_symbol: "┃",
             track_symbol: "│",
             thumb_style: %Style{fg: :yellow},
             track_style: %Style{fg: :dark_gray}
           }, rect}
        ]
      else
        []
      end

    [{widget, rect}] ++ scrollbar
  end

  defp build_title(%SchemaGraphState{} = sg) do
    conn_lbl =
      if is_binary(sg.profile_name) and sg.profile_name != "",
        do: " [#{sg.profile_name}]",
        else: ""

    edge_lbl = if sg.edges_mode == :all, do: "All Edges", else: "Focused"

    filter_lbl =
      if sg.filter_active or (sg.filter || "") != "" do
        cur = if sg.filter_active, do: "▌", else: ""
        " · 🔍 #{sg.filter}#{cur}"
      else
        ""
      end

    " 📊 SCHEMA GRAPH / ERD#{conn_lbl} (#{edge_lbl})#{filter_lbl} "
  end

  defp style_for_role(:box_focused), do: %Style{fg: :yellow, modifiers: [:bold]}
  defp style_for_role(:title_focused), do: %Style{fg: :black, bg: :yellow, modifiers: [:bold]}
  defp style_for_role(:box_linked), do: %Style{fg: :cyan}
  defp style_for_role(:title_linked), do: %Style{fg: :cyan, modifiers: [:bold]}
  defp style_for_role(:box_dim), do: %Style{fg: :dark_gray}
  defp style_for_role(:title_dim), do: %Style{fg: :white, modifiers: [:bold]}
  defp style_for_role(:edge_out), do: %Style{fg: :yellow, modifiers: [:bold]}
  defp style_for_role(:edge_in), do: %Style{fg: :cyan, modifiers: [:bold]}
  defp style_for_role(:edge_dim), do: %Style{fg: :dark_gray}
  defp style_for_role(:pk), do: %Style{fg: :green, modifiers: [:bold]}
  defp style_for_role(:fk), do: %Style{fg: :light_blue, modifiers: [:bold]}
  defp style_for_role(:col), do: %Style{fg: :dark_gray}
  defp style_for_role(:col_name), do: %Style{fg: :white}
  defp style_for_role(:muted), do: %Style{fg: :dark_gray}
  defp style_for_role(_bg), do: %Style{}
end
