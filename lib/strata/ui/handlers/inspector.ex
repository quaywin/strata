defmodule Strata.UI.Handlers.Inspector do
  @moduledoc """
  State handlers for toggling, scrolling, and formatting the Right Inspector Drawer.
  """

  alias Strata.UI.Components.DataGrid
  alias Strata.UI.{Renderer, StateHelpers}
  alias Strata.UI.State.InspectorState

  @doc "Toggles the Right Inspector Drawer (`inspector.open`)."
  def toggle_inspector(%{inspector: %InspectorState{open: open?} = insp} = app) do
    app
    |> StateHelpers.put_active_inspector(%{
      insp
      | open: not open?,
        value_scroll: 0,
        summary_scroll: 0
    })
    |> Map.put(:focus, :datagrid)
  end

  @doc "Opens the Right Inspector Drawer and resets its scroll offsets."
  def open_inspector(%{inspector: %InspectorState{} = insp} = app) do
    app
    |> StateHelpers.put_active_inspector(%{insp | open: true, value_scroll: 0, summary_scroll: 0})
    |> Map.put(:focus, :datagrid)
  end

  @doc "Dismisses open grid drawers/bars cleanly on `Esc` from browsing mode."
  def dismiss_grid_overlays(%{inspector: %InspectorState{open: true} = insp} = app),
    do: StateHelpers.put_active_inspector(app, %{insp | open: false})

  def dismiss_grid_overlays(%{filter_bar: %{open: true} = fb} = app) do
    StateHelpers.put_active_tab_fields(app, %{
      filter_bar: %{fb | open: false, focused: false, transient: false, dropdown: nil}
    })
  end

  def dismiss_grid_overlays(app), do: app

  @doc "Scrolls the active Inspector panel (`:value` or `:summary`) by `delta` lines."
  def scroll_inspector(%{inspector: %InspectorState{open: true} = insp} = app, section, delta)
      when section in [:value, :summary] and is_integer(delta) do
    layout = Renderer.layout(app.window_size, app.active_view)
    %{inspector_area: i_area} = Renderer.datagrid_areas(layout.datagrid, app)

    if i_area do
      grid = app.datagrid_state || DataGrid.new()
      data = Renderer.inspector_data(app, grid, i_area)

      case section do
        :value ->
          curr = insp.value_scroll || 0
          next = max(0, min(data.max_value_scroll, curr + delta))
          StateHelpers.put_active_inspector(app, %{insp | value_scroll: next})

        :summary ->
          curr = insp.summary_scroll || 0
          next = max(0, min(data.max_summary_scroll, curr + delta))
          StateHelpers.put_active_inspector(app, %{insp | summary_scroll: next})
      end
    else
      app
    end
  end

  def scroll_inspector(app, _section, _delta), do: app

  @doc "Cycles Inspector display format (`:auto` -> `:text` -> `:raw` -> `:auto`)."
  def cycle_inspector_format(%{inspector: %InspectorState{} = insp} = app) do
    next_fmt =
      case insp.format do
        :auto -> :text
        :text -> :raw
        _ -> :auto
      end

    StateHelpers.put_active_inspector(app, %{insp | format: next_fmt, value_scroll: 0})
  end
end
