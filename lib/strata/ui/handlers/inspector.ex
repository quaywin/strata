defmodule Strata.UI.Handlers.Inspector do
  @moduledoc """
  State handlers for toggling, scrolling, and formatting the Right Inspector Drawer.
  """

  alias Strata.UI.Components.DataGrid
  alias Strata.UI.Renderer

  @doc "Toggles the Right Inspector Drawer (`inspector_open`)."
  def toggle_inspector(%{inspector_open: open?} = app) do
    %{
      app
      | inspector_open: not open?,
        focus: :datagrid,
        inspector_value_scroll: 0,
        inspector_summary_scroll: 0
    }
  end

  @doc "Opens the Right Inspector Drawer and resets its scroll offsets."
  def open_inspector(app) do
    %{
      app
      | inspector_open: true,
        focus: :datagrid,
        inspector_value_scroll: 0,
        inspector_summary_scroll: 0
    }
  end

  @doc "Dismisses open grid drawers/bars cleanly on `Esc` from browsing mode."
  def dismiss_grid_overlays(%{inspector_open: true} = app),
    do: %{app | inspector_open: false}

  def dismiss_grid_overlays(%{filter_bar_open: true} = app) do
    %{
      app
      | filter_bar_open: false,
        filter_bar_focused: false,
        filter_bar_transient: false,
        filter_dropdown: nil
    }
  end

  def dismiss_grid_overlays(app), do: app

  @doc "Scrolls the active Inspector panel (`:value` or `:summary`) by `delta` lines."
  def scroll_inspector(%{inspector_open: true} = app, section, delta)
      when section in [:value, :summary] and is_integer(delta) do
    layout = Renderer.layout(app.window_size, app.active_view)
    %{inspector_area: i_area} = Renderer.datagrid_areas(layout.datagrid, app)

    if i_area do
      grid = app.datagrid_state || DataGrid.new()
      data = Renderer.inspector_data(app, grid, i_area)

      case section do
        :value ->
          curr = app.inspector_value_scroll || 0
          next = max(0, min(data.max_value_scroll, curr + delta))
          %{app | inspector_value_scroll: next}

        :summary ->
          curr = app.inspector_summary_scroll || 0
          next = max(0, min(data.max_summary_scroll, curr + delta))
          %{app | inspector_summary_scroll: next}
      end
    else
      app
    end
  end

  def scroll_inspector(app, _section, _delta), do: app

  @doc "Cycles Inspector display format (`:auto` -> `:text` -> `:raw` -> `:auto`)."
  def cycle_inspector_format(app) do
    next_fmt =
      case app.inspector_format do
        :auto -> :text
        :text -> :raw
        _ -> :auto
      end

    %{app | inspector_format: next_fmt, inspector_value_scroll: 0}
  end
end
