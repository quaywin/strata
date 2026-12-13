defmodule Strata.UI.Renderer.Sidebar do
  @moduledoc """
  Viewport builder and tree-item styling for `Strata.UI.Components.Sidebar`.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Strata.UI.Components.Sidebar
  alias Strata.UI.State.SidebarState

  @doc """
  Renders only the visible viewport slice of the sidebar tree so scrolling DataGrid
  or Inspector does not build `Span`/`Line` structs for off-screen tree nodes.
  """
  def render_viewport(app, area) do
    sb = Map.get(app, :sidebar) || %SidebarState{}
    statuses = Map.get(app, :connection_statuses, %{})
    active_table = Map.get(app, :selected_table)
    active_schema = Map.get(app, :selected_schema)
    sb_ver = get_in(app, [:versions, :sidebar]) || 0

    cache_key =
      {sb_ver, sb.selected_id, sb.scroll_offset, sb.filter, sb.filter_active, sb.nodes, statuses,
       active_table, active_schema, area.height}

    Strata.UI.Cache.fetch_latest(:strata_sidebar_render_cache, cache_key, fn ->
      visible = Sidebar.visible_nodes(app)
      total = length(visible)
      viewport_h = max(1, area.height - 2)
      scroll_offset = sb.scroll_offset || 0
      max_offset = max(0, total - viewport_h)
      clamped_offset = min(scroll_offset, max_offset)
      selected_idx = Enum.find_index(visible, &(&1.id == sb.selected_id)) || 0

      styled_items =
        visible
        |> Enum.slice(clamped_offset, viewport_h)
        |> Enum.map(fn item ->
          {_plain, line} = format_sidebar_item(item, statuses, active_table, active_schema)
          line
        end)

      %{
        title: sidebar_title(sb),
        styled_items: styled_items,
        selected_index: selected_idx,
        total: total,
        max_offset: max_offset,
        clamped_offset: clamped_offset,
        viewport_h: viewport_h
      }
    end)
  end

  defp sidebar_title(%SidebarState{} = sb) do
    filter = sb.filter || ""
    filter_active? = sb.filter_active == true

    if filter_active? or filter != "" do
      cursor = if filter_active?, do: "▌", else: ""
      "CONNECTIONS / 🔍 #{filter}#{cursor}"
    else
      "CONNECTIONS / SCHEMA"
    end
  end

  defp format_sidebar_item(item, statuses, active_table, active_schema) do
    indent = String.duplicate("  ", item.depth)

    is_hint? =
      is_binary(item.id) and
        (String.ends_with?(item.id, "_loading") or String.ends_with?(item.id, "_status") or
           String.ends_with?(item.id, "_idle") or item.id == "add_conn_hint")

    count_suffix =
      if item.type == :schema and not is_hint? and (item[:child_count] || 0) > 0,
        do: " (#{item.child_count})",
        else: ""

    active_table? =
      item.type in [:table, :view] and is_binary(active_table) and item.label == active_table and
        (is_nil(active_schema) or is_nil(item[:schema]) or item[:schema] == active_schema)

    {glyph, glyph_style, label_style} =
      case item.type do
        :connection ->
          {dot, dot_fg} =
            case Map.get(statuses, item.id) do
              :connected -> {"●", :green}
              :connecting -> {"◐", :yellow}
              :disconnected -> {"○", :red}
              _ -> {"○", :dark_gray}
            end

          {dot, %Style{fg: dot_fg, modifiers: [:bold]}, %Style{fg: :white, modifiers: [:bold]}}

        :schema ->
          if is_hint? do
            h_fg = if String.contains?(item.label, "Offline"), do: :red, else: :dark_gray
            glyph = if String.ends_with?(to_string(item.id), "_idle"), do: "·", else: "!"
            {glyph, %Style{fg: h_fg}, %Style{fg: h_fg}}
          else
            arrow = if item.expanded?, do: "▾", else: "▸"
            {arrow, %Style{fg: :cyan}, %Style{fg: :cyan, modifiers: [:bold]}}
          end

        :view ->
          l_style =
            if active_table?, do: %Style{fg: :green, modifiers: [:bold]}, else: %Style{fg: :blue}

          {"◫", %Style{fg: :cyan}, l_style}

        :table ->
          l_style =
            if active_table?, do: %Style{fg: :green, modifiers: [:bold]}, else: %Style{fg: :white}

          {"▦", %Style{fg: if(active_table?, do: :green, else: :dark_gray)}, l_style}

        _ ->
          {type_icon(item.type, item.expanded?, item.has_children?), %Style{}, %Style{}}
      end

    env = if item.type == :connection, do: Map.get(item, :environment, :none), else: :none
    env_badge = Strata.Core.ConnectionEnv.badge(env)

    badge_text = if env_badge, do: "#{env_badge} ", else: ""
    plain = "#{indent}#{glyph} #{badge_text}#{item.label}#{count_suffix}"

    badge_spans =
      if env_badge do
        [
          Span.new(badge_text,
            style: %Style{fg: Strata.Core.ConnectionEnv.color(env), modifiers: [:bold]}
          )
        ]
      else
        []
      end

    spans =
      [
        Span.new("#{indent}#{glyph} ", style: glyph_style)
      ] ++
        badge_spans ++
        [
          Span.new(item.label, style: label_style)
        ] ++
        if(count_suffix != "",
          do: [Span.new(count_suffix, style: %Style{fg: :dark_gray})],
          else: []
        )

    {plain, Line.new(spans)}
  end

  defp type_icon(:column, _exp?, _children?), do: "·"
  defp type_icon(_other, true, true), do: "▾"
  defp type_icon(_other, false, true), do: "▸"
  defp type_icon(_other, _exp?, false), do: "•"
end
