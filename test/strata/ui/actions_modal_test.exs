defmodule Strata.UI.Components.ActionsModalTest do
  use ExUnit.Case, async: true

  alias Strata.UI.App
  alias Strata.UI.KeyRegistry
  alias Strata.UI.Components.{ActionsModal, DataGrid}

  describe "ActionsModal" do
    test "includes commit/revert only when grid has staged changes and structure toggle only in :table_view" do
      clean_grid = DataGrid.new(["id", "name"], [[1, "Alice"]])
      clean_modal = ActionsModal.new(clean_grid, :query_view)
      clean_ids = Enum.map(clean_modal.items, & &1.id)

      refute :commit_changes in clean_ids
      refute :revert_changes in clean_ids
      refute :toggle_structure in clean_ids
      assert :edit_cell in clean_ids
      assert :sort_col in clean_ids

      dirty_grid = DataGrid.stage_cell_edit(clean_grid, 0, 1, "Bob")
      dirty_modal = ActionsModal.new(dirty_grid, :table_view)
      dirty_ids = Enum.map(dirty_modal.items, & &1.id)

      assert :commit_changes in dirty_ids
      assert :revert_changes in dirty_ids
      assert :toggle_structure in dirty_ids
    end

    test "supports wrap-around navigation, execution, and cancellation" do
      grid = DataGrid.new(["id"], [[1]])
      modal = ActionsModal.new(grid, :table_view)
      last_idx = length(modal.items) - 1

      # Up from index 0 wraps to last item
      wrapped_up = ActionsModal.handle_key(modal, :up)
      assert wrapped_up.selected_index == last_idx

      # Down wraps back to 0 and executes first action
      wrapped_down = ActionsModal.handle_key(wrapped_up, "j")
      assert wrapped_down.selected_index == 0

      first_id = hd(modal.items).id
      assert {:execute, ^first_id, _} = ActionsModal.handle_key(wrapped_down, :enter)
      assert {:cancel, _} = ActionsModal.handle_key(wrapped_down, "?")
      assert {:cancel, _} = ActionsModal.handle_key(wrapped_down, :esc)
    end

    test "builds focus-aware action lists for :sidebar, :editor, and :datagrid with inspector options" do
      grid = DataGrid.new(["id"], [[1]], sort_by: {"id", :asc})

      sidebar_modal = ActionsModal.new(grid, :table_view, focus: :sidebar)
      sidebar_ids = Enum.map(sidebar_modal.items, & &1.id)
      assert hd(sidebar_ids) == :sidebar_add_conn
      assert :sidebar_refresh in sidebar_ids
      refute :sidebar_ssh in sidebar_ids
      refute :edit_cell in sidebar_ids

      editor_modal = ActionsModal.new(grid, :query_view, focus: :editor)
      editor_ids = Enum.map(editor_modal.items, & &1.id)
      assert hd(editor_ids) == :run_query
      assert :trigger_autocomplete in editor_ids
      assert :clear_editor in editor_ids
      assert :focus_grid in editor_ids

      inspector_modal =
        ActionsModal.new(grid, :table_view, focus: :datagrid, inspector_open: true)

      inspector_ids = Enum.map(inspector_modal.items, & &1.id)
      assert :toggle_select_mode in inspector_ids
      assert :cycle_inspector_format in inspector_ids
      assert :clear_sort in inspector_ids

      # :graph and :ai_panel get dedicated action lists instead of DataGrid actions
      graph_modal = ActionsModal.new(grid, :graph_view, focus: :graph)
      graph_ids = Enum.map(graph_modal.items, & &1.id)
      assert :graph_open_table in graph_ids
      assert :switch_table_view in graph_ids
      assert :switch_query_view in graph_ids
      refute :open_schema_graph in graph_ids
      refute :edit_cell in graph_ids

      ai_modal = ActionsModal.new(grid, :query_view, focus: :ai_panel)
      ai_ids = Enum.map(ai_modal.items, & &1.id)
      assert :ai_reset in ai_ids
      refute :edit_cell in ai_ids

      # Zero duplicate item IDs across all focuses
      for {view, focus} <- [
            {:table_view, :sidebar},
            {:table_view, :datagrid},
            {:query_view, :editor},
            {:graph_view, :graph},
            {:query_view, :ai_panel}
          ] do
        ids = Enum.map(ActionsModal.new(grid, view, focus: focus).items, & &1.id)
        assert length(ids) == length(Enum.uniq(ids))
      end

      # Editor & AI panel navigation view items use "actions" (no ctrl+1/2/3 ANSI pitfalls)
      for modal <- [editor_modal, ai_modal] do
        nav_view_items =
          Enum.filter(
            modal.items,
            &(&1.id in [:switch_table_view, :switch_query_view, :open_schema_graph])
          )

        assert nav_view_items != []

        Enum.each(nav_view_items, fn item ->
          assert item.shortcut == "actions"
        end)
      end

      # KeyRegistry shortcut labels are 100% lowercase and contain zero F-keys
      Enum.each(
        [
          :commit_changes,
          :toggle_structure,
          :toggle_inspector,
          :open_schema_graph,
          :clear_editor,
          :switch_table_view
        ],
        fn act ->
          lbl = KeyRegistry.shortcut_label(act)
          assert lbl == String.downcase(lbl)
          refute lbl =~ ~r/\bf\d+\b/
        end
      )

      # FanoutPickerModal accepts raw " " Space string to toggle items (defaults to all selected)
      p1 = %Strata.ConnectionProfile{id: "p1", name: "DB1", driver: :sqlite}
      fanout = Strata.UI.Components.FanoutPickerModal.new([p1])
      assert MapSet.member?(fanout.selected_ids, "p1")
      toggled_off = Strata.UI.Components.FanoutPickerModal.handle_key(fanout, " ")
      refute MapSet.member?(toggled_off.selected_ids, "p1")
      toggled_on = Strata.UI.Components.FanoutPickerModal.handle_key(toggled_off, " ")
      assert MapSet.member?(toggled_on.selected_ids, "p1")
    end
  end

  describe "Unified compact KeyRegistry" do
    test "selects compact contextual key sets with Actions trigger" do
      dirty_grid =
        DataGrid.new(["id", "name"], [[1, "Alice"]])
        |> DataGrid.stage_cell_edit(0, 1, "Bob")

      dirty_app = App.new(focus: :datagrid, datagrid_state: dirty_grid)
      assert KeyRegistry.determine_context(dirty_app) == :datagrid_dirty

      dirty_keys = Enum.map(KeyRegistry.get_shortcuts(dirty_app), &elem(&1, 0))
      assert "ctrl+s" in dirty_keys
      assert "ctrl+z" in dirty_keys
      assert "?" in dirty_keys

      editing_app =
        App.new(
          focus: :datagrid,
          datagrid_state: %{dirty_grid | editing_cell: {0, 1}}
        )

      assert KeyRegistry.determine_context(editing_app) == :datagrid_editing

      editor_keys = Enum.map(KeyRegistry.get_shortcuts(App.new(focus: :editor)), &elem(&1, 0))
      assert "ctrl+space" in editor_keys
      assert "ctrl+p" in editor_keys

      browsing_keys =
        App.new(focus: :datagrid, active_view: :table_view, datagrid_state: DataGrid.new())
        |> KeyRegistry.get_shortcuts()
        |> Enum.map(&elem(&1, 0))

      assert "v" in browsing_keys
      assert "ctrl+g" in browsing_keys
      assert "ctrl+e" in browsing_keys
    end
  end
end
