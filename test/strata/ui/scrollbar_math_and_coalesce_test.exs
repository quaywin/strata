defmodule Strata.UI.ScrollbarMathAndCoalesceTest do
  use ExUnit.Case, async: true

  alias ExRatatui.{CellSession, Event.Mouse, Event.Resize, Layout.Rect, Widgets.Scrollbar}
  alias Strata.UI.{App, Renderer, ScrollbarMath, Selection}
  alias Strata.UI.Components.{AIChatPanel, DataGrid}
  alias Strata.UI.Handlers.Mouse, as: MouseHandler

  describe "ScrollbarMath" do
    test "thumb and pos_for_thumb round-trip cleanly" do
      {top, len} = ScrollbarMath.thumb(20, 100, 0)
      assert top == 0
      assert len >= 1
      assert ScrollbarMath.pos_for_thumb(20, 100, 0) == 0
      assert ScrollbarMath.pos_for_thumb(20, 100, 20 - len) == 100
      assert ScrollbarMath.pos_for_thumb(20, 100, div(20 - len, 2)) in 40..60
    end

    test "thumb/4 matches ExRatatui Scrollbar rendered cells across vertical and horizontal cases" do
      for h <- [3, 5, 10, 12, 20, 24],
          max_scroll <- [1, 2, 3, 5, 10, 20, 50, 100],
          pos <- Enum.uniq([0, 1, div(max_scroll, 2), max(0, max_scroll - 1), max_scroll]) do
        session = CellSession.new(2, h)

        sb = %Scrollbar{
          orientation: :vertical_right,
          content_length: max_scroll,
          position: pos,
          thumb_symbol: "┃",
          track_symbol: "│",
          begin_symbol: "▲",
          end_symbol: "▼"
        }

        :ok = CellSession.draw(session, [{sb, %Rect{x: 0, y: 0, width: 2, height: h}}])
        snap = CellSession.take_cells(session)
        CellSession.close(session)

        actual_ys =
          snap.cells
          |> Enum.filter(&(&1.col == 1 and &1.symbol == "┃"))
          |> Enum.map(& &1.row)
          |> Enum.sort()

        {t_start, t_len} = ScrollbarMath.thumb(h - 2, max_scroll, pos, arrows?: true)
        expected_ys = Enum.to_list((1 + t_start)..(1 + t_start + t_len - 1))

        assert actual_ys == expected_ys,
               "vertical mismatch h=#{h} max_scroll=#{max_scroll} pos=#{pos}"
      end

      for w <- [10, 20, 40],
          max_scroll <- [1, 5, 50],
          pos <- Enum.uniq([0, div(max_scroll, 2), max_scroll]) do
        session = CellSession.new(w, 4)

        sb = %Scrollbar{
          orientation: :horizontal_bottom,
          content_length: max_scroll,
          position: pos,
          thumb_symbol: "━",
          track_symbol: "─",
          begin_symbol: "◀",
          end_symbol: "▶"
        }

        :ok = CellSession.draw(session, [{sb, %Rect{x: 0, y: 0, width: w, height: 4}}])
        snap = CellSession.take_cells(session)
        CellSession.close(session)

        actual_xs =
          snap.cells
          |> Enum.filter(&(&1.row == 3 and &1.symbol == "━"))
          |> Enum.map(& &1.col)
          |> Enum.sort()

        {t_start, t_len} = ScrollbarMath.thumb(w - 2, max_scroll, pos, arrows?: true)
        expected_xs = Enum.to_list((1 + t_start)..(1 + t_start + t_len - 1))

        assert actual_xs == expected_xs,
               "horizontal mismatch w=#{w} max_scroll=#{max_scroll} pos=#{pos}"
      end
    end

    test "hit_vertical handles arrows, thumb, track, and arrows?: false" do
      rect = %{x: 10, y: 5, width: 20, height: 12}
      edge_x = rect.x + rect.width - 1

      assert ScrollbarMath.hit_vertical(edge_x - 1, 7, rect, 100, 0) == :none
      assert ScrollbarMath.hit_vertical(edge_x, 5, rect, 100, 0) == {:arrow, -1}
      assert ScrollbarMath.hit_vertical(edge_x, 16, rect, 100, 0) == {:arrow, 1}
      assert {:thumb, 0, 10} = ScrollbarMath.hit_vertical(edge_x, 6, rect, 100, 0)
      assert {:track, target, 10} = ScrollbarMath.hit_vertical(edge_x, 14, rect, 100, 0)
      assert target > 0

      assert {:thumb, 0, 12} =
               ScrollbarMath.hit_vertical(edge_x, 5, rect, 100, 0, arrows?: false)
    end

    test "hit_horizontal handles left/right arrows, thumb, and track" do
      rect = %{x: 2, y: 10, width: 14, height: 5}
      bot_y = rect.y + rect.height - 1

      assert ScrollbarMath.hit_horizontal(2, bot_y, rect, 50, 0) == {:arrow, -1}
      assert ScrollbarMath.hit_horizontal(15, bot_y, rect, 50, 0) == {:arrow, 1}
      assert {:thumb, 0, 12} = ScrollbarMath.hit_horizontal(3, bot_y, rect, 50, 0)
      assert {:track, target, 12} = ScrollbarMath.hit_horizontal(13, bot_y, rect, 50, 0)
      assert target > 0
    end
  end

  describe "Selection.smart_token_bounds/2" do
    test "prioritizes UUID, URL, IP, path, key=val, and Unicode word" do
      uuid = "550e8400-e29b-41d4-a716-446655440000"
      assert Selection.smart_token_bounds("id=#{uuid} ok", 6) == {3, 3 + String.length(uuid) - 1}

      url = "https://example.com/a/b?x=1"

      assert Selection.smart_token_bounds("GET #{url}, next", 10) ==
               {4, 4 + String.length(url) - 1}

      assert Selection.smart_token_bounds("from 10.20.30.40:8080 ok", 7) == {5, 20}
      # Out-of-range IPv4 octets must not match IPv4+port pattern
      assert Selection.smart_token_bounds("ip 999.999.999.999:8080 ok", 5) == {3, 17}

      assert Selection.smart_token_bounds("path=/api/v1/users ok", 8) == {5, 17}
      # Interior slash without left boundary must not match "/b/c"
      assert Selection.smart_token_bounds("a/b/c", 2) == {2, 2}

      assert Selection.smart_token_bounds("user=\"alice\" ok", 7) == {6, 10}
      assert Selection.smart_token_bounds("hello world", 1) == {0, 4}
      assert Selection.smart_token_bounds("\"café\"", 2) == {1, 4}
    end
  end

  describe "Interactive scrollbar & 16ms frame coalescing" do
    test "dragging DataGrid vertical scrollbar thumb scrolls rendered rows and updates pointer" do
      rows = Enum.map(1..120, fn i -> [i, "row-#{i}"] end)
      grid = DataGrid.new(["id", "name"], rows, mode: :selecting, selected_cell: {0, 0})

      app =
        App.new(
          window_size: {120, 24},
          active_view: :table_view,
          focus: :datagrid,
          datagrid_state: grid
        )

      layout = Renderer.layout({120, 24}, :table_view)
      %{grid_area: g_area} = Renderer.datagrid_areas(layout.datagrid, app)
      edge_x = g_area.x + g_area.width - 1
      thumb_y = g_area.y + 1

      assert MouseHandler.pointer_for_position(app, edge_x, thumb_y) == :grab

      {:noreply, s_down, opts_down} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: edge_x, y: thumb_y}, app)

      assert opts_down[:pointer] == :grabbing
      assert s_down.scrollbar_drag != nil

      {:noreply, s_drag1, opts_drag1} =
        App.handle_event(
          %Mouse{kind: "drag", button: "left", x: edge_x, y: g_area.y + g_area.height - 8},
          s_down
        )

      # Coalesced within 16ms of the immediate mouse-down render
      assert opts_drag1[:pointer] == :grabbing
      assert opts_drag1[:render?] == false
      assert s_drag1.pending_ui_render? == true
      assert s_drag1.datagrid_state.scroll_offset > 0
      assert s_drag1.datagrid_state.scroll_offset < 101
      {sel_r, _sel_c} = s_drag1.datagrid_state.selected_cell
      assert sel_r >= s_drag1.datagrid_state.scroll_offset

      # Rendered Table must actually advance (not snap back to row-1)
      %{widgets: widgets} = Renderer.render_scene(s_drag1)

      table_widget =
        Enum.find_value(widgets, fn
          {%ExRatatui.Widgets.Table{} = t, _rect} -> t
          _ -> nil
        end)

      first_cell = table_widget.rows |> hd() |> hd() |> Map.fetch!(:content)
      assert first_cell == "#{s_drag1.datagrid_state.scroll_offset + 1}"

      # Flushing emits the trailing render and clears pending flag
      {:noreply, s_flushed} = App.handle_info(:flush_ui_frame, s_drag1)
      assert s_flushed.pending_ui_render? == false
      assert s_flushed.ui_flush_timer == nil

      # Drag after >16ms renders immediately (leading edge)
      s_aged = %{s_flushed | last_ui_render_ms: s_flushed.last_ui_render_ms - 25}

      {:noreply, s_drag2, opts_drag2} =
        App.handle_event(
          %Mouse{kind: "drag", button: "left", x: edge_x, y: g_area.y + g_area.height - 2},
          s_aged
        )

      assert opts_drag2[:render?] == true
      assert s_drag2.datagrid_state.scroll_offset == 101

      # Immediate follow-up drag to same pinned row does not schedule a redundant render
      {:noreply, s_same, opts_same} =
        App.handle_event(
          %Mouse{kind: "drag", button: "left", x: edge_x, y: g_area.y + g_area.height - 2},
          s_drag2
        )

      assert opts_same[:render?] == false
      assert s_same.pending_ui_render? == false

      # Immediate follow-up drag to a different row defers again; mouse up cancels timer
      {:noreply, s_drag3, opts_drag3} =
        App.handle_event(
          %Mouse{kind: "drag", button: "left", x: edge_x, y: g_area.y + g_area.height - 10},
          s_drag2
        )

      assert opts_drag3[:render?] == false
      assert s_drag3.pending_ui_render? == true

      # Resize cancels active scrollbar drag and pending flush
      {:noreply, s_resized} = App.handle_event(%Resize{width: 100, height: 22}, s_drag3)
      assert s_resized.scrollbar_drag == nil
      assert s_resized.pending_ui_render? == false
      assert s_resized.ui_flush_timer == nil

      {:noreply, s_up, _opts_up} =
        App.handle_event(
          %Mouse{kind: "up", button: "left", x: edge_x, y: g_area.y + g_area.height - 10},
          s_drag3
        )

      assert s_up.scrollbar_drag == nil
      assert s_up.pending_ui_render? == false
      assert s_up.ui_flush_timer == nil

      # Flush on cleared state is a no-op
      {:noreply, s_noop, opts_noop} = App.handle_info(:flush_ui_frame, s_up)
      assert s_noop.pending_ui_render? == false
      assert opts_noop[:render?] == false
    end

    test "Inspector scrollbar arrows are clickable" do
      long_json = Jason.encode!(Map.new(1..30, fn i -> {"key_#{i}", "value_#{i}"} end))

      grid =
        DataGrid.new(["id", "meta"], [[1, long_json]], mode: :selecting, selected_cell: {0, 1})

      app =
        App.new(
          window_size: {120, 20},
          active_view: :table_view,
          focus: :datagrid,
          datagrid_state: grid
        )
        |> App.open_inspector()

      layout = Renderer.layout({120, 20}, :table_view)
      %{inspector_area: i_area} = Renderer.datagrid_areas(layout.datagrid, app)
      %{value_area: v_area} = Renderer.inspector_areas(i_area)
      edge_x = v_area.x + v_area.width - 1
      down_arrow_y = v_area.y + v_area.height - 1

      assert MouseHandler.pointer_for_position(app, edge_x, down_arrow_y) == :pointer

      assert {:jump, scrolled} = MouseHandler.try_scrollbar_down(app, edge_x, down_arrow_y)
      assert scrolled.inspector.value_scroll == 1
      assert %{target: :inspector_value, delta: 1, ref: ref} = scrolled.scrollbar_hold

      # Matching tick continues stepping; stale ref tick is ignored
      {:noreply, ticked, opts_tick} = App.handle_info({:scrollbar_hold_tick, ref}, scrolled)
      assert opts_tick[:render?] == true
      assert ticked.inspector.value_scroll == 2
      assert ticked.scrollbar_hold != nil

      {:noreply, stale, opts_stale} = App.handle_info({:scrollbar_hold_tick, make_ref()}, ticked)
      assert opts_stale[:render?] == false
      assert stale.inspector.value_scroll == 2

      # Modal open cancels active hold cleanly
      modal_hold = App.push_modal(ticked, Strata.UI.Components.ActionsModal.new(grid))

      {:noreply, after_modal, opts_modal} =
        App.handle_info({:scrollbar_hold_tick, ref}, modal_hold)

      assert opts_modal[:render?] == false
      assert after_modal.scrollbar_hold == nil

      # Mouse up cancels active hold timer cleanly
      {:noreply, released, _} =
        App.handle_event(%Mouse{kind: "up", button: "left", x: edge_x, y: down_arrow_y}, ticked)

      assert released.scrollbar_hold == nil

      # Stepping to the upper boundary stops and clears scrollbar_hold automatically
      one_from_top = put_in(app.inspector.value_scroll, 1)
      assert {:jump, back_up} = MouseHandler.try_scrollbar_down(one_from_top, edge_x, v_area.y)
      assert back_up.inspector.value_scroll == 0
      assert back_up.scrollbar_hold == nil

      # Resize also cancels active hold
      assert {:jump, held_again} = MouseHandler.try_scrollbar_down(app, edge_x, down_arrow_y)
      assert held_again.scrollbar_hold != nil
      {:noreply, resized} = App.handle_event(%Resize{width: 100, height: 22}, held_again)
      assert resized.scrollbar_hold == nil
    end

    test "Sidebar hides scrollbar when fitting and supports interactive thumb drag when overflowing" do
      short_app = App.new(window_size: {120, 24}, active_view: :table_view, focus: :sidebar)

      short_widgets = Renderer.render(short_app)
      refute Enum.any?(short_widgets, fn {w, _r} -> is_struct(w, Scrollbar) end)

      nodes = [
        %{
          id: "conn_1",
          label: "local",
          type: :connection,
          expanded?: true,
          children:
            Enum.map(1..40, fn i ->
              %{id: "tbl_#{i}", label: "table_#{i}", type: :table, expanded?: false, children: []}
            end)
        }
      ]

      app =
        App.new(window_size: {120, 20}, active_view: :table_view, focus: :sidebar)
        |> put_in([Access.key(:sidebar), Access.key(:nodes)], nodes)

      layout = Renderer.layout({120, 20}, :table_view)
      sb_area = layout.sidebar
      edge_x = sb_area.x + sb_area.width - 1
      thumb_y = sb_area.y + 1

      assert MouseHandler.pointer_for_position(app, edge_x, thumb_y) == :grab

      {:noreply, s_down, opts_down} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: edge_x, y: thumb_y}, app)

      assert opts_down[:pointer] == :grabbing
      assert s_down.scrollbar_drag.target == :sidebar

      {:noreply, s_drag, _} =
        App.handle_event(
          %Mouse{kind: "drag", button: "left", x: edge_x, y: sb_area.y + sb_area.height - 2},
          s_down
        )

      assert s_drag.sidebar.scroll_offset > 0

      # Pinned drag at bottom produces no redundant render
      {:noreply, s_same, opts_same} =
        App.handle_event(
          %Mouse{kind: "drag", button: "left", x: edge_x, y: sb_area.y + sb_area.height - 2},
          s_drag
        )

      assert opts_same[:render?] == false
      assert s_same.sidebar.scroll_offset == s_drag.sidebar.scroll_offset
      if is_reference(s_drag.ui_flush_timer), do: Process.cancel_timer(s_drag.ui_flush_timer)

      # Clicking up arrow nudges offset back by 1
      assert {:jump, s_up_arrow} = MouseHandler.try_scrollbar_down(s_drag, edge_x, sb_area.y)
      assert s_up_arrow.sidebar.scroll_offset == s_drag.sidebar.scroll_offset - 1
      MouseHandler.cancel_scrollbar_hold(s_up_arrow)
    end

    test "SchemaGraph vertical scrollbar supports arrow click and thumb drag" do
      graph_nodes =
        Enum.map(1..24, fn i ->
          %{
            id: "public.table_#{i}",
            schema: "public",
            table: "table_#{i}",
            columns: [
              %{name: "id", type: "integer", pk?: true, fk?: false},
              %{name: "name", type: "text", pk?: false, fk?: false}
            ]
          }
        end)

      raw_graph = %{nodes: graph_nodes, edges: []}

      app =
        App.new(window_size: {120, 20}, active_view: :graph_view, focus: :graph)
        |> put_in([Access.key(:schema_graph), Access.key(:profile_id)], "p1")
        |> put_in([Access.key(:schema_graph), Access.key(:profile_name)], "demo")
        |> put_in([Access.key(:schema_graph), Access.key(:raw_graph)], raw_graph)

      layout = Renderer.layout({120, 20}, :graph_view)
      g_area = layout.graph
      {_sy, max_sy} = Strata.UI.Renderer.SchemaGraph.scroll_bounds(app, g_area)
      assert max_sy > 0

      edge_x = g_area.x + g_area.width - 1
      thumb_y = g_area.y + 1
      down_arrow_y = g_area.y + g_area.height - 1

      assert MouseHandler.pointer_for_position(app, edge_x, thumb_y) == :grab
      assert MouseHandler.pointer_for_position(app, edge_x, down_arrow_y) == :pointer

      assert {:jump, nudged} = MouseHandler.try_scrollbar_down(app, edge_x, down_arrow_y)
      assert nudged.schema_graph.scroll_y == 1
      nudged = MouseHandler.cancel_scrollbar_hold(nudged)

      {:noreply, s_down, _} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: edge_x, y: thumb_y}, nudged)

      assert s_down.scrollbar_drag.target == :schema_graph_v

      {:noreply, s_drag, _} =
        App.handle_event(
          %Mouse{kind: "drag", button: "left", x: edge_x, y: g_area.y + g_area.height - 2},
          s_down
        )

      assert s_drag.schema_graph.scroll_y == max_sy
      if is_reference(s_drag.ui_flush_timer), do: Process.cancel_timer(s_drag.ui_flush_timer)
    end

    test "DataGrid bottom-right border shows row range when horizontal scrollbar is absent" do
      rows = Enum.map(1..50, fn i -> [i, "r#{i}"] end)
      grid = DataGrid.new(["id", "name"], rows, mode: :selecting, selected_cell: {0, 0})

      app =
        App.new(
          window_size: {120, 20},
          active_view: :table_view,
          focus: :datagrid,
          datagrid_state: grid
        )

      %{widgets: widgets} = Renderer.render_scene(app)

      table_widget =
        Enum.find_value(widgets, fn
          {%ExRatatui.Widgets.Table{} = t, _rect} -> t
          _ -> nil
        end)

      assert table_widget != nil

      assert Enum.any?(table_widget.block.titles, fn t ->
               t.position == :bottom and t.alignment == :right and t.content =~ "/50 "
             end)
    end

    test "Inspector moves scroll counters to bottom-right border and AIChatPanel caches history_data" do
      long_json = Jason.encode!(Map.new(1..30, fn i -> {"key_#{i}", "value_#{i}"} end))

      grid =
        DataGrid.new(["id", "meta"], [[1, long_json]], mode: :selecting, selected_cell: {0, 1})

      app =
        App.new(
          window_size: {120, 20},
          active_view: :table_view,
          focus: :datagrid,
          datagrid_state: grid
        )
        |> App.open_inspector()

      %{widgets: widgets} = Renderer.render_scene(app)

      inspector_val =
        Enum.find_value(widgets, fn
          {%ExRatatui.Widgets.Paragraph{block: %{title: title}} = p, _rect}
          when is_binary(title) ->
            if String.contains?(title, "meta"), do: p, else: nil

          _ ->
            nil
        end)

      assert inspector_val != nil

      assert Enum.any?(inspector_val.block.titles, fn t ->
               t.position == :bottom and t.alignment == :right and t.content =~ "1/"
             end)

      # AIChatPanel.history_data caches lines when scroll_top changes
      tab = %{
        id: "tab_ai",
        name: "Query 1",
        ai_messages:
          Enum.map(1..8, fn i ->
            %{
              id: "m#{i}",
              prompt: "question #{i}",
              sql: "SELECT #{i}",
              is_read_only: true,
              explanation: "expl #{i}",
              error: nil,
              status: :done
            }
          end)
      }

      area = %{x: 80, y: 1, width: 38, height: 12}
      d1 = AIChatPanel.history_data(app, tab, area)
      d2 = AIChatPanel.history_data(put_in(app.ai.history_scroll, 2), tab, area)
      assert d1.lines == d2.lines
      assert d2.scroll_top == 2
    end

    test "double-click copies smart token in Inspector while DataGrid double-click still opens Inspector" do
      uuid = "550e8400-e29b-41d4-a716-446655440000"

      grid =
        DataGrid.new(["id", "payload"], [[1, "req=#{uuid} ok"]],
          mode: :selecting,
          selected_cell: {0, 1}
        )

      app =
        App.new(
          window_size: {120, 24},
          active_view: :table_view,
          focus: :datagrid,
          datagrid_state: grid
        )

      layout = Renderer.layout({120, 24}, :table_view)
      %{grid_area: g_area} = Renderer.datagrid_areas(layout.datagrid, app)

      # Double-click on DataGrid body opens Inspector (NOT hijacked by word copy)
      gx = g_area.x + 2
      gy = g_area.y + 2

      {:noreply, g1, _} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: gx, y: gy}, app)

      {:noreply, g2, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: gx, y: gy}, g1)
      {:noreply, g3, _} = App.handle_event(%Mouse{kind: "down", button: "left", x: gx, y: gy}, g2)
      {:noreply, g4, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: gx, y: gy}, g3)
      assert g4.inspector.open == true

      # Double-click on wrapped UUID inside Inspector value pane copies the FULL UUID
      insp_app = App.open_inspector(app)
      %{inspector_area: i_area} = Renderer.datagrid_areas(layout.datagrid, insp_app)
      %{value_area: v_area} = Renderer.inspector_areas(i_area)
      vx = v_area.x + 1 + 8
      vy = v_area.y + 1

      {:noreply, i1, _} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: vx, y: vy}, insp_app)

      {:noreply, i2, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: vx, y: vy}, i1)
      {:noreply, i3, _} = App.handle_event(%Mouse{kind: "down", button: "left", x: vx, y: vy}, i2)
      {:noreply, i4, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: vx, y: vy}, i3)
      assert i4.status_message =~ "Copied word:"
      assert {:ok, ^uuid} = Strata.Clipboard.paste()

      # Triple-click on same line copies the full wrapped logical line
      {:noreply, t1, _} = App.handle_event(%Mouse{kind: "down", button: "left", x: vx, y: vy}, i4)
      {:noreply, t2, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: vx, y: vy}, t1)
      assert t2.status_message =~ "Copied line:"
      assert {:ok, "req=" <> rest} = Strata.Clipboard.paste()
      assert rest == "#{uuid} ok"

      # Fourth rapid click cycles back to single click instead of copying line again
      t2_cleared = %{t2 | status_message: "Ready"}

      {:noreply, c4_down, _} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: vx, y: vy}, t2_cleared)

      {:noreply, c4_up, _} =
        App.handle_event(%Mouse{kind: "up", button: "left", x: vx, y: vy}, c4_down)

      assert c4_up.status_message == "Ready"
      assert {_, 1, _} = c4_up.last_text_click

      # Double-click on modal or Editor [Run] button must not trigger multi-click word copy
      modal_app = App.push_modal(insp_app, Strata.UI.Components.ActionsModal.new(grid))

      {:noreply, m1, _} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: 60, y: 10}, modal_app)

      {:noreply, m2, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: 60, y: 10}, m1)
      {:noreply, m3, _} = App.handle_event(%Mouse{kind: "down", button: "left", x: 60, y: 10}, m2)
      {:noreply, m4, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: 60, y: 10}, m3)
      refute m4.status_message =~ "Copied word:"

      q_app = App.new(window_size: {120, 24}, active_view: :query_view, focus: :editor)
      q_layout = Renderer.layout({120, 24}, :query_view)
      %{run_rect: run_rect} = Renderer.editor_bottom_buttons(q_app, q_layout.editor)
      rx = run_rect.x + 2
      ry = run_rect.y

      {:noreply, r1, _} =
        App.handle_event(%Mouse{kind: "down", button: "left", x: rx, y: ry}, q_app)

      {:noreply, r2, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: rx, y: ry}, r1)
      {:noreply, r3, _} = App.handle_event(%Mouse{kind: "down", button: "left", x: rx, y: ry}, r2)
      {:noreply, r4, _} = App.handle_event(%Mouse{kind: "up", button: "left", x: rx, y: ry}, r3)
      refute r4.status_message =~ "Copied word:"
    end
  end
end
