defmodule Strata.UI.Handlers.MousePanes do
  @moduledoc """
  Pane-specific mouse click, scroll wheel, and scroll-lock helpers for
  Sidebar, Editor, DataGrid, Filter Bar, Inspector, Footer, and Tab Bar.
  """

  alias Strata.UI.Components.{DataGrid, Footer, Sidebar, SQLEditor}
  alias Strata.UI.Handlers.{AI, FilterBar, Grid, Input, Inspector, Tabs}
  alias Strata.UI.Handlers.Sidebar, as: SidebarHandler
  alias Strata.UI.{Renderer, StateHelpers}

  @doc "Scrolls the sidebar tree node list and keeps selection inside the viewport."
  def scroll_sidebar(app, sidebar_area, dir) do
    visible = Sidebar.visible_nodes(app)
    sidebar_viewport_h = max(1, sidebar_area.height - 2)
    total = length(visible)
    current_offset = app.sidebar_scroll_offset || 0
    max_offset = max(0, total - sidebar_viewport_h)

    new_offset =
      if dir in [:up, :left, :scroll_up, :scroll_left],
        do: max(0, current_offset - 1),
        else: min(current_offset + 1, max_offset)

    selected_idx = Enum.find_index(visible, &(&1.id == app.selected_tree_node_id)) || 0

    new_selected_idx =
      cond do
        selected_idx < new_offset -> new_offset
        selected_idx >= new_offset + sidebar_viewport_h -> new_offset + sidebar_viewport_h - 1
        true -> selected_idx
      end

    new_selected_id =
      case Enum.at(visible, new_selected_idx) do
        nil -> app.selected_tree_node_id
        node -> node.id
      end

    %{app | sidebar_scroll_offset: new_offset, selected_tree_node_id: new_selected_id}
  end

  @doc "Scrolls the data grid or inspector panel while preserving trackpad axis locking."
  def scroll_datagrid_or_inspector(app, datagrid_area, active_view, dir, x, y) do
    %{grid_area: grid_area, inspector_area: inspector_area} =
      Renderer.datagrid_areas(datagrid_area, app)

    if inspector_area != nil and StateHelpers.inside_area?(x, y, inspector_area) do
      if dir in [:up, :scroll_up, :down, :scroll_down] do
        {allow?, new_lock} = evaluate_scroll_lock(app.scroll_lock, :vertical)
        app = %{app | scroll_lock: new_lock}

        if allow? do
          insp_areas = Renderer.inspector_areas(inspector_area)
          delta = if dir in [:up, :scroll_up], do: -3, else: 3

          if insp_areas.summary_area != nil and
               StateHelpers.inside_area?(x, y, insp_areas.summary_area) do
            Inspector.scroll_inspector(app, :summary, delta)
          else
            Inspector.scroll_inspector(app, :value, delta)
          end
        else
          app
        end
      else
        app
      end
    else
      grid = app.datagrid_state || DataGrid.new()
      vh = max(1, grid_area.height - 3)
      max_w = max(1, grid_area.width - 3)
      is_bottom_bar? = y >= grid_area.y + grid_area.height - 1

      raw_direction =
        cond do
          dir in [:left, :scroll_left] -> :left
          dir in [:right, :scroll_right] -> :right
          is_bottom_bar? and dir in [:up, :scroll_up] -> :left
          is_bottom_bar? and dir in [:down, :scroll_down] -> :right
          dir in [:up, :scroll_up] -> :up
          true -> :down
        end

      raw_axis = if raw_direction in [:left, :right], do: :horizontal, else: :vertical
      {allow?, new_app_lock} = evaluate_scroll_lock(app.scroll_lock, raw_axis)

      if allow? do
        step = if raw_direction in [:up, :down], do: 3, else: 1

        updated_grid =
          DataGrid.scroll_viewport(grid, raw_direction, vh, max_width: max_w, step: step)

        app = %{
          app
          | datagrid_state: updated_grid,
            focus: :datagrid,
            scroll_lock: new_app_lock
        }

        if active_view in [:table_view, :query_view] and raw_direction == :down do
          Grid.maybe_load_more(app, vh)
        else
          app
        end
      else
        %{app | scroll_lock: new_app_lock}
      end
    end
  end

  @doc "Handles mouse click inside the sidebar connection/table tree."
  def handle_sidebar_click(app, _x, y, sidebar_area, async_load?) do
    app =
      app
      |> StateHelpers.cancel_inline_edit_if_active()
      |> Tabs.set_focus(:sidebar)

    rel_y = y - sidebar_area.y - 1
    visible = Sidebar.visible_nodes(app)
    sidebar_viewport_h = max(1, sidebar_area.height - 2)
    sidebar_scroll_top = app.sidebar_scroll_offset || 0
    target_idx = sidebar_scroll_top + rel_y

    if rel_y >= 0 and rel_y < sidebar_viewport_h and target_idx >= 0 and
         target_idx < length(visible) do
      target_item = Enum.at(visible, target_idx)

      if target_item do
        new_offset =
          SidebarHandler.clamp_sidebar_offset(
            sidebar_scroll_top,
            target_idx,
            sidebar_viewport_h,
            length(visible)
          )

        app = %{
          app
          | selected_tree_node_id: target_item.id,
            sidebar_scroll_offset: new_offset
        }

        app =
          cond do
            target_item.type in [:table, :view] ->
              if async_load? do
                Grid.load_table_async(app, target_item.label)
              else
                Sidebar.load_table_data(app, target_item.label)
              end

            SidebarHandler.unconnected_sidebar_item?(app, target_item) ->
              SidebarHandler.refresh_selected_connection_schema_async(app)

            true ->
              Sidebar.handle_key(app, :enter)
          end

        updated_visible =
          Sidebar.flatten_visible_nodes(app.sidebar_nodes, app.selected_tree_node_id)

        updated_sel_idx =
          Enum.find_index(updated_visible, &(&1.id == app.selected_tree_node_id)) || 0

        final_offset =
          SidebarHandler.clamp_sidebar_offset(
            app.sidebar_scroll_offset || 0,
            updated_sel_idx,
            sidebar_viewport_h,
            length(updated_visible)
          )

        %{app | sidebar_scroll_offset: final_offset}
      else
        app
      end
    else
      app
    end
  end

  @doc "Handles mouse click inside the SQL editor pane (completion, buttons, or cursor)."
  def handle_editor_click(app, x, y, editor_area) do
    comp_rect = Renderer.editor_completion_rect(app, editor_area)
    %{run_rect: run_rect, ai_rect: ai_rect} = Renderer.editor_bottom_buttons(app, editor_area)

    cond do
      comp_rect != nil and StateHelpers.inside_area?(x, y, comp_rect) ->
        app
        |> StateHelpers.cancel_inline_edit_if_active()
        |> Tabs.set_focus(:editor)
        |> apply_clicked_completion(y, comp_rect)

      run_rect != nil and StateHelpers.inside_area?(x, y, run_rect) ->
        app
        |> StateHelpers.cancel_inline_edit_if_active()
        |> Tabs.set_focus(:editor)
        |> Grid.execute_sql_query_async()

      ai_rect != nil and StateHelpers.inside_area?(x, y, ai_rect) ->
        app
        |> StateHelpers.cancel_inline_edit_if_active()
        |> AI.open_ai_sql_prompt()

      true ->
        app
        |> StateHelpers.cancel_inline_edit_if_active()
        |> Tabs.set_focus(:editor)
        |> place_editor_cursor_at_click(x, y, editor_area)
    end
  end

  @doc "Applies axis-lock and inertia damping for trackpad/mouse wheel scroll bursts."
  def evaluate_scroll_lock(scroll_lock, raw_axis) do
    now = System.monotonic_time(:millisecond)
    {locked_axis, last_time, burst_count} = scroll_lock || {nil, 0, 0}
    dt = now - last_time
    idle_timeout? = dt > 150

    {current_axis, new_burst_count, new_lock} =
      if idle_timeout? or locked_axis == nil do
        {raw_axis, 1, {raw_axis, now, 1}}
      else
        cnt = burst_count + 1
        {locked_axis, cnt, {locked_axis, now, cnt}}
      end

    is_inertia_tail? = not idle_timeout? and new_burst_count > 4 and dt > 35
    is_h_damped? = raw_axis == :horizontal and not idle_timeout? and rem(new_burst_count, 2) != 0
    allow? = raw_axis == current_axis and not is_inertia_tail? and not is_h_damped?
    {allow?, new_lock}
  end

  @doc "Handles mouse click inside the datagrid pane (dropdown, filter bar, inspector, or grid)."
  def handle_datagrid_click(app, x, y, layout) do
    app =
      app
      |> StateHelpers.cancel_inline_edit_if_active()
      |> Tabs.set_focus(:datagrid)

    areas = Renderer.datagrid_areas(layout.datagrid, app)
    dd = Renderer.filter_dropdown_data(app, layout.datagrid)

    cond do
      dd != nil and StateHelpers.inside_area?(x, y, dd.rect) ->
        rel_y = y - dd.rect.y - 1
        inner_h = max(1, dd.rect.height - 2)

        scroll_top =
          if length(dd.items) > inner_h, do: max(0, dd.selected_index - inner_h + 1), else: 0

        if rel_y >= 0 and rel_y < inner_h do
          FilterBar.select_filter_dropdown_item(
            app,
            Enum.at(dd.items, scroll_top + rel_y),
            Input.filter_callbacks()
          )
        else
          app
        end

      areas.filter_area != nil and StateHelpers.inside_area?(x, y, areas.filter_area) ->
        handle_filter_bar_click(app, x, areas.filter_area)

      areas.inspector_area != nil and StateHelpers.inside_area?(x, y, areas.inspector_area) ->
        handle_inspector_click(app, y, areas.inspector_area)

      true ->
        handle_grid_body_click(app, x, y, areas.grid_area)
    end
  end

  @doc "Handles mouse click inside the status bar shortcut hints."
  def handle_footer_click(app, x, y, footer_area) do
    actions = Footer.clickable_actions(app, footer_area)

    case Enum.find(actions, &StateHelpers.inside_area?(x, y, &1.area)) do
      %{key: :"ctrl+←/→"} ->
        Tabs.cycle_tab(app, 1)

      %{key: :"i/d"} ->
        dispatch_footer_key(app, "i")

      %{key: key} ->
        if mapped = map_footer_key(key), do: dispatch_footer_key(app, mapped), else: app

      nil ->
        app
    end
  end

  @doc "Handles mouse click inside the open tab strip (+ new query, close, or switch)."
  def handle_tab_bar_click(app, x, _y, tabs_area) do
    tb = Renderer.tab_bar_layout(app, tabs_area)

    if tb.new_sql_rect != nil and StateHelpers.inside_area?(x, tabs_area.y, tb.new_sql_rect) do
      Tabs.request_new_sql_tab(app)
    else
      case Enum.find(tb.tabs, &StateHelpers.inside_area?(x, tabs_area.y, &1.rect)) do
        %{close_rect: close_rect, id: tab_id} ->
          if close_rect != nil and StateHelpers.inside_area?(x, tabs_area.y, close_rect) do
            Tabs.close_tab(app, tab_id, [])
          else
            Tabs.switch_tab(app, tab_id)
          end

        nil ->
          app
      end
    end
  end

  defp handle_filter_bar_click(app, x, filter_area) do
    rects = Renderer.filter_bar_rects(filter_area, app)

    cond do
      StateHelpers.inside_area?(x, filter_area.y + 1, rects.run_rect) ->
        FilterBar.handle_filter_value_key(
          %{app | filter_dropdown: nil},
          :enter,
          &Grid.refresh_active_table/2
        )

      StateHelpers.inside_area?(x, filter_area.y + 1, rects.clear_rect) ->
        FilterBar.clear_table_filter(app, &Grid.refresh_active_table/2)

      StateHelpers.inside_area?(x, filter_area.y + 1, rects.sort_rect) ->
        if app.filter_dropdown == :sort,
          do: %{app | filter_dropdown: nil, filter_dropdown_search: ""},
          else: FilterBar.open_filter_dropdown(app, :sort)

      StateHelpers.inside_area?(x, filter_area.y + 1, rects.col_rect) ->
        if app.filter_dropdown == :column,
          do: %{app | filter_dropdown: nil, filter_dropdown_search: ""},
          else: FilterBar.open_filter_dropdown(app, :column)

      StateHelpers.inside_area?(x, filter_area.y + 1, rects.op_rect) ->
        if app.filter_dropdown == :op,
          do: %{app | filter_dropdown: nil, filter_dropdown_search: ""},
          else: FilterBar.open_filter_dropdown(app, :op)

      true ->
        if app.filter_bar_open do
          %{
            app
            | filter_bar_focused: true,
              filter_bar_transient: false,
              filter_bar_focus_part: :value,
              filter_dropdown: nil
          }
        else
          FilterBar.open_filter_bar(app)
        end
    end
  end

  defp handle_inspector_click(app, y, inspector_area) do
    app = FilterBar.collapse_transient_filter_bar(app)
    insp_areas = Renderer.inspector_areas(inspector_area)

    cond do
      y == insp_areas.value_area.y ->
        %{app | inspector_open: false}

      insp_areas.summary_area != nil and y >= insp_areas.summary_area.y ->
        grid = app.datagrid_state || DataGrid.new()
        rel_y = y - insp_areas.summary_area.y - 1
        sum_vp = max(1, insp_areas.summary_area.height - 2)
        target_col = (app.inspector_summary_scroll || 0) + rel_y

        if rel_y >= 0 and rel_y < sum_vp and target_col >= 0 and
             target_col < length(grid.columns) do
          {r_idx, _c} = grid.selected_cell
          updated_grid = %{grid | selected_cell: {r_idx, target_col}, mode: :selecting}
          %{app | datagrid_state: updated_grid, inspector_value_scroll: 0}
        else
          app
        end

      true ->
        app
    end
  end

  defp handle_grid_body_click(app, x, y, grid_area) do
    app = FilterBar.collapse_transient_filter_bar(app)
    grid = app.datagrid_state || DataGrid.new()
    rel_y = y - grid_area.y - 2
    is_bottom_bar? = y >= grid_area.y + grid_area.height - 1
    total_r = DataGrid.effective_row_count(grid)

    cond do
      is_bottom_bar? ->
        vh = max(1, grid_area.height - 3)
        max_w = max(1, grid_area.width - 3)
        mid_x = grid_area.x + div(grid_area.width, 2)
        dir = if x < mid_x, do: :left, else: :right
        %{app | datagrid_state: DataGrid.move_selection(grid, dir, vh, max_width: max_w)}

      rel_y == -1 and grid.columns != [] ->
        rel_x = max(0, x - grid_area.x - 1)
        max_width = max(1, grid_area.width - 3)
        {_local_col, target_col, _col_offset} = DataGrid.col_at_x(grid, rel_x, max_width)
        Grid.sort_active_table_by_col(app, target_col)

      rel_y >= 0 and total_r > 0 ->
        viewport_h = max(1, grid_area.height - 3)
        max_top = max(0, total_r - viewport_h)
        curr_scroll = min(grid.scroll_offset || 0, max_top)
        visible_row_count = max(0, min(viewport_h, total_r - curr_scroll))

        if rel_y < visible_row_count do
          target_row = curr_scroll + rel_y
          rel_x = max(0, x - grid_area.x - 1)
          max_width = max(1, grid_area.width - 3)
          {_local_col, target_col, col_offset} = DataGrid.col_at_x(grid, rel_x, max_width)
          now = System.monotonic_time(:millisecond)

          double_clicked? =
            case app.last_grid_click do
              {{^target_row, ^target_col}, prev_ts} ->
                grid.mode == :selecting and now - prev_ts <= 500

              _ ->
                false
            end

          new_scroll =
            cond do
              target_row < curr_scroll -> max(0, target_row)
              target_row >= curr_scroll + viewport_h -> min(max_top, target_row - viewport_h + 1)
              true -> curr_scroll
            end

          updated_grid = %{
            grid
            | selected_cell: {target_row, target_col},
              scroll_offset: new_scroll,
              col_offset: col_offset,
              mode: :selecting
          }

          app =
            app
            |> Map.put(:datagrid_state, updated_grid)
            |> Map.put(:last_grid_click, {{target_row, target_col}, now})
            |> Map.put(:inspector_value_scroll, 0)
            |> Map.put(:inspector_summary_scroll, 0)

          if double_clicked?, do: Inspector.open_inspector(app), else: app
        else
          app
        end

      true ->
        app
    end
  end

  defp dispatch_footer_key(app, key) do
    cond do
      app.filter_bar_open and app.filter_bar_focused ->
        FilterBar.handle_filter_bar_key(app, key, Input.filter_callbacks())

      app.focus == :sidebar and app.sidebar_filter_active ->
        SidebarHandler.handle_sidebar_filter_key(app, key, &Grid.load_table_async/3)

      true ->
        Input.handle_key(app, key)
    end
  end

  defp map_footer_key(k) when k in [:tab, :enter, :esc, :backspace], do: k
  defp map_footer_key(:"ctrl+enter"), do: {:ctrl, "enter"}
  defp map_footer_key(:"ctrl+space"), do: {:ctrl, "space"}
  defp map_footer_key(:"ctrl+p"), do: {:ctrl, "p"}
  defp map_footer_key(:"ctrl+t"), do: {:ctrl, "t"}
  defp map_footer_key(:"ctrl+w"), do: {:ctrl, "w"}
  defp map_footer_key(:"ctrl+s"), do: {:ctrl, "s"}
  defp map_footer_key(:"ctrl+z"), do: {:ctrl, "z"}
  defp map_footer_key(:"ctrl+n"), do: {:ctrl, "n"}
  defp map_footer_key(:"ctrl+g"), do: {:ctrl, "g"}
  defp map_footer_key(:"ctrl+l"), do: {:ctrl, "l"}
  defp map_footer_key(:"ctrl+o"), do: {:ctrl, "o"}

  defp map_footer_key(k)
       when k in [:a, :c, :d, :e, :f, :r, :s, :v, :E, :I, :S, :/, :"?"],
       do: Atom.to_string(k)

  defp map_footer_key(_), do: nil

  defp place_editor_cursor_at_click(app, x, y, editor_area) do
    active_tab = Enum.find(app.tabs, &(&1.id == app.active_tab_id))

    if active_tab do
      content = active_tab.content || ""
      cursor = active_tab.cursor || {0, 0}

      %{gutter_width: gw, code_width: cw, viewport_h: viewport_h} =
        SQLEditor.editor_metrics(content, editor_area)

      layout = SQLEditor.visual_layout(content, cursor, cw)
      scroll_top = SQLEditor.effective_scroll_top(active_tab, editor_area)
      rel_y = y - (editor_area.y + 1)
      rel_x = max(0, x - (editor_area.x + 1 + gw))

      if rel_y >= 0 and rel_y < viewport_h do
        target_v_idx = max(0, min(length(layout.visual_lines) - 1, scroll_top + rel_y))
        target_vl = Enum.at(layout.visual_lines, target_v_idx)
        next_vl = Enum.at(layout.visual_lines, target_v_idx + 1)

        has_next_continuation? =
          next_vl != nil and next_vl.logical_row == target_vl.logical_row and next_vl.continued?

        max_col =
          if has_next_continuation? and target_vl.end_col > target_vl.start_col,
            do: target_vl.end_col - 1,
            else: target_vl.end_col

        target_row = target_vl.logical_row
        target_col = max(target_vl.start_col, min(max_col, target_vl.start_col + rel_x))

        updated_tabs =
          Enum.map(app.tabs, fn t ->
            if t.id == active_tab.id do
              %{
                t
                | cursor: {target_row, target_col},
                  scroll_offset: scroll_top,
                  completion: %{active?: false, suggestions: [], selected_index: 0, prefix: ""}
              }
            else
              t
            end
          end)

        %{app | tabs: updated_tabs}
      else
        app
      end
    else
      app
    end
  end

  defp apply_clicked_completion(app, y, comp_rect) do
    active = StateHelpers.active_tab(app)
    comp = Map.get(active || %{}, :completion, %{})
    suggs = Map.get(comp, :suggestions, [])
    rel_y = y - comp_rect.y - 1
    visible_h = max(1, comp_rect.height - 2)
    sel_idx = Map.get(comp, :selected_index, 0)
    list_offset = max(0, sel_idx - visible_h + 1)
    idx = list_offset + rel_y

    case Enum.at(suggs, idx) do
      nil ->
        app

      _sug ->
        updated_tabs =
          Enum.map(app.tabs, fn t ->
            if t.id == active.id,
              do: %{t | completion: %{comp | selected_index: idx}},
              else: t
          end)

        SQLEditor.handle_key(%{app | tabs: updated_tabs}, :tab)
    end
  end
end
