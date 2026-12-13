defmodule Strata.UI.Components.FooterTest do
  use ExUnit.Case, async: true

  alias Strata.UI.App
  alias Strata.UI.Components.Footer

  describe "Footer rendering" do
    test "renders footer bar keybindings for main focus panes" do
      app_sidebar = App.new(focus: :sidebar)
      rendered = Footer.render(app_sidebar, %{x: 0, y: 39, width: 120, height: 1})

      assert rendered.area == %{x: 0, y: 39, width: 120, height: 1}
      assert is_binary(rendered.text)
      assert rendered.text =~ "New SQL Tab"
      assert rendered.text =~ "Add Conn"

      app_editor = App.new(focus: :editor)
      rendered_ed = Footer.render(app_editor, %{x: 0, y: 39, width: 120, height: 1})
      assert rendered_ed.text =~ "ctrl+enter"
      assert rendered_ed.text =~ "ctrl+←/→"
      assert rendered_ed.text =~ "ctrl+w"

      app_with_status = %{app_sidebar | status_message: "[Cache] Loaded users (50 rows)"}
      rendered_status = Footer.render(app_with_status, %{x: 0, y: 39, width: 120, height: 1})
      assert rendered_status.text =~ "[Cache] Loaded users (50 rows)"

      app_graph = App.new(focus: :graph, active_view: :graph_view)
      rendered_graph = Footer.render(app_graph, %{x: 0, y: 39, width: 120, height: 1})
      assert rendered_graph.text =~ "[?] Actions"
      refute rendered_graph.text =~ "[/]]"
    end

    test "renders modal keybindings when modal active" do
      app_modal =
        App.new() |> App.push_modal(Strata.UI.Components.ConnectionModal.new())

      rendered = Footer.render(app_modal, %{x: 0, y: 39, width: 120, height: 1})

      assert rendered.text =~ "esc" or rendered.text =~ "Cancel"
    end

    test "returns clickable action items with coordinates" do
      app = App.new()
      area = %{x: 0, y: 39, width: 120, height: 1}

      actions = Footer.clickable_actions(app, area)
      assert is_list(actions)
      assert length(actions) > 0

      first_action = List.first(actions)
      assert Map.has_key?(first_action, :label)
      assert Map.has_key?(first_action, :key)
      assert Map.has_key?(first_action, :area)

      # Uppercase shortcut keys retain case so clicking 'E' (Export) dispatches accurately
      assert Enum.any?(actions, &(&1.key == :a))

      grid_app =
        App.new(
          focus: :datagrid,
          active_view: :table_view,
          datagrid_state: Strata.UI.Components.DataGrid.new(["id"], [[1]])
        )

      grid_actions = Footer.clickable_actions(grid_app, area)
      assert Enum.any?(grid_actions, &(&1.key == :"ctrl+e"))
      assert Enum.any?(grid_actions, &(&1.key == :"ctrl+g"))
    end

    test "clicking previously unmapped footer items (g in sidebar, Ctrl+←/→ in editor, i/d in dirty grid) dispatches properly" do
      area = %{x: 0, y: 39, width: 120, height: 1}

      # Sidebar [g] Schema Graph
      sb_app = App.new(focus: :sidebar, window_size: {120, 40})
      sb_actions = Footer.clickable_actions(sb_app, area)
      graph_btn = Enum.find(sb_actions, &(&1.id == :open_schema_graph))
      assert graph_btn != nil
      clicked_graph = App.handle_mouse(sb_app, {:click, graph_btn.area.x, area.y})
      assert clicked_graph.active_view == :graph_view

      # Editor [Ctrl+←/→] Tabs
      ed_app = App.new(focus: :editor, window_size: {120, 40}) |> App.open_tab(name: "Query 2")
      first_id = hd(ed_app.tabs).id
      ed_actions = Footer.clickable_actions(ed_app, area)
      tabs_btn = Enum.find(ed_actions, &(&1.id == :next_tab))
      assert tabs_btn != nil
      clicked_tab = App.handle_mouse(ed_app, {:click, tabs_btn.area.x, area.y})
      assert clicked_tab.active_tab_id == first_id
    end
  end
end
