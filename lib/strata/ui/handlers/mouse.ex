defmodule Strata.UI.Handlers.Mouse do
  @moduledoc """
  Mouse click, scroll wheel, hover pointer, and drag text-selection dispatch
  extracted cleanly from `Strata.UI.Handlers.Input`.
  Pane-specific scroll and click helpers live in `Strata.UI.Handlers.MousePanes`.
  """

  alias Strata.UI.Components.{
    AIChatPanel,
    ConfirmModal,
    DataGrid,
    SQLEditor
  }

  alias Strata.UI.Handlers.{AI, Input, Modals, MousePanes, SchemaGraph}
  alias Strata.UI.Renderer.SchemaGraph, as: SchemaGraphRenderer
  alias Strata.UI.Renderer.Sidebar, as: SidebarRenderer
  alias Strata.UI.{Modal, Renderer, ScrollbarMath, Selection, StateHelpers}
  alias Strata.UI.State.SelectionState

  @multi_click_ms 400
  @scrollbar_hold_initial_ms 320
  @scrollbar_hold_repeat_ms 55

  @doc "Handles mouse click and scroll wheel events."
  def handle_mouse(app, {:scroll, dir, x, y}) do
    handle_mouse(app, {:scroll, dir, x, y, 1})
  end

  def handle_mouse(
        %{modals: [_ | _], modal_dropdown: %{} = dd, window_size: ws} = app,
        {:scroll, dir, _x, _y, _count}
      ) do
    dd_data = Renderer.modal_dropdown_data(app, ws)
    items = (dd_data && dd_data.items) || []
    count = length(items)

    cond do
      count == 0 ->
        app

      dir in [:up, :scroll_up] ->
        %{app | modal_dropdown: %{dd | index: max(0, dd.index - 1)}}

      dir in [:down, :scroll_down] ->
        %{app | modal_dropdown: %{dd | index: min(count - 1, dd.index + 1)}}

      true ->
        app
    end
  end

  def handle_mouse(
        %{modals: [top | rest], modal_dropdown: %{} = dd, window_size: ws} = app,
        {:click, x, y}
      ) do
    case Renderer.modal_dropdown_data(app, ws) do
      %{rect: dd_rect, items: items, scroll_top: scroll_top} when is_map(dd_rect) ->
        if StateHelpers.inside_area?(x, y, dd_rect) do
          rel_y = y - dd_rect.y - 1

          if rel_y >= 0 do
            case Enum.at(items, scroll_top + rel_y) do
              %{value: val} -> Modals.apply_modal_dropdown_choice(app, top, rest, dd.field, val)
              nil -> app
            end
          else
            app
          end
        else
          %{app | modal_dropdown: nil}
        end

      _ ->
        %{app | modal_dropdown: nil}
    end
  end

  def handle_mouse(%{modals: [top | rest]} = app, {:scroll, dir, _x, _y, _count}) do
    case Modal.scroll_list(top, dir) do
      {:ok, updated} -> %{app | modals: [updated | rest]}
      :ignored -> app
    end
  end

  def handle_mouse(%{modals: [_ | _], window_size: ws} = app, {:click, x, y}) do
    layout = Renderer.layout_for(app)
    modal_area = Renderer.modal_area_for(app, ws)

    cond do
      StateHelpers.inside_area?(x, y, modal_area) ->
        Modals.handle_modal_click(app, x, y, modal_area, &Input.handle_key/2)

      StateHelpers.inside_area?(x, y, layout.footer) ->
        MousePanes.handle_footer_click(app, x, y, layout.footer)

      true ->
        {popped, updated} = StateHelpers.pop_modal(app)

        if is_struct(popped, ConfirmModal),
          do: %{updated | pending_commit_action: nil},
          else: updated
    end
  end

  def handle_mouse(
        %{filter_bar: %{dropdown: kind} = fb, window_size: ws, active_view: active_view} = app,
        {:scroll, dir, _x, _y, _count}
      )
      when kind in [:column, :op, :sort] do
    layout = Renderer.layout(ws, active_view)
    dd = Renderer.filter_dropdown_data(app, layout.datagrid)
    items = (dd && dd.items) || []
    max_idx = max(0, length(items) - 1)

    cond do
      dir in [:up, :scroll_up] ->
        StateHelpers.put_active_filter_bar(app, %{
          fb
          | dropdown_idx: max(0, (fb.dropdown_idx || 0) - 1)
        })

      dir in [:down, :scroll_down] ->
        StateHelpers.put_active_filter_bar(app, %{
          fb
          | dropdown_idx: min(max_idx, (fb.dropdown_idx || 0) + 1)
        })

      true ->
        app
    end
  end

  def handle_mouse(%{active_view: active_view} = app, {:scroll, dir, x, y, count}) do
    layout = Renderer.layout_for(app)

    cond do
      Map.get(layout, :ai_panel) != nil and StateHelpers.inside_area?(x, y, layout.ai_panel) ->
        MousePanes.scroll_vertical_pane(app, dir, count, fn locked_app, delta ->
          AI.scroll_ai_history(locked_app, layout.ai_panel, delta)
        end)

      StateHelpers.inside_area?(x, y, layout.sidebar) ->
        MousePanes.scroll_sidebar(app, layout.sidebar, dir)

      Map.get(layout, :graph) != nil and StateHelpers.inside_area?(x, y, layout.graph) ->
        SchemaGraph.scroll(app, layout.graph, dir)

      layout.editor.height > 0 and StateHelpers.inside_area?(x, y, layout.editor) ->
        MousePanes.scroll_vertical_pane(app, dir, count, fn locked_app, delta ->
          SQLEditor.scroll_viewport(locked_app, layout.editor, delta)
        end)

      layout.datagrid.height > 0 and StateHelpers.inside_area?(x, y, layout.datagrid) ->
        MousePanes.scroll_datagrid_or_inspector(
          app,
          layout.datagrid,
          active_view,
          dir,
          x,
          y,
          count
        )

      true ->
        app
    end
  end

  def handle_mouse(app, {:click, x, y}) do
    layout = Renderer.layout_for(app)

    cond do
      StateHelpers.inside_area?(x, y, layout.footer) ->
        MousePanes.handle_footer_click(app, x, y, layout.footer)

      Map.get(layout, :ai_panel) != nil and StateHelpers.inside_area?(x, y, layout.ai_panel) ->
        AI.handle_ai_panel_click(app, x, y, layout.ai_panel)

      StateHelpers.inside_area?(x, y, layout.sidebar) ->
        MousePanes.handle_sidebar_click(app, x, y, layout.sidebar, false)

      Map.has_key?(layout, :tabs) and layout.tabs.height > 0 and
          StateHelpers.inside_area?(x, y, layout.tabs) ->
        MousePanes.handle_tab_bar_click(app, x, y, layout.tabs)

      Map.get(layout, :graph) != nil and StateHelpers.inside_area?(x, y, layout.graph) ->
        SchemaGraph.handle_click(app, x, y, layout.graph)

      layout.editor.height > 0 and StateHelpers.inside_area?(x, y, layout.editor) ->
        MousePanes.handle_editor_click(app, x, y, layout.editor)

      layout.datagrid.height > 0 and StateHelpers.inside_area?(x, y, layout.datagrid) ->
        MousePanes.handle_datagrid_click(app, x, y, layout)

      true ->
        app
    end
  end

  def handle_mouse(app, _event), do: app

  @doc "Handles mouse clicks in live terminal mode (triggers async table load on sidebar)."
  def handle_mouse_live(%{modals: []} = state, {:click, x, y}) do
    layout = Renderer.layout(state.window_size, state.active_view)

    if StateHelpers.inside_area?(x, y, layout.sidebar) do
      MousePanes.handle_sidebar_click(state, x, y, layout.sidebar, true)
    else
      handle_mouse(state, {:click, x, y})
    end
  end

  def handle_mouse_live(state, {:click, x, y}), do: handle_mouse(state, {:click, x, y})

  @doc "Normalizes mouse event kind to lowercase string."
  def normalize_mouse_kind(kind) do
    case kind do
      %struct_mod{} -> struct_mod |> Module.split() |> List.last() |> Macro.underscore()
      other -> to_string(other) |> Macro.underscore()
    end
  end

  @doc "Returns true when mouse button is left or unspecified."
  def left_mouse_button?(button), do: button in ["left", :left, nil, ""]

  @doc "Coalesces queued mouse scroll events in the mailbox while accumulating same-direction deltas."
  def drain_scroll_events({:scroll, dir, col, row}) do
    drain_scroll_events({:scroll, dir, col, row, 1})
  end

  def drain_scroll_events({:scroll, cur_dir, _col, _row, count} = last_event) do
    receive do
      %ExRatatui.Event.Mouse{x: col, y: row, kind: kind} = msg ->
        col = col || 0
        row = row || 0
        kind_str = normalize_mouse_kind(kind)

        if kind_str in ["scroll_up", "scroll_down", "scroll_left", "scroll_right"] do
          dir =
            case kind_str do
              "scroll_up" -> :up
              "scroll_down" -> :down
              "scroll_left" -> :left
              "scroll_right" -> :right
            end

          if dir == cur_dir do
            drain_scroll_events({:scroll, dir, col, row, count + 1})
          else
            send(self(), msg)
            last_event
          end
        else
          send(self(), msg)
          last_event
        end
    after
      0 -> last_event
    end
  end

  @doc "Coalesces queued mouse drag events in the mailbox."
  def drain_drag_events(last_event) do
    receive do
      %ExRatatui.Event.Mouse{x: col, y: row, kind: kind, button: button} = msg ->
        col = col || 0
        row = row || 0

        if normalize_mouse_kind(kind) == "drag" and left_mouse_button?(button) do
          drain_drag_events({:drag, col, row})
        else
          send(self(), msg)
          last_event
        end
    after
      0 -> last_event
    end
  end

  @doc "Returns true if a scroll event changed visible UI state."
  def scroll_visual_changed?(old_state, new_state) do
    grid_changed? =
      case {old_state.datagrid_state, new_state.datagrid_state} do
        {nil, nil} ->
          false

        {%DataGrid{} = og, %DataGrid{} = ng} ->
          og.scroll_offset != ng.scroll_offset or
            og.col_offset != ng.col_offset or
            og.selected_cell != ng.selected_cell or
            og.loading_more != ng.loading_more or
            og.total_rows != ng.total_rows or
            og.mode != ng.mode

        _ ->
          true
      end

    grid_changed? or
      StateHelpers.active_tab_scroll_offset(old_state) !=
        StateHelpers.active_tab_scroll_offset(new_state) or
      old_state.selection.text_selection != new_state.selection.text_selection or
      old_state.focus != new_state.focus or
      old_state.sidebar.scroll_offset != new_state.sidebar.scroll_offset or
      old_state.sidebar.selected_id != new_state.sidebar.selected_id or
      old_state.inspector.value_scroll != new_state.inspector.value_scroll or
      old_state.inspector.summary_scroll != new_state.inspector.summary_scroll or
      old_state.ai.history_scroll != new_state.ai.history_scroll or
      old_state.filter_bar.dropdown_idx != new_state.filter_bar.dropdown_idx or
      old_state.schema_graph != new_state.schema_graph or
      old_state.status_message != new_state.status_message or
      old_state.modals != new_state.modals
  end

  @doc "Updates drag text selection when dragging past `drag_anchor`."
  def handle_drag_select(
        %{
          selection:
            %SelectionState{drag_anchor: {ax, ay} = anchor, text_selection: existing} = sel
        } =
          state,
        {:drag, x, y}
      )
      when {x, y} != {ax, ay} or not is_nil(existing) do
    state =
      if is_nil(sel.screen) and Map.get(state, :terminal, false) do
        case ExRatatui.terminal_size() do
          {tw, th} when is_integer(tw) and is_integer(th) and tw > 0 and th > 0 ->
            %{state | window_size: {tw, th}}

          _ ->
            state
        end
      else
        state
      end

    screen = sel.screen || Selection.capture_screen(state)
    bounds = sel.bounds || Selection.bounds_for_anchor(state, anchor)

    %{
      state
      | selection: %{sel | screen: screen, bounds: bounds, text_selection: {anchor, {x, y}}},
        last_grid_click: nil
    }
  end

  def handle_drag_select(state, _event), do: state

  @doc "Copies selected text on mouse release or falls through to click handling."
  def handle_drag_finish(
        %{
          selection: %SelectionState{
            text_selection: {anchor, drag_end},
            screen: %{} = screen,
            bounds: %{} = bounds
          }
        } = state,
        _x,
        _y
      ) do
    text = Selection.extract_text(screen, anchor, drag_end, bounds)

    status =
      if text != "" do
        case Strata.Clipboard.copy(text) do
          :ok ->
            preview =
              text
              |> String.replace(~r/\s+/, " ")
              |> then(fn s ->
                if String.length(s) > 34, do: String.slice(s, 0, 31) <> "...", else: s
              end)

            "📋 Copied selection: #{preview}"

          {:error, _} ->
            "📋 Copy selection failed (no clipboard tool)"
        end
      else
        state.status_message
      end

    %{state | selection: %SelectionState{}, status_message: status, last_text_click: nil}
  end

  def handle_drag_finish(%{selection: %SelectionState{drag_anchor: {_ax, _ay}}} = state, x, y) do
    now = System.monotonic_time(:millisecond)

    click_count =
      case Map.get(state, :last_text_click) do
        {{^x, ^y}, prev_count, prev_ts} when now - prev_ts <= @multi_click_ms ->
          if prev_count >= 3, do: 1, else: prev_count + 1

        _ ->
          1
      end

    base_state = %{state | selection: %SelectionState{}, last_text_click: {{x, y}, click_count, now}}

    if click_count in [2, 3] and allow_multi_click_copy?(base_state, x, y) do
      text = Selection.extract_multi_click(base_state, {x, y}, click_count)

      if text != "" do
        label = if click_count == 2, do: "word", else: "line"

        status =
          case Strata.Clipboard.copy(text) do
            :ok ->
              preview =
                text
                |> String.replace(~r/\s+/, " ")
                |> then(fn s ->
                  if String.length(s) > 34, do: String.slice(s, 0, 31) <> "...", else: s
                end)

              "📋 Copied #{label}: #{preview}"

            {:error, _} ->
              "📋 Copy #{label} failed (no clipboard tool)"
          end

        # Stamp after synchronous screen capture/clipboard copy so slow cold captures
        # do not eat into the triple-click window.
        finished_ts = System.monotonic_time(:millisecond)
        %{base_state | status_message: status, last_text_click: {{x, y}, click_count, finished_ts}}
      else
        handle_mouse_live(base_state, {:click, x, y})
      end
    else
      handle_mouse_live(base_state, {:click, x, y})
    end
  end

  def handle_drag_finish(state, _x, _y) do
    %{state | selection: %SelectionState{}}
  end

  defp allow_multi_click_copy?(%{modals: [_ | _]}, _x, _y), do: false

  defp allow_multi_click_copy?(app, x, y) do
    layout = Renderer.layout_for(app)
    areas = Renderer.datagrid_areas(layout.datagrid, app)
    insp_areas = Renderer.inspector_areas(areas.inspector_area)
    filter_dd = Renderer.filter_dropdown_data(app, layout.datagrid)
    ai_area = Map.get(layout, :ai_panel)

    ai_hist_area =
      if ai_area != nil and get_in(app, [:ai, :panel_open]) == true do
        AIChatPanel.areas(ai_area, input_text: get_in(app, [:ai, :input_text]) || "").history_area
      else
        nil
      end

    editor_comp =
      if layout.editor.height > 0,
        do: Renderer.editor_completion_rect(app, layout.editor),
        else: nil

    editor_btns =
      if layout.editor.height > 0,
        do: Renderer.editor_bottom_buttons(app, layout.editor),
        else: %{run_rect: nil, ai_rect: nil}

    blocked_overlay? =
      (filter_dd != nil and StateHelpers.inside_area?(x, y, filter_dd.rect)) or
        (editor_comp != nil and StateHelpers.inside_area?(x, y, editor_comp)) or
        (editor_btns.run_rect != nil and StateHelpers.inside_area?(x, y, editor_btns.run_rect)) or
        (editor_btns.ai_rect != nil and StateHelpers.inside_area?(x, y, editor_btns.ai_rect))

    cond do
      blocked_overlay? -> false
      insp_areas != nil and inside_inner?(x, y, insp_areas.value_area) -> true
      inside_inner?(x, y, ai_hist_area) -> true
      inside_inner?(x, y, layout.editor) -> true
      true -> false
    end
  end

  defp inside_inner?(x, y, %{x: rx, y: ry, width: rw, height: rh}) when rw >= 3 and rh >= 3 do
    x > rx and x < rx + rw - 1 and y > ry and y < ry + rh - 1
  end

  defp inside_inner?(_x, _y, _rect), do: false

  @doc """
  Checks if a left-button mouse down at `{x, y}` hits any visible scrollbar
  (thumb drag, track jump, or begin/end arrow nudge).
  """
  @spec try_scrollbar_down(map(), integer(), integer()) ::
          {:drag, map()} | {:jump, map()} | :none
  def try_scrollbar_down(%{modals: [_ | _]}, _x, _y), do: :none

  def try_scrollbar_down(app, x, y) do
    app = cancel_scrollbar_hold(app)

    case scrollbar_hit(app, x, y) do
      nil ->
        :none

      %{hit: {:thumb, grab_offset, track_len}} = meta ->
        drag = %{
          target: meta.target,
          axis: meta.axis,
          rect: meta.rect,
          max_scroll: meta.max_scroll,
          track_len: track_len,
          grab_offset: grab_offset,
          arrows?: meta.arrows?
        }

        {:drag, %{app | scrollbar_drag: drag, selection: %SelectionState{}, quit_armed?: false}}

      %{hit: {:track, target_pos, _track_len}} = meta ->
        updated =
          app
          |> apply_scrollbar_pos(meta.target, target_pos, meta.max_scroll)
          |> Map.merge(%{selection: %SelectionState{}, quit_armed?: false})

        {:jump, updated}

      %{hit: {:arrow, delta}} = meta ->
        updated =
          app
          |> apply_scrollbar_pos(meta.target, meta.pos + delta, meta.max_scroll)
          |> Map.merge(%{selection: %SelectionState{}, quit_armed?: false})
          |> maybe_arm_scrollbar_hold(meta.target, delta, meta.max_scroll)

        {:jump, updated}
    end
  end

  @doc "Cancels any active scrollbar arrow press-and-hold auto-repeat timer."
  @spec cancel_scrollbar_hold(map()) :: map()
  def cancel_scrollbar_hold(%{scrollbar_hold: %{timer: timer}} = state) do
    if is_reference(timer), do: Process.cancel_timer(timer)
    %{state | scrollbar_hold: nil}
  end

  def cancel_scrollbar_hold(state), do: state

  @doc "Advances an active scrollbar arrow press-and-hold repeat tick matching `ref`."
  @spec step_scrollbar_hold(map(), reference()) :: {map(), boolean()}
  def step_scrollbar_hold(%{modals: [_ | _]} = state, _ref) do
    {cancel_scrollbar_hold(state), false}
  end

  def step_scrollbar_hold(%{scrollbar_hold: %{ref: ref} = hold} = state, ref) do
    curr_pos = current_scrollbar_pos(state, hold.target, hold.max_scroll)
    next_state = apply_scrollbar_pos(state, hold.target, curr_pos + hold.delta, hold.max_scroll)

    if next_state == state do
      {%{state | scrollbar_hold: nil}, false}
    else
      new_pos = current_scrollbar_pos(next_state, hold.target, hold.max_scroll)
      more? = (hold.delta < 0 and new_pos > 0) or (hold.delta > 0 and new_pos < hold.max_scroll)

      final_state =
        if more? do
          timer =
            Process.send_after(self(), {:scrollbar_hold_tick, ref}, @scrollbar_hold_repeat_ms)

          %{next_state | scrollbar_hold: %{hold | timer: timer}}
        else
          %{next_state | scrollbar_hold: nil}
        end

      {final_state, true}
    end
  end

  def step_scrollbar_hold(state, _stale_ref), do: {state, false}

  defp maybe_arm_scrollbar_hold(state, target, delta, max_scroll) do
    pos = current_scrollbar_pos(state, target, max_scroll)
    more? = (delta < 0 and pos > 0) or (delta > 0 and pos < max_scroll)

    if more? do
      ref = make_ref()
      timer = Process.send_after(self(), {:scrollbar_hold_tick, ref}, @scrollbar_hold_initial_ms)

      %{
        state
        | scrollbar_hold: %{
            ref: ref,
            target: target,
            delta: delta,
            max_scroll: max_scroll,
            timer: timer
          }
      }
    else
      state
    end
  end

  defp current_scrollbar_pos(state, target, max_scroll) do
    raw =
      case target do
        :sidebar -> Map.get(state.sidebar, :scroll_offset) || 0
        :schema_graph_v -> Map.get(state.schema_graph, :scroll_y) || 0
        :ai_history -> Map.get(state.ai, :history_scroll) || 0
        :editor -> StateHelpers.active_tab_scroll_offset(state) || 0
        :inspector_value -> Map.get(state.inspector, :value_scroll) || 0
        :inspector_summary -> Map.get(state.inspector, :summary_scroll) || 0
        :grid_v -> (state.datagrid_state && state.datagrid_state.scroll_offset) || 0
        :grid_h -> (state.datagrid_state && state.datagrid_state.col_offset) || 0
      end

    raw |> max(0) |> min(max_scroll)
  end

  @doc """
  Updates the pane scroll offset while dragging an active scrollbar thumb.
  """
  @spec handle_scrollbar_drag(map(), integer(), integer()) :: map()
  def handle_scrollbar_drag(%{scrollbar_drag: nil} = state, _x, _y), do: state

  def handle_scrollbar_drag(%{scrollbar_drag: drag} = state, x, y) do
    {coord, start, size} =
      case drag.axis do
        :vertical -> {y, drag.rect.y, drag.rect.height}
        :horizontal -> {x, drag.rect.x, drag.rect.width}
      end

    effective_arrows? = drag.arrows? and size >= 3
    track_origin = if effective_arrows?, do: start + 1, else: start
    thumb_start = coord - track_origin - drag.grab_offset

    pos =
      ScrollbarMath.pos_for_thumb(drag.track_len, drag.max_scroll, thumb_start,
        arrows?: effective_arrows?
      )

    apply_scrollbar_pos(state, drag.target, pos, drag.max_scroll)
  end

  defp scrollbar_hit(app, x, y) do
    layout = Renderer.layout_for(app)
    areas = Renderer.datagrid_areas(layout.datagrid, app)

    hit_meta(x, y, sidebar_scrollbar_meta(app, layout, x, y)) ||
      hit_meta(x, y, schema_graph_scrollbar_meta(app, layout, x, y)) ||
      hit_meta(x, y, ai_scrollbar_meta(app, layout, x, y)) ||
      hit_meta(x, y, editor_scrollbar_meta(app, layout, x, y)) ||
      hit_inspector_scrollbar(app, areas, x, y) ||
      hit_meta(x, y, grid_v_scrollbar_meta(app, areas, x, y)) ||
      hit_meta(x, y, grid_h_scrollbar_meta(app, areas, x, y))
  end

  defp hit_meta(_x, _y, nil), do: nil

  defp hit_meta(x, y, meta) do
    hit =
      case meta.axis do
        :vertical ->
          ScrollbarMath.hit_vertical(x, y, meta.rect, meta.max_scroll, meta.pos,
            arrows?: meta.arrows?
          )

        :horizontal ->
          ScrollbarMath.hit_horizontal(x, y, meta.rect, meta.max_scroll, meta.pos,
            arrows?: meta.arrows?
          )
      end

    if hit != :none, do: Map.put(meta, :hit, hit), else: nil
  end

  defp on_vertical_edge?(x, y, %{x: rx, y: ry, width: rw, height: rh}) do
    rw > 0 and rh > 0 and x == rx + rw - 1 and y >= ry and y < ry + rh
  end

  defp on_vertical_edge?(_x, _y, _rect), do: false

  defp on_horizontal_edge?(x, y, %{x: rx, y: ry, width: rw, height: rh}) do
    rw > 0 and rh > 0 and y == ry + rh - 1 and x >= rx and x < rx + rw
  end

  defp on_horizontal_edge?(_x, _y, _rect), do: false

  defp sidebar_scrollbar_meta(app, layout, x, y) do
    sb_area = Map.get(layout, :sidebar)

    if sb_area != nil and on_vertical_edge?(x, y, sb_area) do
      vp = SidebarRenderer.render_viewport(app, sb_area)

      if vp.max_offset > 0 do
        %{
          target: :sidebar,
          axis: :vertical,
          rect: sb_area,
          max_scroll: vp.max_offset,
          pos: vp.clamped_offset,
          arrows?: true
        }
      end
    end
  end

  defp schema_graph_scrollbar_meta(app, layout, x, y) do
    graph_area = Map.get(layout, :graph)

    if app.active_view == :graph_view and graph_area != nil and
         on_vertical_edge?(x, y, graph_area) do
      {sy, max_sy} = SchemaGraphRenderer.scroll_bounds(app, graph_area)

      if max_sy > 0 do
        %{
          target: :schema_graph_v,
          axis: :vertical,
          rect: graph_area,
          max_scroll: max_sy,
          pos: sy,
          arrows?: true
        }
      end
    end
  end

  defp ai_scrollbar_meta(app, layout, x, y) do
    ai_area = Map.get(layout, :ai_panel)

    if ai_area != nil and get_in(app, [:ai, :panel_open]) == true and
         on_vertical_edge?(x, y, ai_area) do
      %{history_area: hist_area} =
        AIChatPanel.areas(ai_area, input_text: get_in(app, [:ai, :input_text]) || "")

      if on_vertical_edge?(x, y, hist_area) do
        tab = StateHelpers.active_tab(app)
        data = AIChatPanel.history_data(app, tab, hist_area)

        if data.max_scroll > 0 do
          %{
            target: :ai_history,
            axis: :vertical,
            rect: hist_area,
            max_scroll: data.max_scroll,
            pos: data.scroll_top,
            arrows?: true
          }
        end
      end
    end
  end

  defp editor_scrollbar_meta(app, layout, x, y) do
    ed_area = layout.editor

    if on_vertical_edge?(x, y, ed_area) do
      tab = StateHelpers.active_tab(app)

      if tab do
        {scroll_top, max_top} = SQLEditor.scroll_bounds(tab, ed_area)

        if max_top > 0 do
          %{
            target: :editor,
            axis: :vertical,
            rect: ed_area,
            max_scroll: max_top,
            pos: scroll_top,
            arrows?: true
          }
        end
      end
    end
  end

  defp hit_inspector_scrollbar(app, %{inspector_area: i_area}, x, y) when not is_nil(i_area) do
    if on_vertical_edge?(x, y, i_area) do
      grid = app.datagrid_state || DataGrid.new()
      data = Renderer.inspector_data(app, grid, i_area)

      val_hit =
        if data.max_value_scroll > 0 and on_vertical_edge?(x, y, data.areas.value_area) do
          v_pos = min(get_in(app, [:inspector, :value_scroll]) || 0, data.max_value_scroll)

          hit_meta(x, y, %{
            target: :inspector_value,
            axis: :vertical,
            rect: data.areas.value_area,
            max_scroll: data.max_value_scroll,
            pos: v_pos,
            arrows?: true
          })
        end

      val_hit ||
        if data.areas.summary_area != nil and data.max_summary_scroll > 0 and
             on_vertical_edge?(x, y, data.areas.summary_area) do
          s_pos = min(get_in(app, [:inspector, :summary_scroll]) || 0, data.max_summary_scroll)

          hit_meta(x, y, %{
            target: :inspector_summary,
            axis: :vertical,
            rect: data.areas.summary_area,
            max_scroll: data.max_summary_scroll,
            pos: s_pos,
            arrows?: true
          })
        end
    end
  end

  defp hit_inspector_scrollbar(_app, _areas, _x, _y), do: nil

  defp grid_v_scrollbar_meta(app, %{grid_area: g_area}, x, y) when not is_nil(g_area) do
    if on_vertical_edge?(x, y, g_area) do
      grid = app.datagrid_state || DataGrid.new()
      {vh, _max_w} = DataGrid.viewport_dims(g_area)
      total = DataGrid.effective_row_count(grid)
      max_top = max(0, total - vh)

      if max_top > 0 do
        %{
          target: :grid_v,
          axis: :vertical,
          rect: g_area,
          max_scroll: max_top,
          pos: min(grid.scroll_offset || 0, max_top),
          arrows?: true
        }
      end
    end
  end

  defp grid_v_scrollbar_meta(_app, _areas, _x, _y), do: nil

  defp grid_h_scrollbar_meta(app, %{grid_area: g_area}, x, y) when not is_nil(g_area) do
    if on_horizontal_edge?(x, y, g_area) do
      grid = app.datagrid_state || DataGrid.new()
      {_vh, max_w} = DataGrid.viewport_dims(g_area)
      a_w = DataGrid.static_widths(grid)
      max_off = DataGrid.max_col_offset(a_w, max_w)

      if max_off > 0 do
        %{
          target: :grid_h,
          axis: :horizontal,
          rect: g_area,
          max_scroll: max_off,
          pos: min(grid.col_offset || 0, max_off),
          arrows?: true
        }
      end
    end
  end

  defp grid_h_scrollbar_meta(_app, _areas, _x, _y), do: nil

  defp apply_scrollbar_pos(state, target, raw_pos, max_scroll) do
    pos = raw_pos |> max(0) |> min(max_scroll)

    case target do
      :sidebar ->
        if (state.sidebar.scroll_offset || 0) == pos,
          do: state,
          else: %{state | sidebar: %{state.sidebar | scroll_offset: pos}}

      :schema_graph_v ->
        if (state.schema_graph.scroll_y || 0) == pos,
          do: state,
          else: %{state | schema_graph: %{state.schema_graph | scroll_y: pos}}

      :ai_history ->
        if state.ai.history_scroll == pos,
          do: state,
          else: %{state | ai: %{state.ai | history_scroll: pos}}

      :editor ->
        case StateHelpers.active_tab(state) do
          nil ->
            state

          tab ->
            if Map.get(tab, :scroll_offset) == pos do
              state
            else
              StateHelpers.update_tab_by_id(state, tab.id, &Map.put(&1, :scroll_offset, pos))
            end
        end

      :inspector_value ->
        if state.inspector.value_scroll == pos,
          do: state,
          else: StateHelpers.put_active_inspector(state, %{state.inspector | value_scroll: pos})

      :inspector_summary ->
        if state.inspector.summary_scroll == pos,
          do: state,
          else: StateHelpers.put_active_inspector(state, %{state.inspector | summary_scroll: pos})

      :grid_v ->
        grid = state.datagrid_state || DataGrid.new()
        prev_pos = grid.scroll_offset || 0
        layout = Renderer.layout_for(state)
        %{grid_area: g_area} = Renderer.datagrid_areas(layout.datagrid, state)

        {next_grid, vh} =
          if g_area != nil do
            {vh, _mw} = DataGrid.viewport_dims(g_area)
            row_count = DataGrid.effective_row_count(grid)
            max_row = max(0, row_count - 1)
            {r, c} = grid.selected_cell || {0, 0}

            new_r =
              cond do
                row_count == 0 -> 0
                r < pos -> min(max_row, pos)
                r >= pos + vh -> min(max_row, pos + vh - 1)
                true -> min(max_row, r)
              end

            {%{grid | scroll_offset: pos, selected_cell: {new_r, c}}, vh}
          else
            {%{grid | scroll_offset: pos}, nil}
          end

        if next_grid == grid do
          state
        else
          updated = StateHelpers.put_active_grid(state, next_grid)

          if vh != nil and pos >= prev_pos and state.active_view in [:table_view, :query_view] do
            Strata.UI.Handlers.Grid.maybe_load_more(updated, vh)
          else
            updated
          end
        end

      :grid_h ->
        grid = state.datagrid_state || DataGrid.new()
        layout = Renderer.layout_for(state)
        %{grid_area: g_area} = Renderer.datagrid_areas(layout.datagrid, state)

        next_grid =
          if g_area != nil do
            {_vh, max_w} = DataGrid.viewport_dims(g_area)
            all_w = DataGrid.static_widths(grid)
            vis_count = max(1, length(DataGrid.column_widths_from_all_w(all_w, max_w, pos)))
            max_col = max(0, length(grid.columns) - 1)
            {r, c} = grid.selected_cell || {0, 0}
            new_c = c |> max(pos) |> min(min(max_col, pos + vis_count - 1))
            %{grid | col_offset: pos, selected_cell: {r, new_c}}
          else
            %{grid | col_offset: pos}
          end

        if next_grid == grid, do: state, else: StateHelpers.put_active_grid(state, next_grid)
    end
  end

  @doc "Determines mouse cursor shape (`:grab`, `:grabbing`, `:pointer`, `:text`, `:default`) for `{x, y}`."
  def pointer_for_position(%{scrollbar_drag: drag}, _x, _y) when not is_nil(drag), do: :grabbing

  def pointer_for_position(%{modals: [_ | _]} = app, x, y) do
    modal_area = Renderer.modal_area_for(app, app.window_size)
    if StateHelpers.inside_area?(x, y, modal_area), do: :pointer, else: :default
  end

  def pointer_for_position(app, x, y) do
    case scrollbar_hit(app, x, y) do
      %{hit: {:thumb, _, _}} -> :grab
      %{hit: _} -> :pointer
      nil -> pointer_for_pane(app, x, y)
    end
  end

  defp pointer_for_pane(app, x, y) do
    layout = Renderer.layout_for(app)
    areas = Renderer.datagrid_areas(layout.datagrid, app)
    dd = Renderer.filter_dropdown_data(app, layout.datagrid)

    cond do
      StateHelpers.inside_area?(x, y, layout.footer) ->
        :pointer

      Map.has_key?(layout, :tabs) and StateHelpers.inside_area?(x, y, layout.tabs) ->
        :pointer

      dd != nil and StateHelpers.inside_area?(x, y, dd.rect) ->
        :pointer

      Map.get(layout, :ai_panel) != nil and StateHelpers.inside_area?(x, y, layout.ai_panel) ->
        %{input_area: inp_area} =
          AIChatPanel.areas(layout.ai_panel, input_text: app.ai.input_text)

        if inp_area != nil and StateHelpers.inside_area?(x, y, inp_area),
          do: :text,
          else: :pointer

      app.active_view == :query_view and StateHelpers.inside_area?(x, y, layout.editor) ->
        %{run_rect: run_rect, ai_rect: ai_rect} =
          Renderer.editor_bottom_buttons(app, layout.editor)

        if (run_rect != nil and StateHelpers.inside_area?(x, y, run_rect)) or
             (ai_rect != nil and StateHelpers.inside_area?(x, y, ai_rect)),
           do: :pointer,
           else: :text

      areas.filter_area != nil and StateHelpers.inside_area?(x, y, areas.filter_area) ->
        rects = Renderer.filter_bar_rects(areas.filter_area, app)
        if StateHelpers.inside_area?(x, y, rects.val_rect), do: :text, else: :pointer

      StateHelpers.inside_area?(x, y, areas.grid_area) and y == areas.grid_area.y + 1 ->
        :pointer

      true ->
        :default
    end
  end
end
