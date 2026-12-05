defmodule Strata.UI.Handlers.Input do
  @moduledoc """
  Unified keyboard, paste, mouse click/scroll, hover pointer, and drag-selection
  dispatchers for `Strata.UI.App`.
  """

  alias Strata.UI.Components.{
    AIChatPanel,
    DataGrid,
    Sidebar,
    SQLEditor
  }

  alias Strata.UI.Handlers.{AI, FilterBar, Grid, Inspector, Modals, Mouse, Tabs}

  alias Strata.UI.{Renderer, StateHelpers}

  @non_text_key_codes MapSet.new([
                        "caps_lock",
                        "scroll_lock",
                        "num_lock",
                        "print_screen",
                        "pause",
                        "menu",
                        "keypad_begin",
                        "null",
                        "insert",
                        "unknown",
                        "CapsLock",
                        "ScrollLock",
                        "NumLock",
                        "PrintScreen",
                        "Pause",
                        "Menu",
                        "KeypadBegin",
                        "Null",
                        "Insert",
                        "Unknown"
                      ])

  @doc "Maps an `ExRatatui.Event.Key` code & modifiers into Strata's canonical key format."
  def map_ex_ratatui_key(code, modifiers) do
    modifiers = modifiers || []
    ctrl? = "control" in modifiers or "Ctrl" in modifiers or "ctrl" in modifiers

    super? =
      "super" in modifiers or "meta" in modifiers or "Super" in modifiers or "Meta" in modifiers

    alt? = "alt" in modifiers or "Alt" in modifiers
    shift? = "shift" in modifiers or "Shift" in modifiers

    cond do
      ctrl? and code in ["enter", "Enter"] ->
        {:ctrl, "enter"}

      shift? and code in ["enter", "Enter"] ->
        :shift_enter

      alt? and code in ["enter", "Enter"] ->
        :alt_enter

      ctrl? and code in ["left", "Left"] ->
        {:ctrl, :left}

      ctrl? and code in ["right", "Right"] ->
        {:ctrl, :right}

      ctrl? and code in [" ", "space", "Space"] ->
        {:ctrl, "space"}

      (ctrl? or super?) and shift? and is_binary(code) and String.downcase(code) == "z" ->
        {:ctrl_shift, "z"}

      (ctrl? or super?) and is_binary(code) and String.length(code) == 1 ->
        {:ctrl, String.downcase(code)}

      alt? and is_binary(code) and String.length(code) == 1 ->
        {:alt, String.downcase(code)}

      code in ["back_tab", "BackTab"] or (shift? and code in ["tab", "Tab"]) ->
        :shift_tab

      code in ["up", "Up"] ->
        :up

      code in ["down", "Down"] ->
        :down

      code in ["left", "Left"] ->
        :left

      code in ["right", "Right"] ->
        :right

      code in ["tab", "Tab"] ->
        :tab

      code in ["enter", "Enter"] ->
        :enter

      code in ["esc", "escape", "Esc", "Escape"] ->
        :esc

      code in ["backspace", "Backspace", "\x7f", "\b"] ->
        :backspace

      code in ["delete", "Delete"] ->
        :delete

      code in ["home", "Home"] ->
        :home

      code in ["end", "End"] ->
        :end

      code in ["page_up", "PageUp", "pageup"] ->
        :page_up

      code in ["page_down", "PageDown", "pagedown"] ->
        :page_down

      code in ["f1", "F1"] ->
        :f1

      code in ["f2", "F2"] ->
        :f2

      code in ["f3", "F3"] ->
        :f3

      code in ["f4", "F4"] ->
        :f4

      code in ["f5", "F5"] ->
        :f5

      code in ["f6", "F6"] ->
        :f6

      is_binary(code) and code != "" and not MapSet.member?(@non_text_key_codes, code) and
          (String.length(code) == 1 or (not ctrl? and not super? and String.printable?(code))) ->
        code

      true ->
        :unknown
    end
  end

  @doc "Dispatches keyboard events to the active focus pane or modal handler."
  def handle_key(%{datagrid_state: %DataGrid{editing_cell: {_r, _c}}} = app, key) do
    Grid.handle_inline_edit_key(app, key, &paste_text/2)
  end

  def handle_key(%{filter_bar_open: true, filter_bar_focused: true} = app, key) do
    FilterBar.handle_filter_bar_key(app, key, filter_callbacks())
  end

  def handle_key(app, {:ctrl, "v"}) do
    case Strata.Clipboard.paste() do
      {:ok, ""} -> %{app | status_message: "📋 Clipboard is empty"}
      {:ok, text} -> paste_text(app, text)
      {:error, _} -> %{app | status_message: "📋 Paste failed (no OS clipboard tool)"}
    end
  end

  def handle_key(%{modals: [top | rest], modal_dropdown: %{} = dd} = app, key) do
    Modals.handle_modal_dropdown_key(app, top, rest, dd, key)
  end

  def handle_key(%{modals: [top | rest]} = app, key) do
    Modals.handle_top_modal_key(app, top, rest, key)
  end

  def handle_key(app, {:ctrl, "enter"}), do: Grid.run_or_refresh_active(app)
  def handle_key(app, {:ctrl, "r"}), do: Grid.run_or_refresh_active(app)
  def handle_key(app, {:ctrl, "x"}), do: Grid.cancel_active_query(app)
  def handle_key(app, {:ctrl, "h"}), do: Modals.open_query_history_modal(app)
  def handle_key(app, {:ctrl, "y"}), do: Grid.explain_active_sql(app)
  def handle_key(%{focus: :editor} = app, {:ctrl, "b"}), do: Modals.open_save_bookmark_modal(app)
  def handle_key(app, {:ctrl, "t"}), do: Tabs.request_new_sql_tab(app)
  def handle_key(app, {:ctrl, "p"}), do: Modals.open_actions_modal(app)

  def handle_key(%{active_view: :table_view} = app, {:ctrl, "g"}),
    do: Tabs.open_table_in_sql_editor(app, &FilterBar.collapse_transient_filter_bar/1)

  def handle_key(app, key) when key in [{:ctrl, "o"}, :f6], do: AI.open_ai_sql_prompt(app)
  def handle_key(app, {:ctrl, "w"}), do: Tabs.close_tab(app, app.active_tab_id, [])
  def handle_key(app, {:ctrl, :left}), do: Tabs.cycle_tab(app, -1)
  def handle_key(app, {:ctrl, :right}), do: Tabs.cycle_tab(app, 1)

  def handle_key(%{focus: :editor} = app, :tab) do
    active = StateHelpers.active_tab(app)
    comp = Map.get(active || %{}, :completion, %{})

    if Map.get(comp, :active?, false) and Map.get(comp, :suggestions, []) != [] do
      SQLEditor.handle_key(app, :tab)
    else
      Tabs.cycle_focus(app, :next)
    end
  end

  def handle_key(app, :tab), do: Tabs.cycle_focus(app, :next)
  def handle_key(app, :shift_tab), do: Tabs.cycle_focus(app, :prev)
  def handle_key(app, :f1), do: Tabs.switch_view(app, :table_view)
  def handle_key(app, :f2), do: Tabs.switch_view(app, :query_view)
  def handle_key(app, :f3), do: Grid.toggle_structure_view(app)
  def handle_key(app, :f4), do: Inspector.toggle_inspector(app)

  def handle_key(%{focus: focus} = app, "?") when focus not in [:editor, :ai_panel],
    do: Modals.open_actions_modal(app)

  def handle_key(app, {:ctrl, "1"}), do: Tabs.switch_view(app, :table_view)
  def handle_key(app, {:ctrl, "2"}), do: Tabs.switch_view(app, :query_view)
  def handle_key(app, {:ctrl, "3"}), do: Tabs.set_focus(app, :datagrid)

  def handle_key(%{focus: focus} = app, "1") when focus not in [:editor, :ai_panel],
    do: Tabs.switch_view(app, :table_view)

  def handle_key(%{focus: focus} = app, "2") when focus not in [:editor, :ai_panel],
    do: Tabs.switch_view(app, :query_view)

  def handle_key(%{focus: focus} = app, "3") when focus not in [:editor, :ai_panel],
    do: Tabs.set_focus(app, :datagrid)

  def handle_key(%{focus: :sidebar} = app, key), do: Sidebar.handle_key(app, key)
  def handle_key(%{focus: :ai_panel} = app, key), do: AI.handle_ai_panel_key(app, key)

  def handle_key(%{focus: :editor} = app, key) do
    case key do
      :esc ->
        active = StateHelpers.active_tab(app)
        comp = Map.get(active || %{}, :completion, %{})

        if Map.get(comp, :active?, false) and Map.get(comp, :suggestions, []) != [] do
          SQLEditor.handle_key(app, :esc)
        else
          Tabs.set_focus(app, :datagrid)
        end

      _ ->
        mapped = if key == :shift_enter, do: :enter, else: key
        updated = SQLEditor.handle_key(app, mapped)

        if editor_mutating_key?(mapped),
          do: StateHelpers.save_workspace_async(updated),
          else: updated
    end
  end

  def handle_key(%{focus: :datagrid} = app, "W") do
    Grid.toggle_watch_mode(app)
  end

  def handle_key(%{focus: :datagrid} = app, key) do
    layout = Renderer.layout(app.window_size, app.active_view)
    %{grid_area: grid_area} = Renderer.datagrid_areas(layout.datagrid, app)
    vh = max(1, grid_area.height - 3)
    max_w = max(1, grid_area.width - 3)

    grid = app.datagrid_state || DataGrid.new()
    prev_cell = grid.selected_cell
    {app, updated_grid} = DataGrid.handle_key(app, grid, key, viewport_h: vh, max_width: max_w)

    app =
      if updated_grid.selected_cell != prev_cell do
        %{
          app
          | datagrid_state: updated_grid,
            inspector_value_scroll: 0,
            inspector_summary_scroll: 0
        }
      else
        %{app | datagrid_state: updated_grid}
      end

    if app.active_view in [:table_view, :query_view] and
         key in [:down, :page_down, :end, "j", "J"] do
      Grid.maybe_load_more(app, vh)
    else
      app
    end
  end

  def handle_key(app, _key), do: app

  @doc "Pastes text into the currently active input target."
  def paste_text(app, text) when is_binary(text) do
    cond do
      text == "" ->
        app

      match?(%DataGrid{editing_cell: {_r, _c}}, app.datagrid_state) and
          not is_nil(app.inline_input_ref) ->
        StateHelpers.clean_inline_paste(text)
        |> String.graphemes()
        |> Enum.each(&ExRatatui.text_input_handle_key(app.inline_input_ref, &1))

        app

      app.filter_bar_open and app.filter_bar_focused ->
        clean = StateHelpers.clean_inline_paste(text)

        if app.filter_bar_ref do
          clean
          |> String.graphemes()
          |> Enum.each(&ExRatatui.text_input_handle_key(app.filter_bar_ref, &1))

          %{
            app
            | filter_bar_text: ExRatatui.text_input_get_value(app.filter_bar_ref),
              filter_history_idx: nil
          }
        else
          %{app | filter_bar_text: (app.filter_bar_text || "") <> clean, filter_history_idx: nil}
        end

      app.modals != [] ->
        handle_key(app, StateHelpers.clean_inline_paste(text))

      app.focus == :ai_panel ->
        clean =
          text
          |> String.replace("\r\n", "\n")
          |> String.replace("\r", "\n")
          |> String.trim_trailing("\n")

        if AIChatPanel.long_paste?(clean) do
          seq = (app.ai_paste_seq || 0) + 1
          token = AIChatPanel.paste_pill_label(seq, clean)
          pastes = Map.put(app.ai_pastes || %{}, token, clean)

          %{app | ai_pastes: pastes, ai_paste_seq: seq}
          |> AI.insert_ai_input_text(token)
        else
          AI.insert_ai_input_text(app, clean)
        end

      app.focus == :editor ->
        SQLEditor.handle_key(app, {:paste, text})

      app.focus == :datagrid and
        match?(%DataGrid{mode: :selecting, view_mode: :data}, app.datagrid_state) and
          app.datagrid_state.columns != [] ->
        grid = app.datagrid_state
        {r, c} = grid.selected_cell
        orig_val = grid.rows |> Enum.at(r, []) |> Enum.at(c, nil)
        clean = String.replace(text, ~r/[\r\n]+$/, "")
        coerced = Strata.QueryBuilder.coerce_value(clean, orig_val)
        updated_grid = DataGrid.stage_cell_edit(grid, r, c, coerced)
        col_name = Enum.at(grid.columns, c, "Cell")

        %{
          app
          | datagrid_state: updated_grid,
            status_message:
              "📋 Pasted into #{col_name} (#{DataGrid.dirty_count(updated_grid)} pending · Ctrl+S commit)"
        }

      true ->
        app
    end
  end

  def paste_text(app, _), do: app

  defdelegate handle_mouse(app, event), to: Mouse
  defdelegate handle_mouse_live(state, event), to: Mouse
  defdelegate normalize_mouse_kind(kind), to: Mouse
  defdelegate left_mouse_button?(button), to: Mouse
  defdelegate drain_scroll_events(last_event), to: Mouse
  defdelegate drain_drag_events(last_event), to: Mouse
  defdelegate scroll_visual_changed?(old_state, new_state), to: Mouse
  defdelegate handle_drag_select(state, event), to: Mouse
  defdelegate handle_drag_finish(state, x, y), to: Mouse
  defdelegate pointer_for_position(app, x, y), to: Mouse

  @doc false
  def filter_callbacks do
    %{
      refresh_table: &Grid.refresh_active_table/2,
      paste_text: &paste_text/2,
      clear_sort: &Grid.clear_active_sort/1,
      sort_by_col: &Grid.sort_active_table_by_col/2
    }
  end

  defp editor_mutating_key?(key) when is_binary(key), do: true

  defp editor_mutating_key?(key)
       when key in [
              :enter,
              :backspace,
              :delete,
              :tab,
              {:ctrl, "k"},
              {:ctrl, "u"},
              {:ctrl, "z"},
              {:alt, "z"},
              {:ctrl_shift, "z"}
            ],
       do: true

  defp editor_mutating_key?(_), do: false
end
