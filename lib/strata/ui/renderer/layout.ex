defmodule Strata.UI.Renderer.Layout do
  @moduledoc """
  Screen geometry and rectangle partitioning helpers for `Strata.UI.Renderer`.
  Computes pane layouts, tab bar rects, datagrid/inspector splits, and soft-wrap regions.
  """

  @type rect :: %{
          x: non_neg_integer(),
          y: non_neg_integer(),
          width: pos_integer(),
          height: pos_integer()
        }

  @doc """
  Computes layout grid rectangles for main UI panes based on window size `{width, height}`,
  `active_view`, and optional `[ai_panel_open: boolean()]`.
  """
  @spec layout({pos_integer(), pos_integer()}, :table_view | :query_view | :graph_view, keyword()) ::
          map()
  def layout(window_size, active_view \\ :query_view, opts \\ [])

  def layout({width, height}, active_view, opts)
      when is_integer(width) and is_integer(height) do
    ai_open? =
      active_view == :query_view and Keyword.get(opts, :ai_panel_open, false) and
        max(1, width - max(24, min(40, round(width * 0.25)))) >= 58

    Strata.UI.Cache.fetch_latest(
      :strata_layout_cache,
      {width, height, active_view, ai_open?},
      fn ->
        compute_layout(width, height, active_view, ai_open?)
      end
    )
  end

  defp compute_layout(width, height, active_view, ai_open?) do
    footer_height = 1
    content_height = max(1, height - footer_height)

    sidebar_width = max(24, min(40, round(width * 0.25)))
    right_width = max(1, width - sidebar_width)
    tab_bar_height = 1
    right_body_height = max(1, content_height - tab_bar_height)
    right_body_y = tab_bar_height

    {editor_height, datagrid_height, datagrid_y, graph_area} =
      case active_view do
        :graph_view ->
          {0, 0, right_body_y,
           %{x: sidebar_width, y: right_body_y, width: right_width, height: right_body_height}}

        :table_view ->
          {0, right_body_height, right_body_y, nil}

        _ ->
          eh = max(3, round(right_body_height * 0.40))
          dh = max(1, right_body_height - eh)
          {eh, dh, right_body_y + eh, nil}
      end

    {editor_width, ai_panel} =
      if ai_open? do
        ai_w = min(48, max(30, round(right_width * 0.38)))
        ed_w = max(24, right_width - ai_w)

        panel = %{
          x: sidebar_width + ed_w,
          y: right_body_y,
          width: ai_w,
          height: editor_height
        }

        {ed_w, panel}
      else
        {right_width, nil}
      end

    %{
      header: %{x: 0, y: 0, width: width, height: 0},
      sidebar: %{x: 0, y: 0, width: sidebar_width, height: content_height},
      tabs: %{x: sidebar_width, y: 0, width: right_width, height: tab_bar_height},
      editor: %{
        x: sidebar_width,
        y: right_body_y,
        width: editor_width,
        height: editor_height
      },
      datagrid: %{
        x: sidebar_width,
        y: datagrid_y,
        width: right_width,
        height: datagrid_height
      },
      graph: graph_area,
      ai_panel: ai_panel,
      footer: %{
        x: 0,
        y: height - footer_height,
        width: width,
        height: footer_height
      }
    }
  end

  @doc """
  Computes layout grid rectangles from the current `app` state (including `ai.panel_open`).
  """
  @spec layout_for(map()) :: map()
  def layout_for(app) do
    layout(
      Map.get(app, :window_size, {120, 40}),
      Map.get(app, :active_view, :query_view),
      ai_panel_open: get_in(app, [:ai, :panel_open]) == true
    )
  end

  @doc """
  Computes centered rect area for overlay modals given window size and desired modal dimensions.
  """
  @spec modal_layout({pos_integer(), pos_integer()}, {pos_integer(), pos_integer()}) :: rect()
  def modal_layout({ww, wh}, {mw, mh}) do
    width = min(ww, mw)
    height = min(wh, mh)
    x = max(0, div(ww - width, 2))
    y = max(0, div(wh - height, 2))

    %{x: x, y: y, width: width, height: height}
  end

  @doc """
  Computes exact screen rects for each open tab, its `[×]` close button, and the
  `[+ SQL]` action button inside `tabs_area`.
  """
  @spec tab_bar_layout(map(), rect()) :: %{tabs: [map()], new_sql_rect: rect() | nil}
  def tab_bar_layout(app, tabs_area) do
    tabs = Map.get(app, :tabs, [])
    active_id = Map.get(app, :active_tab_id)
    new_btn_label = " [+ SQL] "
    new_btn_w = String.length(new_btn_label)
    max_tabs_right = tabs_area.x + tabs_area.width - new_btn_w - 1

    visible_tabs = window_tabs_to_fit(tabs, active_id, max(14, max_tabs_right - tabs_area.x), app)

    {rev_items, cursor_x} =
      Enum.reduce(visible_tabs, {[], tabs_area.x}, fn tab, {acc, x_acc} ->
        kind = Map.get(tab, :kind, :query)
        active? = tab.id == active_id
        env = resolve_tab_env(tab, app)
        env_badge = Strata.Core.ConnectionEnv.badge(env)
        {main, close, w} = tab_label_parts(tab, active_id, env_badge)
        label = main <> close

        if x_acc + w <= max_tabs_right or acc == [] do
          clamped_w = min(w, max(1, tabs_area.x + tabs_area.width - x_acc))
          rect = %{x: x_acc, y: tabs_area.y, width: clamped_w, height: 1}
          close_len = String.length(close)

          close_rect =
            if clamped_w >= close_len do
              %{x: x_acc + clamped_w - close_len, y: tabs_area.y, width: 3, height: 1}
            else
              %{x: x_acc + max(0, clamped_w - 1), y: tabs_area.y, width: 1, height: 1}
            end

          item = %{
            id: tab.id,
            kind: kind,
            active?: active?,
            environment: env,
            env_badge: env_badge,
            label: String.slice(label, 0, clamped_w),
            rect: rect,
            close_rect: close_rect
          }

          {[item | acc], x_acc + clamped_w + 1}
        else
          {acc, x_acc}
        end
      end)

    new_sql_rect =
      if cursor_x + new_btn_w <= tabs_area.x + tabs_area.width do
        %{x: cursor_x, y: tabs_area.y, width: new_btn_w, height: 1}
      else
        nil
      end

    %{tabs: Enum.reverse(rev_items), new_sql_rect: new_sql_rect}
  end

  defp tab_label_parts(tab, _active_id, env_badge) do
    kind = Map.get(tab, :kind, :query)

    # Single-column BMP symbols guarantee display width == String.length for exact click hit-testing
    icon = if kind == :table, do: "⊞", else: "⌘"
    raw_name = to_string(Map.get(tab, :name, "Tab"))

    short_name =
      if String.length(raw_name) > 20,
        do: String.slice(raw_name, 0, 17) <> "...",
        else: raw_name

    badge_part = if env_badge, do: "#{env_badge} ", else: ""
    main = " #{badge_part}#{icon} #{short_name} "
    close = "[×] "
    {main, close, String.length(main) + String.length(close)}
  end

  defp resolve_tab_env(tab, app) do
    profile_id = Map.get(tab, :profile_id)

    if is_binary(profile_id) and profile_id != "" do
      sb_nodes = get_in(app, [:sidebar, :nodes]) || []

      case Enum.find(sb_nodes, &(Map.get(&1, :id) == profile_id)) do
        %{environment: env} ->
          Strata.Core.ConnectionEnv.normalize(env)

        _ ->
          try do
            if Process.whereis(Strata.ConfigStore) do
              Strata.Core.ConnectionEnv.get(Strata.ConfigStore.get_profile(profile_id))
            else
              :none
            end
          rescue
            _ -> :none
          catch
            _, _ -> :none
          end
      end
    else
      :none
    end
  end

  defp window_tabs_to_fit([], _active_id, _avail_w, _app), do: []

  defp window_tabs_to_fit(tabs, active_id, avail_w, app) do
    active_idx = Enum.find_index(tabs, &(&1.id == active_id)) || 0

    widths =
      Enum.map(tabs, fn tab ->
        env_badge = tab |> resolve_tab_env(app) |> Strata.Core.ConnectionEnv.badge()
        {_main, _close, w} = tab_label_parts(tab, active_id, env_badge)
        w
      end)

    total = Enum.sum(widths) + max(0, length(tabs) - 1)

    if total <= avail_w do
      tabs
    else
      Stream.iterate(0, &(&1 + 1))
      |> Enum.find_value(Enum.slice(tabs, active_idx, 1), fn start_idx ->
        slice = Enum.slice(tabs, start_idx..active_idx)
        slice_w = Enum.sum(Enum.slice(widths, start_idx..active_idx)) + max(0, length(slice) - 1)

        if slice_w <= avail_w or start_idx >= active_idx do
          {rev_out, _} =
            tabs
            |> Enum.drop(start_idx)
            |> Enum.reduce({[], 0}, fn t, {acc, used} ->
              w = Enum.at(widths, Enum.find_index(tabs, &(&1.id == t.id)) || 0, 12)
              sep = if acc == [], do: 0, else: 1

              if used + sep + w <= avail_w or acc == [] do
                {[t | acc], used + sep + w}
              else
                {acc, used}
              end
            end)

          Enum.reverse(rev_out)
        end
      end)
    end
  end

  @doc """
  Partitions `datagrid` area into `{filter_area, grid_area, inspector_area}` based on
  whether the inline filter bar and right inspector drawer are currently open.
  """
  @spec datagrid_areas(rect(), map()) :: %{
          filter_area: rect() | nil,
          grid_area: rect(),
          inspector_area: rect() | nil
        }
  def datagrid_areas(area, app) do
    filter_open? = get_in(app, [:filter_bar, :open]) == true and area.height >= 7

    {filter_area, body_area} =
      if filter_open? do
        f = %{x: area.x, y: area.y, width: area.width, height: 3}
        b = %{x: area.x, y: area.y + 3, width: area.width, height: max(1, area.height - 3)}
        {f, b}
      else
        {nil, area}
      end

    inspector_open? = get_in(app, [:inspector, :open]) == true and body_area.width >= 56

    {grid_area, inspector_area} =
      if inspector_open? do
        insp_w = min(44, max(28, round(body_area.width * 0.34)))
        g = %{body_area | width: max(10, body_area.width - insp_w)}

        i = %{
          x: body_area.x + body_area.width - insp_w,
          y: body_area.y,
          width: insp_w,
          height: body_area.height
        }

        {g, i}
      else
        {body_area, nil}
      end

    %{filter_area: filter_area, grid_area: grid_area, inspector_area: inspector_area}
  end

  @doc """
  Splits `inspector_area` into two fixed panels: top `value_area` (Data Field) and
  bottom `summary_area` (Row Summary).
  """
  @spec inspector_areas(rect() | nil) :: %{value_area: rect(), summary_area: rect() | nil} | nil
  def inspector_areas(nil), do: nil

  def inspector_areas(%{x: x, y: y, width: w, height: h}) do
    if h >= 8 do
      value_h = max(4, min(h - 4, round(h * 0.54)))
      summary_h = h - value_h

      %{
        value_area: %{x: x, y: y, width: w, height: value_h},
        summary_area: %{x: x, y: y + value_h, width: w, height: summary_h}
      }
    else
      %{
        value_area: %{x: x, y: y, width: w, height: h},
        summary_area: nil
      }
    end
  end

  @doc """
  Converts a layout rect map into an `ExRatatui.Layout.Rect` struct.
  """
  @spec to_rect(rect()) :: ExRatatui.Layout.Rect.t()
  def to_rect(%{x: x, y: y, width: w, height: h}) do
    %ExRatatui.Layout.Rect{x: x, y: y, width: w, height: h}
  end

  @doc """
  Builds soft-wrap region metadata for text selection provenance inside `rect`.
  """
  @spec wrapped_region_for_rect(rect(), [map()], non_neg_integer()) :: [map()]
  def wrapped_region_for_rect(rect, visible_metas, x_offset \\ 0) do
    inner_w = max(0, rect.width - 2)
    inner_h = max(0, rect.height - 2)

    if inner_w > 0 and inner_h > 0 do
      min_x = rect.x + 1 + x_offset
      max_x = rect.x + rect.width - 2
      min_y = rect.y + 1
      max_y = rect.y + rect.height - 2

      if min_x <= max_x do
        rows =
          visible_metas
          |> Enum.take(inner_h)
          |> Enum.with_index()
          |> Map.new(fn {meta, idx} ->
            {min_y + idx,
             %{continued?: Map.get(meta, :continued?, false), text: Map.get(meta, :text, "")}}
          end)

        [%{bounds: %{min_x: min_x, max_x: max_x, min_y: min_y, max_y: max_y}, rows: rows}]
      else
        []
      end
    else
      []
    end
  end
end
