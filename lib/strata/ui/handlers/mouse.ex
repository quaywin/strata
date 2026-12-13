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
  alias Strata.UI.{Modal, Renderer, Selection, StateHelpers}
  alias Strata.UI.State.SelectionState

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

    %{state | selection: %SelectionState{}, status_message: status}
  end

  def handle_drag_finish(%{selection: %SelectionState{drag_anchor: {_ax, _ay}}} = state, x, y) do
    %{state | selection: %SelectionState{}}
    |> handle_mouse_live({:click, x, y})
  end

  def handle_drag_finish(state, _x, _y) do
    %{state | selection: %SelectionState{}}
  end

  @doc "Determines mouse cursor shape (`:pointer`, `:text`, `:default`) for `{x, y}`."
  def pointer_for_position(%{modals: [_ | _]} = app, x, y) do
    modal_area = Renderer.modal_area_for(app, app.window_size)
    if StateHelpers.inside_area?(x, y, modal_area), do: :pointer, else: :default
  end

  def pointer_for_position(app, x, y) do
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
