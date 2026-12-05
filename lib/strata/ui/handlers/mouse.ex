defmodule Strata.UI.Handlers.Mouse do
  @moduledoc """
  Mouse click, scroll wheel, hover pointer, and drag text-selection dispatch
  extracted cleanly from `Strata.UI.Handlers.Input`.
  Pane-specific scroll and click helpers live in `Strata.UI.Handlers.MousePanes`.
  """

  alias Strata.UI.Components.{
    ActionsModal,
    AIChatPanel,
    ConfirmModal,
    DataGrid,
    FanoutPickerModal,
    QueryHistoryModal,
    SQLEditor,
    SQLTabPickerModal
  }

  alias Strata.UI.Handlers.{AI, Input, Modals, MousePanes}
  alias Strata.UI.{Renderer, Selection, StateHelpers}

  @doc "Handles mouse click and scroll wheel events."
  def handle_mouse(%{modals: [%ActionsModal{} = am | rest]} = app, {:scroll, dir, _x, _y}) do
    max_idx = max(0, length(am.items) - 1)

    next =
      if dir in [:up, :scroll_up],
        do: max(0, am.selected_index - 1),
        else: min(max_idx, am.selected_index + 1)

    %{app | modals: [%{am | selected_index: next} | rest]}
  end

  def handle_mouse(
        %{modals: [%SQLTabPickerModal{} = picker | rest]} = app,
        {:scroll, dir, _x, _y}
      ) do
    items = SQLTabPickerModal.visible_items(picker)
    max_idx = max(0, length(items) - 1)

    next =
      if dir in [:up, :scroll_up],
        do: max(0, picker.selected_index - 1),
        else: min(max_idx, picker.selected_index + 1)

    %{app | modals: [%{picker | selected_index: next} | rest]}
  end

  def handle_mouse(%{modals: [%QueryHistoryModal{} = hist | rest]} = app, {:scroll, dir, _x, _y}) do
    items = QueryHistoryModal.visible_items(hist)
    max_idx = max(0, length(items) - 1)

    next =
      if dir in [:up, :scroll_up],
        do: max(0, hist.selected_index - 1),
        else: min(max_idx, hist.selected_index + 1)

    %{app | modals: [%{hist | selected_index: next} | rest]}
  end

  def handle_mouse(
        %{modals: [%FanoutPickerModal{} = fanout | rest]} = app,
        {:scroll, dir, _x, _y}
      ) do
    max_idx = max(0, length(fanout.profiles) - 1)

    next =
      if dir in [:up, :scroll_up],
        do: max(0, fanout.selected_index - 1),
        else: min(max_idx, fanout.selected_index + 1)

    %{app | modals: [%{fanout | selected_index: next} | rest]}
  end

  def handle_mouse(
        %{modals: [_ | _], modal_dropdown: %{} = dd, window_size: ws} = app,
        {:scroll, dir, _x, _y}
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

  def handle_mouse(%{modals: [_ | _]} = app, {:scroll, _dir, _x, _y}), do: app

  def handle_mouse(%{modals: [_ | _], window_size: ws} = app, {:click, x, y}) do
    modal_area = Renderer.modal_area_for(app, ws)

    if StateHelpers.inside_area?(x, y, modal_area) do
      Modals.handle_modal_click(app, x, y, modal_area, &Input.handle_key/2)
    else
      {popped, updated} = StateHelpers.pop_modal(app)

      if is_struct(popped, ConfirmModal),
        do: %{updated | pending_commit_action: nil},
        else: updated
    end
  end

  def handle_mouse(
        %{filter_dropdown: kind, window_size: ws, active_view: active_view} = app,
        {:scroll, dir, _x, _y}
      )
      when kind in [:column, :op, :sort] do
    layout = Renderer.layout(ws, active_view)
    dd = Renderer.filter_dropdown_data(app, layout.datagrid)
    items = (dd && dd.items) || []
    max_idx = max(0, length(items) - 1)

    cond do
      dir in [:up, :scroll_up] ->
        %{app | filter_dropdown_idx: max(0, (app.filter_dropdown_idx || 0) - 1)}

      dir in [:down, :scroll_down] ->
        %{app | filter_dropdown_idx: min(max_idx, (app.filter_dropdown_idx || 0) + 1)}

      true ->
        app
    end
  end

  def handle_mouse(%{active_view: active_view} = app, {:scroll, dir, x, y}) do
    layout = Renderer.layout_for(app)

    cond do
      Map.get(layout, :ai_panel) != nil and StateHelpers.inside_area?(x, y, layout.ai_panel) ->
        if dir in [:up, :scroll_up, :down, :scroll_down] do
          {allow?, new_lock} = MousePanes.evaluate_scroll_lock(app.scroll_lock, :vertical)
          app = %{app | scroll_lock: new_lock}

          if allow? do
            delta = if dir in [:up, :scroll_up], do: -3, else: 3
            AI.scroll_ai_history(app, layout.ai_panel, delta)
          else
            app
          end
        else
          app
        end

      StateHelpers.inside_area?(x, y, layout.sidebar) ->
        MousePanes.scroll_sidebar(app, layout.sidebar, dir)

      layout.editor.height > 0 and StateHelpers.inside_area?(x, y, layout.editor) ->
        if dir in [:up, :scroll_up, :down, :scroll_down] do
          {allow?, new_lock} = MousePanes.evaluate_scroll_lock(app.scroll_lock, :vertical)
          app = %{app | scroll_lock: new_lock}

          if allow? do
            delta = if dir in [:up, :scroll_up], do: -3, else: 3
            SQLEditor.scroll_viewport(app, layout.editor, delta)
          else
            app
          end
        else
          app
        end

      layout.datagrid.height > 0 and StateHelpers.inside_area?(x, y, layout.datagrid) ->
        MousePanes.scroll_datagrid_or_inspector(app, layout.datagrid, active_view, dir, x, y)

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

  @doc "Coalesces queued mouse scroll events in the mailbox."
  def drain_scroll_events(last_event) do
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

          drain_scroll_events({:scroll, dir, col, row})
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
      old_state.text_selection != new_state.text_selection or
      old_state.focus != new_state.focus or
      old_state.sidebar_scroll_offset != new_state.sidebar_scroll_offset or
      old_state.selected_tree_node_id != new_state.selected_tree_node_id or
      old_state.inspector_value_scroll != new_state.inspector_value_scroll or
      old_state.inspector_summary_scroll != new_state.inspector_summary_scroll or
      old_state.ai_history_scroll != new_state.ai_history_scroll or
      old_state.filter_dropdown_idx != new_state.filter_dropdown_idx or
      old_state.status_message != new_state.status_message or
      old_state.modals != new_state.modals
  end

  @doc "Updates drag text selection when dragging past `drag_anchor`."
  def handle_drag_select(
        %{drag_anchor: {ax, ay} = anchor, text_selection: existing} = state,
        {:drag, x, y}
      )
      when {x, y} != {ax, ay} or not is_nil(existing) do
    state =
      if is_nil(state.selection_screen) and Map.get(state, :terminal, false) do
        case ExRatatui.terminal_size() do
          {tw, th} when is_integer(tw) and is_integer(th) and tw > 0 and th > 0 ->
            %{state | window_size: {tw, th}}

          _ ->
            state
        end
      else
        state
      end

    screen = state.selection_screen || Selection.capture_screen(state)
    bounds = state.selection_bounds || Selection.bounds_for_anchor(state, anchor)

    %{
      state
      | selection_screen: screen,
        selection_bounds: bounds,
        text_selection: {anchor, {x, y}},
        last_grid_click: nil
    }
  end

  def handle_drag_select(state, _event), do: state

  @doc "Copies selected text on mouse release or falls through to click handling."
  def handle_drag_finish(
        %{
          text_selection: {anchor, drag_end},
          selection_screen: %{} = screen,
          selection_bounds: %{} = bounds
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

    %{
      state
      | drag_anchor: nil,
        text_selection: nil,
        selection_screen: nil,
        selection_bounds: nil,
        status_message: status
    }
  end

  def handle_drag_finish(%{drag_anchor: {_ax, _ay}} = state, x, y) do
    %{state | drag_anchor: nil, text_selection: nil, selection_screen: nil, selection_bounds: nil}
    |> handle_mouse_live({:click, x, y})
  end

  def handle_drag_finish(state, _x, _y) do
    %{state | drag_anchor: nil, text_selection: nil, selection_screen: nil, selection_bounds: nil}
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
          AIChatPanel.areas(layout.ai_panel, input_text: app.ai_input_text)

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
