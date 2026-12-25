defmodule Strata.UI.Renderer do
  @moduledoc """
  Ratatui layout dispatcher and component tree renderer coordinator.
  Delegates pane-specific rendering and geometry to `Strata.UI.Renderer.*` modules.
  """

  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias Strata.UI.Components.{AIChatPanel, Footer}
  alias Strata.UI.Renderer.{DataGrid, Editor, FilterBar, Inspector, Layout, Modals}
  alias Strata.UI.Renderer.SchemaGraph, as: SchemaGraphRenderer
  alias Strata.UI.Renderer.Sidebar, as: SidebarRenderer

  @type rect :: Layout.rect()

  # --- Public Layout & Hit-Testing Delegates ---

  defdelegate layout(window_size, active_view \\ :query_view, opts \\ []), to: Layout
  defdelegate layout_for(app), to: Layout
  defdelegate modal_layout(window_size, modal_dims), to: Layout
  defdelegate tab_bar_layout(app, tabs_area), to: Layout
  defdelegate datagrid_areas(area, app), to: Layout
  defdelegate inspector_areas(area), to: Layout

  defdelegate editor_bottom_buttons(app, area), to: Editor, as: :bottom_buttons
  defdelegate editor_run_button_rect(app, area), to: Editor, as: :run_button_rect
  defdelegate editor_ai_button_rect(app, area), to: Editor, as: :ai_button_rect
  defdelegate editor_completion_rect(app, area), to: Editor, as: :completion_rect

  defdelegate inspector_data(app, grid, i_area), to: Inspector
  defdelegate inspector_data(app, grid, all_rows, i_area), to: Inspector

  defdelegate filter_dropdown_data(app, total_area), to: FilterBar
  defdelegate filter_bar_rects(f_area, app), to: FilterBar

  defdelegate modal_area_for(app, window_size), to: Modals
  defdelegate modal_dropdown_options(top, field), to: Modals
  defdelegate modal_dropdown_data(app, window_size), to: Modals
  defdelegate modal_rendered_info(top, modal_area), to: Modals
  defdelegate modal_button_bar_layout(button_fields, inner_width), to: Modals
  defdelegate modal_field_row_map(input_fields, inner_width), to: Modals
  defdelegate modal_input_row_count(fields, modal_width), to: Modals

  # --- Main Render Entrypoints ---

  @doc """
  Renders the complete UI component tree for current app state.
  """
  def render(app) do
    render_scene(app).widgets
  end

  @doc """
  Renders the complete UI component tree alongside per-pane soft-wrap metadata
  (`wrapped_regions`) so `Strata.UI.Selection` preserves line-break provenance
  without duplicating formatting or wrapping logic.
  """
  def render_scene(app) do
    areas = Layout.layout_for(app)

    header_item = render_header(app, areas.header)
    sidebar_item = render_sidebar(app, areas.sidebar)
    tabs_item = render_tab_bar(app, areas.tabs)

    {main_pane_items, editor_regions, datagrid_regions} =
      case Map.get(areas, :graph) do
        %{} = graph_area ->
          {SchemaGraphRenderer.render(app, graph_area), [], []}

        nil ->
          {ed_item, ed_reg} = Editor.render_with_meta(app, areas.editor)
          {dg_item, dg_reg} = DataGrid.render_with_meta(app, areas.datagrid)
          {[ed_item, dg_item], ed_reg, dg_reg}
      end

    ai_panel_items =
      case Map.get(areas, :ai_panel) do
        %{} = ai_area ->
          active_id = Map.get(app, :active_tab_id)
          tab = Enum.find(Map.get(app, :tabs, []), &(Map.get(&1, :id) == active_id))
          AIChatPanel.render(app, tab, ai_area)

        nil ->
          []
      end

    footer_item = render_footer(app, areas.footer)
    {modal_items, modal_regions} = Modals.render_with_meta(app, app.window_size)

    selection_items =
      case Map.get(app, :selection) do
        %{text_selection: {anchor, current}, screen: %{} = screen, bounds: %{} = bounds} ->
          Strata.UI.Selection.render_overlays(screen, anchor, current, bounds)

        _ ->
          []
      end

    widgets =
      List.flatten(
        [header_item, sidebar_item, tabs_item] ++
          main_pane_items ++
          ai_panel_items ++ [footer_item] ++ modal_items ++ selection_items
      )

    %{
      widgets: widgets,
      wrapped_regions: editor_regions ++ datagrid_regions ++ modal_regions
    }
  end

  defp render_tab_bar(app, tabs_area) do
    tb = Layout.tab_bar_layout(app, tabs_area)

    bg_widget =
      {%ExRatatui.Widgets.Paragraph{
         text: "",
         style: %Style{fg: :gray, bg: :black}
       }, Layout.to_rect(tabs_area)}

    tab_widgets =
      Enum.flat_map(tb.tabs, fn item ->
        env = Map.get(item, :environment, :none)
        env_badge = Map.get(item, :env_badge)

        style =
          cond do
            item.active? and env == :prod ->
              %Style{fg: :white, bg: :red, modifiers: [:bold]}

            item.active? and item.kind == :table ->
              %Style{fg: :black, bg: :cyan, modifiers: [:bold]}

            item.active? ->
              %Style{fg: :black, bg: :yellow, modifiers: [:bold]}

            true ->
              %Style{fg: :white, bg: :dark_gray}
          end

        close_style =
          cond do
            item.active? and env == :prod ->
              %Style{fg: :yellow, bg: :red, modifiers: [:bold]}

            item.active? ->
              %Style{fg: :red, bg: style.bg, modifiers: [:bold]}

            true ->
              %Style{fg: :light_red, bg: :dark_gray, modifiers: [:bold]}
          end

        label_len = String.length(item.label)
        close_chars = min(4, label_len)

        main_part =
          if label_len > close_chars,
            do: String.slice(item.label, 0, label_len - close_chars),
            else: ""

        close_part = String.slice(item.label, label_len - close_chars, close_chars)

        main_spans =
          if is_binary(env_badge) and String.starts_with?(main_part, " " <> env_badge) and
               not (item.active? and env == :prod) do
            badge_len = String.length(env_badge)

            rest_part =
              String.slice(main_part, 1 + badge_len, String.length(main_part) - 1 - badge_len)

            env_color = Strata.Core.ConnectionEnv.color(env) || style.fg

            if item.active? do
              badge_style = %Style{fg: env_color, bg: :black, modifiers: [:bold]}

              [
                Span.new(" ", style: style),
                Span.new(env_badge, style: badge_style),
                Span.new(rest_part, style: style)
              ]
            else
              [
                Span.new(" " <> env_badge, style: %{style | fg: env_color, modifiers: [:bold]}),
                Span.new(rest_part, style: style)
              ]
            end
          else
            [Span.new(main_part, style: style)]
          end

        line = Line.new(main_spans ++ [Span.new(close_part, style: close_style)])

        [{%ExRatatui.Widgets.Paragraph{text: [line], style: style}, Layout.to_rect(item.rect)}]
      end)

    new_btn_widgets =
      case tb.new_sql_rect do
        %{} = r ->
          [
            {%ExRatatui.Widgets.Paragraph{
               text: " [+ SQL] ",
               style: %Style{fg: :green, modifiers: [:bold]}
             }, Layout.to_rect(r)}
          ]

        nil ->
          []
      end

    [bg_widget] ++ tab_widgets ++ new_btn_widgets
  end

  defp render_header(app, area) do
    if area.height > 0 do
      table_option =
        if Map.get(app, :active_view) == :table_view,
          do: "[★ 1: Table View]",
          else: "[ 1: Table View ]"

      query_option =
        if Map.get(app, :active_view) == :query_view,
          do: "[★ 2: Query View]",
          else: "[ 2: Query View ]"

      header_text = " 🗄️ Strata TUI  │  View: #{table_option} #{query_option}"

      widget = %ExRatatui.Widgets.Paragraph{
        text: header_text,
        style: %Style{fg: :white, bg: :blue}
      }

      {widget, Layout.to_rect(area)}
    else
      widget = %ExRatatui.Widgets.Paragraph{text: ""}
      {widget, Layout.to_rect(area)}
    end
  end

  defp render_sidebar(app, area) do
    sidebar_vp = SidebarRenderer.render_viewport(app, area)
    fg = if app.focus == :sidebar, do: :yellow, else: :cyan

    viewport_h = sidebar_vp.viewport_h
    max_offset = sidebar_vp.max_offset
    clamped_offset = sidebar_vp.clamped_offset
    global_selected = sidebar_vp.selected_index

    local_selected =
      if sidebar_vp.styled_items != [] and global_selected >= clamped_offset and
           global_selected < clamped_offset + viewport_h do
        global_selected - clamped_offset
      else
        nil
      end

    hl_style =
      if app.focus == :sidebar do
        %Style{fg: :black, bg: :yellow, modifiers: [:bold]}
      else
        %Style{fg: :yellow, modifiers: [:bold]}
      end

    list_widget = %ExRatatui.Widgets.List{
      items: sidebar_vp.styled_items,
      selected: local_selected,
      highlight_symbol: "▸ ",
      highlight_style: hl_style,
      scroll_padding: 0,
      block: %ExRatatui.Widgets.Block{
        title: " #{sidebar_vp.title} ",
        borders: [:all],
        border_type: :rounded,
        border_style: %Style{fg: fg}
      }
    }

    rect = Layout.to_rect(area)

    if max_offset > 0 do
      scrollbar_widget = %ExRatatui.Widgets.Scrollbar{
        orientation: :vertical_right,
        content_length: max_offset,
        position: clamped_offset,
        thumb_symbol: "┃",
        track_symbol: "│",
        thumb_style: %Style{fg: :yellow},
        track_style: %Style{fg: :dark_gray}
      }

      [{list_widget, rect}, {scrollbar_widget, rect}]
    else
      [{list_widget, rect}]
    end
  end

  defp render_footer(app, area) do
    footer_chunk = Footer.render(app, area)
    raw_status = Map.get(footer_chunk, :status_message)

    status =
      if is_binary(raw_status) do
        String.replace(raw_status, ~r/\s*\r?\n\s*/, " ")
      else
        raw_status
      end

    line =
      if is_binary(status) and status != "" and status != "Ready" do
        status_style =
          cond do
            String.contains?(status, ["❌", "Error", "error", "failed", "rolled back"]) ->
              %Style{fg: :white, bg: :red, modifiers: [:bold]}

            String.contains?(status, ["⏳", "⚠️", "Loading", "Executing"]) ->
              %Style{fg: :black, bg: :yellow, modifiers: [:bold]}

            true ->
              %Style{fg: :black, bg: :cyan, modifiers: [:bold]}
          end

        total_w = max(20, Map.get(area, :width, 120))
        status_badge = " #{status} "
        max_status_w = max(16, total_w - 4)

        clipped_status =
          if String.length(status_badge) > max_status_w do
            String.slice(status_badge, 0, max_status_w - 3) <> "... "
          else
            status_badge
          end

        avail_shortcuts = total_w - String.length(clipped_status) - 1

        if avail_shortcuts >= 12 do
          sc_part = " " <> footer_chunk.shortcuts_text <> "  "

          sc_clipped =
            if String.length(sc_part) > avail_shortcuts,
              do: String.slice(sc_part, 0, avail_shortcuts),
              else: sc_part

          Line.new([
            Span.new(sc_clipped, style: %Style{fg: :black, bg: :white}),
            Span.new(clipped_status, style: status_style)
          ])
        else
          Line.new([Span.new(clipped_status, style: status_style)])
        end
      else
        Line.new([Span.new(" " <> footer_chunk.text, style: %Style{fg: :black, bg: :white})])
      end

    widget = %ExRatatui.Widgets.Paragraph{
      text: [line],
      style: %Style{fg: :black, bg: :white}
    }

    {widget, Layout.to_rect(area)}
  end
end
