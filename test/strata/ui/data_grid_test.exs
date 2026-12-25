defmodule Strata.UI.Components.DataGridTest do
  use ExUnit.Case, async: true

  alias Strata.UI.App
  alias Strata.UI.Components.DataGrid

  setup do
    columns = ["id", "name", "role", "created_at"]

    rows = [
      [1, "Alice", "Admin", "2026-01-01"],
      [2, "Bob", "Developer", "2026-01-02"],
      [3, "Charlie", "Designer", "2026-01-03"],
      [4, "David", "Tester", "2026-01-04"],
      [5, "Eve", "Manager", "2026-01-05"]
    ]

    grid = DataGrid.new(columns, rows)
    {:ok, grid: grid, columns: columns, rows: rows}
  end

  describe "Grid cell navigation" do
    test "move_selection moves cell cursor within bounds", %{grid: grid} do
      assert grid.selected_cell == {0, 0}

      grid = DataGrid.move_selection(grid, :right)
      assert grid.selected_cell == {0, 1}

      grid = DataGrid.move_selection(grid, :down)
      assert grid.selected_cell == {1, 1}

      grid = DataGrid.move_selection(grid, :left)
      assert grid.selected_cell == {1, 0}

      grid = DataGrid.move_selection(grid, :up)
      assert grid.selected_cell == {0, 0}
    end

    test "move_selection clamps cell cursor within bounds", %{grid: grid} do
      grid = DataGrid.move_selection(grid, :up)
      assert grid.selected_cell == {0, 0}

      grid = DataGrid.move_selection(grid, :left)
      assert grid.selected_cell == {0, 0}
    end
  end

  describe "Viewport & copy controls" do
    test "visible_rows slices rows starting from scroll_offset", %{grid: grid} do
      assert length(DataGrid.visible_rows(grid, 2)) == 2
      scrolled = %{grid | scroll_offset: 2}
      assert Enum.map(DataGrid.visible_rows(scrolled, 2), &hd/1) == [3, 4]
    end

    test "copying cell in selecting mode writes status message without pushing modal", %{
      grid: grid
    } do
      selecting_grid = %{grid | mode: :selecting, selected_cell: {0, 1}}
      app = App.new(focus: :datagrid, datagrid_state: selecting_grid)

      {updated_app, _} = DataGrid.handle_key(app, selecting_grid, "c")
      assert updated_app.modals == []
      assert updated_app.status_message =~ "Copied name: Alice"

      {row_copied_app, _} = DataGrid.handle_key(app, selecting_grid, "y")
      assert row_copied_app.status_message =~ "Copied row 1 (4 cols)"

      # Preserves real newlines in multiline printable cells when copying
      multi_grid = %{
        grid
        | mode: :selecting,
          rows: [[1, "line1\nline2", "Admin", "2026-01-01"]],
          selected_cell: {0, 1}
      }

      {multi_app, _} = DataGrid.handle_key(app, multi_grid, "c")
      assert multi_app.status_message =~ "Copied name: line1 ↵ line2"
      assert {:ok, "line1\nline2"} = Strata.Clipboard.paste()

      # Browsing mode also copies active cell directly; empty grid reports no data
      {browse_copy_app, _} = DataGrid.handle_key(app, grid, "c")
      assert browse_copy_app.status_message =~ "Copied id: 1"
      assert {:ok, "1"} = Strata.Clipboard.paste()

      empty_grid = DataGrid.new(["id"], [])
      {empty_app, _} = DataGrid.handle_key(app, empty_grid, "c")
      assert empty_app.status_message =~ "No data to copy"

      # OSC 52 encoding supports remote terminals (herdr / SSH / tmux)
      assert Strata.Clipboard.encode_osc52("hello") == "\e]52;c;aGVsbG8=\a"

      assert Strata.Clipboard.encode_osc52("hello", tmux: true) ==
               "\ePtmux;\e\e]52;c;aGVsbG8=\a\e\\"
    end

    test "scroll_viewport scrolls scroll_offset immediately in selecting mode and clamps selected_cell" do
      rows = Enum.map(1..30, fn i -> [i, "User #{i}"] end)

      grid =
        DataGrid.new(["id", "name"], rows,
          mode: :selecting,
          selected_cell: {0, 0},
          scroll_offset: 0
        )

      scrolled = DataGrid.scroll_viewport(grid, :down, 10, step: 3)
      assert scrolled.scroll_offset == 3
      assert elem(scrolled.selected_cell, 0) >= 3

      scrolled_up = DataGrid.scroll_viewport(scrolled, :up, 10, step: 3)
      assert scrolled_up.scroll_offset == 0
    end

    test "selecting mode supports page_down, page_up, home, and end navigation", %{grid: grid} do
      selecting_grid = %{grid | mode: :selecting, selected_cell: {1, 0}}
      app = App.new(focus: :datagrid, datagrid_state: selecting_grid)

      {_app, bottom} = DataGrid.handle_key(app, selecting_grid, :end)
      assert elem(bottom.selected_cell, 0) == 4

      {_app, top} = DataGrid.handle_key(app, bottom, :home)
      assert top.selected_cell == {0, 0}

      # Pressing Space as raw " " enters Select Mode in live TUI events
      browsing = %{grid | mode: :browsing}
      {_app, from_space} = DataGrid.handle_key(app, browsing, " ")
      assert from_space.mode == :selecting
    end
  end

  describe "DataGrid App integration" do
    test "handle_key handles arrow navigation and page_down scrolling", %{grid: grid} do
      app = App.new(focus: :datagrid)
      grid_col1 = %{grid | selected_cell: {0, 1}}
      {app_grid, updated_grid} = DataGrid.handle_key(app, grid_col1, :left)
      assert app_grid.focus == :datagrid
      assert updated_grid.selected_cell == {0, 0}

      {_app, updated_grid} = DataGrid.handle_key(app, grid, :down)
      assert updated_grid.selected_cell == {1, 0}

      {_app, scrolled_grid} = DataGrid.handle_key(app, updated_grid, :page_down, viewport_h: 2)
      assert scrolled_grid.scroll_offset == 1

      # Larger grid respects viewport-aware page_step = max(1, viewport_h - 1)
      big_rows = Enum.map(1..40, fn i -> [i, "User #{i}", "Role", "2026-01-01"] end)
      big_grid = DataGrid.new(grid.columns, big_rows)
      {_app, big_scrolled} = DataGrid.handle_key(app, big_grid, :page_down, viewport_h: 20)
      assert big_scrolled.scroll_offset == 19
      assert big_scrolled.selected_cell == {19, 0}
    end
  end

  describe "Infinite scroll & deduplication helpers" do
    test "append_rows deduplicates new rows against existing rows and updates state", %{
      grid: grid
    } do
      initial_count = length(grid.rows)

      new_rows = [
        # Duplicate row
        [3, "Charlie", "Designer", "2026-01-03"],
        # New unique row
        [6, "Frank", "DevOps", "2026-01-06"]
      ]

      updated_grid = DataGrid.append_rows(grid, new_rows, true)

      assert length(updated_grid.rows) == initial_count + 1
      assert List.last(updated_grid.rows) == [6, "Frank", "DevOps", "2026-01-06"]
      assert updated_grid.total_rows == initial_count + 1
      assert updated_grid.has_more == true
      assert updated_grid.loading_more == false
    end

    test "near_bottom? detects when scroll position is near loaded row threshold", %{grid: grid} do
      large_rows = Enum.map(1..50, fn i -> [i, "User #{i}"] end)
      large_grid = %{grid | rows: large_rows, total_rows: 50}

      # 50 rows with viewport height 10 => max_top = 40. Offset 0 is NOT near bottom.
      refute DataGrid.near_bottom?(large_grid, 10, 2)

      # Move scroll offset near bottom (offset 39 out of max 40)
      near_grid = %{large_grid | scroll_offset: 39}
      assert DataGrid.near_bottom?(near_grid, 10, 2)
    end
  end

  describe "Column width calculation" do
    test "column_widths calculates accurate width based on header length and content max length" do
      cols = ["id", "description"]

      display_rows = [
        [1, "Short"],
        [2, "Very long description that exceeds header length"]
      ]

      widths = DataGrid.column_widths(cols, display_rows)

      # "id": max(4, min(36, len("id")=2, max_cell=1)) = 4
      # "description": max(4, min(36, len("description")=11, max_cell=49)) = 36 (UUID cap)
      assert widths == [4, 36]
    end

    test "column_widths slices columns that fit within max_width for horizontal scroll" do
      cols = ["col1", "col2", "col3", "col4"]
      display_rows = [["a", "b", "c", "d"]]

      # max_width = 18. Each column natural width is 4. 4 + 4 + 4 + 2 spacing = 14 <= 18 => [4, 4, 4]
      widths = DataGrid.column_widths(cols, display_rows, 18)
      assert widths == [4, 4, 4]
    end
  end

  describe "Sorting and staged mutations" do
    test "cycle_sort toggles asc -> desc -> nil and sort_rows_in_memory orders rows cleanly", %{
      grid: grid
    } do
      asc_grid = DataGrid.cycle_sort(grid, "name") |> DataGrid.sort_rows_in_memory()
      assert asc_grid.sort_by == {"name", :asc}

      assert Enum.map(asc_grid.rows, &Enum.at(&1, 1)) == [
               "Alice",
               "Bob",
               "Charlie",
               "David",
               "Eve"
             ]

      desc_grid = DataGrid.cycle_sort(asc_grid, "name") |> DataGrid.sort_rows_in_memory()
      assert desc_grid.sort_by == {"name", :desc}

      assert Enum.map(desc_grid.rows, &Enum.at(&1, 1)) == [
               "Eve",
               "David",
               "Charlie",
               "Bob",
               "Alice"
             ]

      cleared = DataGrid.cycle_sort(desc_grid, "name")
      assert cleared.sort_by == nil
    end

    test "stages cell edits, inserts, deletes, and reverts cleanly", %{grid: grid} do
      g1 = DataGrid.stage_cell_edit(grid, 0, 1, "Alicia")
      assert DataGrid.dirty_count(g1) == 1
      assert g1 |> DataGrid.effective_rows() |> Enum.at(0) |> Enum.at(1) == "Alicia"

      g2 = DataGrid.insert_blank_row(g1)
      assert DataGrid.dirty_count(g2) == 2
      assert length(DataGrid.effective_rows(g2)) == 6
      assert g2.selected_cell == {5, 0}

      # Editing inserted row mutates pending_inserts directly
      g3 = DataGrid.stage_cell_edit(g2, 5, 1, "Frank")
      assert g3 |> DataGrid.effective_rows() |> Enum.at(5) |> Enum.at(1) == "Frank"

      # Marking existing row 1 as deleted increments dirty count; deleting inserted row 5 removes it
      g4 = g3 |> DataGrid.toggle_delete_row(1) |> DataGrid.toggle_delete_row(5)
      assert MapSet.member?(g4.pending_deletes, 1)
      assert g4.pending_inserts == []
      assert DataGrid.dirty_count(g4) == 2

      reverted = DataGrid.revert_staged_changes(g4)
      assert DataGrid.dirty_count(reverted) == 0
      assert DataGrid.effective_rows(reverted) == grid.rows
    end

    test "O(1) effective_row_count, effective_row_at, and effective_rows_slice match effective_rows including fallback",
         %{grid: grid} do
      edited =
        grid
        |> DataGrid.stage_cell_edit(1, 1, "Bobby")
        |> DataGrid.insert_blank_row()
        |> DataGrid.stage_cell_edit(5, 1, "Frank")

      all_eff = DataGrid.effective_rows(edited)
      assert DataGrid.base_row_count(edited) == 5
      assert DataGrid.effective_row_count(edited) == 6
      assert DataGrid.effective_row_at(edited, 1) == Enum.at(all_eff, 1)
      assert DataGrid.effective_row_at(edited, 5) == Enum.at(all_eff, 5)
      assert DataGrid.effective_row_at(edited, 6) == nil
      assert DataGrid.effective_rows_slice(edited, 1, 5) == Enum.slice(all_eff, 1, 5)
      assert DataGrid.effective_rows_slice(edited, 4, 4) == Enum.slice(all_eff, 4, 4)

      # Direct struct override of :rows transparently falls back without stale rows_tuple
      direct_override = %{grid | rows: [[99, "Zoe", "user", "2026-02-01"]], total_rows: 1}
      assert DataGrid.base_row_count(direct_override) == 1
      assert DataGrid.effective_row_at(direct_override, 0) == [99, "Zoe", "user", "2026-02-01"]

      assert DataGrid.effective_rows_slice(direct_override, 0, 5) == [
               [99, "Zoe", "user", "2026-02-01"]
             ]
    end

    test "horizontal scroll_viewport advances offset to expose new column and clamps cursor" do
      cols = ["id", "first_col", "second_col", "third_col_wide"]
      rows = [[1, "alpha_val", "bravo_val", "charlie_very_wide_val"]]
      grid = DataGrid.new(cols, rows)

      # With narrow max_width, only cols 0..1 initially fit -> scroll_viewport(:right) shifts to expose col 2
      scrolled_right = DataGrid.scroll_viewport(grid, :right, 20, max_width: 18, h_step: 1)
      assert scrolled_right.col_offset >= 1
      {_, c} = scrolled_right.selected_cell
      assert c >= scrolled_right.col_offset

      all_w = DataGrid.static_widths(grid)
      vis_after = DataGrid.column_widths(all_w, 18, scrolled_right.col_offset)
      assert c <= scrolled_right.col_offset + length(vis_after) - 1

      # max_col_offset matches expected bounds on narrow and wide sets
      narrow_max = DataGrid.max_col_offset(all_w, 18)
      assert narrow_max > 0
      assert narrow_max + length(DataGrid.column_widths(all_w, 18, narrow_max)) - 1 == 3
      assert DataGrid.max_col_offset([3, 4, 5], 80) == 0
    end

    test "append_rows updates cached_static_widths on in-memory and ETS grids" do
      in_mem = DataGrid.new(["id", "label"], [[1, "ok"]])
      assert Enum.at(in_mem.cached_static_widths, 1) < 20

      expanded = DataGrid.append_rows(in_mem, [[2, "very_long_appended_label"]], false)
      assert Enum.at(expanded.cached_static_widths, 1) >= 24

      tab_id = "test_grid_widths_#{System.unique_integer([:positive])}"
      Strata.DataStore.put_tab_grid(tab_id, ["id", "label"], [[1, "ok"]])
      ets_grid = DataGrid.new(["id", "label"], [[1, "ok"]], ets_tab_id: tab_id)
      ets_expanded = DataGrid.append_rows(ets_grid, [[2, "ets_wide_appended_label"]], false)
      assert Enum.at(ets_expanded.cached_static_widths, 1) >= 23
    end

    test "Mouse.drain_scroll_events coalesces consecutive identical scroll bursts" do
      pid = self()

      send(pid, %ExRatatui.Event.Mouse{kind: "scroll_down", x: 12, y: 8})
      send(pid, %ExRatatui.Event.Mouse{kind: "scroll_down", x: 13, y: 8})
      send(pid, %ExRatatui.Event.Mouse{kind: "scroll_down", x: 14, y: 8})

      assert {:scroll, :down, 14, 8, 4} =
               Strata.UI.Handlers.Mouse.drain_scroll_events({:scroll, :down, 11, 8})
    end

    test "max_col_offset handles proportional compression accurately and ETS grids expose full base_row_at" do
      assert DataGrid.max_col_offset([10, 10, 20], 25) == 0
      assert DataGrid.max_col_offset([5, 5, 5, 36], 25) == 0

      tab_id = "ets_base_#{System.unique_integer([:positive])}"
      many_rows = Enum.map(1..220, fn i -> [i, "row_#{i}"] end)
      grid = DataGrid.new(["id", "label"], many_rows) |> DataGrid.maybe_promote_to_ets(tab_id)
      assert length(grid.rows) == 50
      assert DataGrid.base_row_at(grid, 150) == [151, "row_151"]
      assert DataGrid.base_row_at(grid, 999) == nil

      # Export :all writes all 220 ETS rows rather than truncating to the 50 preview rows
      export_path =
        Path.join(
          System.tmp_dir!(),
          "strata_ets_export_#{System.unique_integer([:positive])}.csv"
        )

      on_exit(fn -> File.rm(export_path) end)
      app = Strata.UI.App.new(datagrid_state: grid, selected_table: "big_table")

      modal =
        Strata.UI.Components.ExportModal.new(format: :csv, scope: :all, file_path: export_path)

      exported =
        Strata.UI.Handlers.GridEditing.export_grid_data(app, modal, :csv, export_path, :all)

      assert exported.status_message =~ "Exported 220 rows"
      assert File.read!(export_path) |> String.split("\n", trim: true) |> length() == 221

      # In terminal mode, export runs off the UI process via TaskRunner
      async_path =
        Path.join(
          System.tmp_dir!(),
          "strata_async_export_#{System.unique_integer([:positive])}.csv"
        )

      on_exit(fn -> File.rm(async_path) end)
      terminal_app = %{app | terminal: true}

      started =
        Strata.UI.Handlers.GridEditing.export_grid_data(
          terminal_app,
          %{modal | file_path: async_path},
          :csv,
          async_path,
          :all
        )

      assert started.status_message =~ "Exporting 220 rows"
      assert_receive {:export_completed, :csv, ^async_path, {:ok, 220, partial_note}} = msg, 2000
      assert partial_note =~ "loaded rows only"
      {:noreply, finished} = Strata.UI.App.handle_info(msg, started)
      assert finished.status_message =~ "Exported 220 rows"
      assert finished.status_message =~ "loaded rows only"
      assert File.read!(async_path) |> String.split("\n", trim: true) |> length() == 221
    end

    test "FilterDropdown handles raw Space (\" \") to select when search is empty and search when non-empty" do
      grid = DataGrid.new(["id", "first name", "email"], [[1, "Alice", "a@b.c"]])

      app =
        Strata.UI.App.new(
          focus: :datagrid,
          active_view: :table_view,
          datagrid_state: grid,
          window_size: {120, 40}
        )
        |> Strata.UI.Handlers.FilterDropdown.open_filter_dropdown(:column)

      callbacks = Strata.UI.Handlers.Input.filter_callbacks()

      # Move to index 1 ("id") and press raw Space " " with empty search -> selects "id" & closes dropdown
      moved = Strata.UI.Handlers.FilterDropdown.handle_filter_dropdown_key(app, :down, callbacks)

      selected =
        Strata.UI.Handlers.FilterDropdown.handle_filter_dropdown_key(moved, " ", callbacks)

      assert selected.filter_bar.dropdown == nil
      assert selected.filter_bar.col == "id"

      # With non-empty dropdown_search, raw Space appends to search instead of closing
      searching = %{
        app
        | filter_bar: %{app.filter_bar | dropdown_search: "first", dropdown_idx: 2}
      }

      appended =
        Strata.UI.Handlers.FilterDropdown.handle_filter_dropdown_key(searching, " ", callbacks)

      assert appended.filter_bar.dropdown == :column
      assert appended.filter_bar.dropdown_search == "first "
      assert appended.filter_bar.dropdown_idx == 0
    end

    test "pressing r in datagrid on a query tab triggers SQL execution instead of ignoring" do
      grid = DataGrid.new(["id"], [[1]])

      app =
        Strata.UI.App.new(
          focus: :datagrid,
          active_view: :query_view,
          datagrid_state: grid
        )

      {res_app, _} = DataGrid.handle_key(app, grid, "r")
      assert res_app.status_message =~ "Cannot execute empty SQL query"
    end
  end
end
