defmodule Strata.UI.KeyRegistry do
  @moduledoc """
  Single Source of Truth for UI context resolution, action shortcut metadata,
  and the compact bottom menu (`Footer`).
  """

  @type shortcut_spec :: %{
          id: atom(),
          key: String.t(),
          label: String.t(),
          action: {:key, term()} | {:action, atom()} | :noop
        }

  @action_shortcuts %{
    commit_changes: "ctrl+s",
    revert_changes: "ctrl+z",
    edit_cell: "e",
    insert_row: "i",
    delete_row: "d",
    toggle_select_mode: "v",
    sort_col: "o",
    clear_sort: "-",
    toggle_structure: "s",
    open_in_sql: "ctrl+g",
    toggle_inspector: "p / ctrl+d",
    cycle_inspector_format: "m",
    jump_foreign_key: "t",
    jump_back_fk: "b",
    filter_table: "f / /",
    filter_by_cell: "ctrl+f / =",
    clear_filter: "ctrl+l",
    export_data: "ctrl+e",
    toggle_watch: "w",
    copy_cell: "c",
    copy_row: "y",
    refresh: "r",
    sidebar_add_conn: "a",
    sidebar_edit_conn: "e",
    sidebar_conn_info: "i",
    sidebar_copy_uri: "y",
    sidebar_duplicate_conn: "p",
    sidebar_delete_conn: "d",
    sidebar_refresh: "r",
    sidebar_disconnect: "u",
    sidebar_filter: "/",
    sidebar_expand_all: "o",
    sidebar_collapse_all: "c",
    open_schema_graph: "g / 3",
    switch_graph_view: "3",
    graph_open_table: "enter",
    graph_toggle_edges: "e",
    graph_filter: "/",
    graph_refresh: "r",
    run_query: "ctrl+enter / ctrl+r",
    explain_query: "ctrl+y",
    query_history: "ctrl+h",
    save_current_query: "ctrl+b",
    redo_edit: "alt+z",
    ai_sql_assistant: "ctrl+o",
    ai_reset: "ctrl+l",
    trigger_autocomplete: "ctrl+space",
    clear_editor: "alt+k",
    focus_grid: "esc",
    switch_table_view: "1",
    switch_query_view: "2",
    new_sql_tab: "ctrl+t",
    close_tab: "ctrl+w",
    next_tab: "ctrl+→",
    prev_tab: "ctrl+←",
    open_actions: "? / ctrl+p",
    quit: "ctrl+q / q×2"
  }

  @doc """
  Returns the canonical shortcut hint string for `action_id` from the registry.
  """
  @spec shortcut_label(atom(), String.t()) :: String.t()
  def shortcut_label(action_id, fallback \\ "Actions") when is_atom(action_id) do
    Map.get(@action_shortcuts, action_id, fallback)
  end

  @doc """
  Determines the active UI context atom for the given App state.
  """
  @spec determine_context(map()) :: atom()
  def determine_context(%{modals: [_ | _]}), do: :modal
  def determine_context(%{filter_bar: %{open: true, focused: true}}), do: :filter_bar
  def determine_context(%{focus: :sidebar, sidebar: %{filter_active: true}}), do: :sidebar_filter
  def determine_context(%{focus: :sidebar}), do: :sidebar
  def determine_context(%{focus: :graph, schema_graph: %{filter_active: true}}), do: :graph_filter
  def determine_context(%{focus: :graph}), do: :graph
  def determine_context(%{focus: :editor}), do: :editor
  def determine_context(%{focus: :ai_panel, ai: %{panel_focus: :history}}), do: :ai_panel_history
  def determine_context(%{focus: :ai_panel}), do: :ai_panel_input

  def determine_context(%{focus: :datagrid, datagrid_state: %{editing_cell: {_, _}}}),
    do: :datagrid_editing

  def determine_context(%{focus: :datagrid, datagrid_state: %{} = grid}) do
    dirty = dirty_count(grid)

    cond do
      dirty > 0 -> :datagrid_dirty
      Map.get(grid, :mode) == :selecting -> :datagrid_selecting
      true -> :datagrid_browsing
    end
  end

  def determine_context(%{focus: :datagrid}), do: :datagrid_browsing
  def determine_context(_app), do: :default

  @doc """
  Returns compact `{key, label}` items for the bottom menu bar.
  """
  @spec get_shortcuts(map()) :: [{String.t(), String.t()}]
  def get_shortcuts(app) do
    app
    |> get_shortcut_specs()
    |> Enum.map(fn %{key: key, label: label} -> {key, label} end)
  end

  @doc """
  Returns full structured shortcut specs (`%{id, key, label, action}`) for the active context,
  used by both `Footer` rendering and clickable footer dispatch.
  """
  @spec get_shortcut_specs(map()) :: [shortcut_spec()]
  def get_shortcut_specs(app) do
    case determine_context(app) do
      :modal ->
        [
          spec(:modal_next, "tab", "Next", {:key, :tab}),
          spec(:modal_option, "←/→", "Option/Btn", {:key, :right}),
          spec(:modal_confirm, "enter", "Confirm", {:key, :enter}),
          spec(:modal_cancel, "esc", "Cancel", {:key, :esc})
        ]

      :sidebar_filter ->
        [
          spec(:sidebar_filter_select, "↑/↓", "Select", {:key, :down}),
          spec(:sidebar_filter_open, "enter", "Open", {:key, :enter}),
          spec(:sidebar_filter_del, "backspace", "Del", {:key, :backspace}),
          spec(:sidebar_filter_clear, "esc", "Clear", {:key, :esc})
        ]

      :sidebar ->
        [
          spec(:cycle_pane, "tab", "Pane", {:key, :tab}),
          spec(:open_schema_graph, "g", "Schema Graph", {:action, :open_schema_graph}),
          spec(:new_sql_tab, "ctrl+t", "New SQL Tab", {:action, :new_sql_tab}),
          spec(:sidebar_add_conn, "a", "Add Conn", {:action, :sidebar_add_conn}),
          spec(:sidebar_conn_info, "i", "Info", {:action, :sidebar_conn_info}),
          spec(:sidebar_refresh, "r", "Refresh", {:action, :sidebar_refresh}),
          spec(:sidebar_filter, "/", "Find", {:action, :sidebar_filter}),
          spec(:open_actions, "?", "Actions", {:key, "?"})
        ]

      :graph_filter ->
        [
          spec(:graph_filter_type, "type", "Filter Tables", :noop),
          spec(:graph_filter_keep, "enter", "Keep", {:key, :enter}),
          spec(:graph_filter_clear, "esc", "Clear", {:key, :esc})
        ]

      :graph ->
        [
          spec(:graph_select, "arrows", "Select", :noop),
          spec(:graph_pan, "pgup/dn", "Pan", :noop),
          spec(:graph_open, "enter", "Open", {:key, :enter}),
          spec(:graph_edges, "e", "Edges", {:key, "e"}),
          spec(:graph_find, "/", "Find", {:key, "/"}),
          spec(:graph_refresh, "r", "Refresh", {:key, "r"}),
          spec(:open_actions, "?", "Actions", {:key, "?"}),
          spec(:graph_back, "esc", "Back", {:key, :esc})
        ]

      :editor ->
        [
          spec(:run_query, "ctrl+enter", "Run", {:key, {:ctrl, "enter"}}),
          spec(:trigger_autocomplete, "ctrl+space", "Complete", {:key, {:ctrl, "space"}}),
          spec(:ai_sql_assistant, "ctrl+o", "AI", {:action, :ai_sql_assistant}),
          spec(:new_sql_tab, "ctrl+t", "New Tab", {:action, :new_sql_tab}),
          spec(:close_tab, "ctrl+w", "Close", {:action, :close_tab}),
          spec(:next_tab, "ctrl+←/→", "Tabs", {:action, :next_tab}),
          spec(:open_actions, "ctrl+p", "Actions", {:key, {:ctrl, "p"}})
        ]

      :ai_panel_input ->
        [
          spec(:ai_send, "enter", "Send", {:key, :enter}),
          spec(:ai_newline, "alt+enter", "Newline", {:key, :alt_enter}),
          spec(:ai_history, "↑", "History", {:key, :up}),
          spec(:ai_reset, "ctrl+l", "Reset", {:key, {:ctrl, "l"}}),
          spec(:cycle_pane, "tab", "Pane", {:key, :tab}),
          spec(:ai_close, "ctrl+o", "Close", {:action, :ai_sql_assistant}),
          spec(:ai_back_editor, "esc", "Editor", {:key, :esc})
        ]

      :ai_panel_history ->
        [
          spec(:ai_pick_turn, "↑/↓", "Pick Turn", {:key, :up}),
          spec(:ai_apply_sql, "enter", "Apply SQL", {:key, :enter}),
          spec(:ai_reset, "ctrl+l", "Reset", {:key, {:ctrl, "l"}}),
          spec(:cycle_pane, "tab", "Pane", {:key, :tab}),
          spec(:ai_close, "ctrl+o", "Close", {:action, :ai_sql_assistant}),
          spec(:ai_back_input, "esc", "Input", {:key, :esc})
        ]

      :datagrid_editing ->
        [
          spec(:inline_stage, "enter", "Stage", {:key, :enter}),
          spec(:inline_null, "ctrl+n", "NULL", {:key, {:ctrl, "n"}}),
          spec(:inline_cancel, "esc", "Cancel", {:key, :esc})
        ]

      :filter_bar ->
        fb = Map.get(app, :filter_bar)

        cond do
          fb && fb.dropdown == :column ->
            [
              spec(:fb_pick_col, "↑/↓", "Pick Col", {:key, :down}),
              spec(:fb_search, "type", "Search", :noop),
              spec(:fb_select, "enter", "Select", {:key, :enter}),
              spec(:fb_close, "esc", "Close", {:key, :esc})
            ]

          fb && fb.dropdown == :op ->
            [
              spec(:fb_pick_op, "↑/↓", "Pick Op", {:key, :down}),
              spec(:fb_select, "enter", "Select", {:key, :enter}),
              spec(:fb_close, "esc", "Close", {:key, :esc})
            ]

          fb && fb.dropdown == :sort ->
            [
              spec(:fb_pick_sort, "↑/↓", "Pick Col", {:key, :down}),
              spec(:fb_search, "type", "Search", :noop),
              spec(:fb_sort, "enter", "Sort", {:key, :enter}),
              spec(:fb_close, "esc", "Close", {:key, :esc})
            ]

          fb && fb.focus_part in [:column, :op, :sort] ->
            [
              spec(:fb_pick, "↑/↓", "Pick", {:key, :down}),
              spec(:fb_next, "tab", "Next", {:key, :tab}),
              spec(:open_in_sql, "ctrl+g", "SQL Tab", {:key, {:ctrl, "g"}}),
              spec(:clear_filter, "ctrl+l", "Reset", {:key, {:ctrl, "l"}})
            ]

          true ->
            [
              spec(:fb_apply, "enter", "Apply", {:key, :enter}),
              spec(:fb_next, "tab", "Col/Op/Sort", {:key, :tab}),
              spec(:open_in_sql, "ctrl+g", "SQL Tab", {:key, {:ctrl, "g"}}),
              spec(:clear_filter, "ctrl+l", "Reset", {:key, {:ctrl, "l"}})
            ]
        end

      :datagrid_dirty ->
        dirty = dirty_count(Map.get(app, :datagrid_state))

        [
          spec(:commit_changes, "ctrl+s", "Commit (#{dirty})", {:action, :commit_changes}),
          spec(:revert_changes, "ctrl+z", "Revert", {:action, :revert_changes}),
          spec(:edit_cell, "e", "Edit", {:action, :edit_cell}),
          spec(:insert_row, "i", "+Row", {:action, :insert_row}),
          spec(:delete_row, "d", "-Row", {:action, :delete_row}),
          spec(:open_actions, "?", "Actions", {:key, "?"})
        ]

      :datagrid_selecting ->
        fk_spec =
          if Map.get(app, :active_view) == :table_view,
            do: [spec(:jump_foreign_key, "t", "FK Jump", {:action, :jump_foreign_key})],
            else: []

        [
          spec(:open_inspector, "enter", "Inspect", {:key, :enter}),
          spec(:edit_cell, "e", "Edit", {:action, :edit_cell}),
          spec(:delete_row, "d", "Del", {:action, :delete_row})
        ] ++
          fk_spec ++
          [
            spec(:copy_cell, "c", "Copy", {:action, :copy_cell}),
            spec(:open_actions, "?", "Actions", {:key, "?"}),
            spec(:exit_select, "esc", "Back", {:key, :esc})
          ]

      :datagrid_browsing ->
        if Map.get(app, :active_view) == :table_view do
          [
            spec(:cycle_pane, "tab", "Pane", {:key, :tab}),
            spec(:toggle_select_mode, "v", "Select", {:action, :toggle_select_mode}),
            spec(:filter_table, "f", "Filter", {:action, :filter_table}),
            spec(:toggle_structure, "s", "Structure", {:action, :toggle_structure}),
            spec(:open_in_sql, "ctrl+g", "SQL", {:action, :open_in_sql}),
            spec(:export_data, "ctrl+e", "Export", {:action, :export_data}),
            spec(:open_actions, "?", "Actions", {:key, "?"})
          ]
        else
          [
            spec(:cycle_pane, "tab", "Pane", {:key, :tab}),
            spec(:toggle_select_mode, "v", "Select", {:action, :toggle_select_mode}),
            spec(:filter_table, "f", "Filter", {:action, :filter_table}),
            spec(:export_data, "ctrl+e", "Export", {:action, :export_data}),
            spec(:new_sql_tab, "ctrl+t", "New SQL", {:action, :new_sql_tab}),
            spec(:open_actions, "?", "Actions", {:key, "?"})
          ]
        end

      _ ->
        [
          spec(:cycle_pane, "tab", "Pane", {:key, :tab}),
          spec(:new_sql_tab, "ctrl+t", "New SQL Tab", {:action, :new_sql_tab}),
          spec(:close_tab, "ctrl+w", "Close", {:action, :close_tab}),
          spec(:open_actions, "?", "Actions", {:key, "?"}),
          spec(:quit, "ctrl+q", "Quit", {:key, {:ctrl, "q"}})
        ]
    end
  end

  defp spec(id, key, label, action) do
    %{id: id, key: key, label: label, action: action}
  end

  defp dirty_count(nil), do: 0

  defp dirty_count(grid) do
    map_size(Map.get(grid, :pending_edits, %{})) +
      length(Map.get(grid, :pending_inserts, [])) +
      MapSet.size(Map.get(grid, :pending_deletes, MapSet.new()))
  end
end
