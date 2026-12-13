defmodule Strata.UI.Handlers.SchemaGraph do
  @moduledoc """
  Handlers for the Schema Graph / ERD View (`:graph_view`): async graph loading,
  keyboard card navigation & panning, edge display toggling, table filtering, and mouse interaction.
  """

  alias Strata.Core.SchemaGraph, as: GraphEngine
  alias Strata.Core.SchemaService
  alias Strata.UI.Components.Sidebar
  alias Strata.UI.Handlers.{Grid, Tabs}
  alias Strata.UI.Renderer.Layout
  alias Strata.UI.State.SchemaGraphState
  alias Strata.UI.StateHelpers

  @doc "Opens or refreshes the Schema Graph / ERD View for the active connection."
  def open_schema_graph(app, opts \\ []) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)

    profile =
      Keyword.get(opts, :profile) ||
        StateHelpers.resolve_tab_profile(app, tab) ||
        Sidebar.resolve_profile_for_selection(app)

    sg = Map.get(app, :schema_graph) || %SchemaGraphState{}
    profile_changed? = profile != nil and sg.profile_id != profile.id

    sg =
      if profile_changed? do
        %{
          sg
          | raw_graph: nil,
            selected_id: nil,
            filter: "",
            filter_active: false,
            scroll_x: 0,
            scroll_y: 0,
            error: nil
        }
      else
        sg
      end

    return_view =
      if app.active_view != :graph_view, do: app.active_view, else: sg.return_view

    refresh? = Keyword.get(opts, :refresh, false)

    case profile do
      nil ->
        %{
          app
          | active_view: :graph_view,
            focus: :graph,
            schema_graph: %{
              sg
              | profile_id: nil,
                profile_name: nil,
                loading?: false,
                raw_graph: nil,
                selected_id: nil,
                scroll_x: 0,
                scroll_y: 0,
                return_view: return_view,
                error: "No database connection configured"
            },
            status_message: "⚠️ No database connection selected for Schema Graph"
        }

      %Strata.ConnectionProfile{} = prof ->
        cached =
          if refresh?, do: :miss, else: Strata.DataStore.get_schema_graph_cache(prof.id)

        case cached do
          {:ok, raw_graph} ->
            sel_id =
              pick_initial_selected_id(
                raw_graph,
                app.selected_table,
                app.selected_schema,
                sg.selected_id
              )

            {vp_w, vp_h} = viewport_dims(app)
            layout = GraphEngine.build_layout(raw_graph, vp_w, filter: sg.filter || "")
            {sx, sy} = GraphEngine.ensure_visible(layout, sel_id, 0, 0, vp_w, vp_h)

            %{
              app
              | active_view: :graph_view,
                focus: :graph,
                schema_graph: %{
                  sg
                  | profile_id: prof.id,
                    profile_name: prof.name,
                    loading?: false,
                    raw_graph: raw_graph,
                    selected_id: sel_id,
                    scroll_x: sx,
                    scroll_y: sy,
                    error: nil,
                    return_view: return_view
                },
                status_message: graph_summary_status(raw_graph)
            }

          :miss ->
            caller = self()

            Strata.TaskRunner.start(fn ->
              res =
                try do
                  SchemaService.get_schema_graph(prof, refresh: refresh?)
                rescue
                  e -> {:error, Exception.message(e)}
                catch
                  :exit, reason -> {:error, reason}
                end

              send(caller, {:schema_graph_loaded, prof.id, res})
            end)

            %{
              app
              | active_view: :graph_view,
                focus: :graph,
                schema_graph: %{
                  sg
                  | profile_id: prof.id,
                    profile_name: prof.name,
                    loading?: true,
                    error: nil,
                    return_view: return_view
                },
                status_message: "⏳ Loading Schema Graph for '#{prof.name}'..."
            }
            |> StateHelpers.start_throbber_timer()
        end
    end
  end

  @doc "Applies `:schema_graph_loaded` async result onto state."
  def handle_graph_loaded(state, profile_id, result) do
    sg = Map.get(state, :schema_graph) || %SchemaGraphState{}

    if sg.profile_id in [nil, profile_id] do
      state =
        if not match?(%Strata.UI.Components.DataGrid{loading_more: true}, state.datagrid_state) do
          StateHelpers.cancel_throbber_timer(state)
        else
          state
        end

      case result do
        {:ok, raw_graph} ->
          sel_id =
            pick_initial_selected_id(
              raw_graph,
              state.selected_table,
              state.selected_schema,
              sg.selected_id
            )

          {vp_w, vp_h} = viewport_dims(state)
          layout = GraphEngine.build_layout(raw_graph, vp_w, filter: sg.filter || "")
          {sx, sy} = GraphEngine.ensure_visible(layout, sel_id, 0, 0, vp_w, vp_h)

          %{
            state
            | schema_graph: %{
                sg
                | loading?: false,
                  raw_graph: raw_graph,
                  selected_id: sel_id,
                  scroll_x: sx,
                  scroll_y: sy,
                  error: nil
              },
              status_message: graph_summary_status(raw_graph)
          }

        {:error, reason} ->
          msg = Strata.Formatter.format_error(reason)

          %{
            state
            | schema_graph: %{
                sg
                | loading?: false,
                  raw_graph: nil,
                  selected_id: nil,
                  scroll_x: 0,
                  scroll_y: 0,
                  error: msg
              },
              status_message: "❌ Schema Graph error: #{msg}"
          }
      end
    else
      state
    end
  end

  @doc "Handles keyboard events when `:graph` pane is focused."
  def handle_key(%{schema_graph: %SchemaGraphState{filter_active: true} = sg} = app, key) do
    case key do
      :esc ->
        if sg.filter != "" do
          update_filter(app, "", false)
        else
          %{app | schema_graph: %{sg | filter_active: false}}
        end

      :enter ->
        %{app | schema_graph: %{sg | filter_active: false}}

      :backspace ->
        curr = sg.filter || ""
        next = String.slice(curr, 0, max(0, String.length(curr) - 1))
        update_filter(app, next, true)

      ch when is_binary(ch) ->
        if String.length(ch) == 1 do
          update_filter(app, (sg.filter || "") <> ch, true)
        else
          app
        end

      _ ->
        app
    end
  end

  def handle_key(%{schema_graph: %SchemaGraphState{} = sg} = app, key) do
    {vp_w, vp_h} = viewport_dims(app)
    layout = current_layout(sg, vp_w)

    case key do
      :esc ->
        Tabs.switch_view(app, sg.return_view || :table_view)

      k when k in [:enter, :space, " "] ->
        open_selected_card(app, layout, sg)

      "/" ->
        %{app | schema_graph: %{sg | filter_active: true}}

      "e" ->
        next_mode = if sg.edges_mode == :focused, do: :all, else: :focused
        label = if next_mode == :all, do: "All FK Edges", else: "Focused Edges"

        %{
          app
          | schema_graph: %{sg | edges_mode: next_mode},
            status_message: "🔗 Schema Graph: #{label}"
        }

      "r" ->
        open_schema_graph(app, refresh: true)

      k when k in [:left, :right, :up, :down, "h", "j", "k", "l"] ->
        dir = normalize_dir(k)
        next_id = GraphEngine.navigate(layout, sg.selected_id, dir)

        {sx, sy} =
          GraphEngine.ensure_visible(layout, next_id, sg.scroll_x, sg.scroll_y, vp_w, vp_h)

        %{
          app
          | schema_graph: %{sg | selected_id: next_id, scroll_x: sx, scroll_y: sy},
            status_message: selected_node_status(layout, next_id)
        }

      k
      when k in [
             :page_up,
             :page_down,
             "[",
             "]",
             {:alt, :left},
             {:alt, :right},
             {:alt, :up},
             {:alt, :down},
             {:alt, "h"},
             {:alt, "j"},
             {:alt, "k"},
             {:alt, "l"}
           ] ->
        {dx, dy} =
          case k do
            :page_up -> {0, -6}
            :page_down -> {0, 6}
            "[" -> {-10, 0}
            "]" -> {10, 0}
            {:alt, :left} -> {-6, 0}
            {:alt, "h"} -> {-6, 0}
            {:alt, :right} -> {6, 0}
            {:alt, "l"} -> {6, 0}
            {:alt, :up} -> {0, -3}
            {:alt, "k"} -> {0, -3}
            {:alt, :down} -> {0, 3}
            {:alt, "j"} -> {0, 3}
          end

        pan_canvas(app, layout, vp_w, vp_h, dx, dy)

      _ ->
        app
    end
  end

  @doc "Pans Schema Graph viewport on mouse scroll."
  def scroll(%{schema_graph: %SchemaGraphState{} = sg} = app, graph_area, dir) do
    {vp_w, vp_h} = {max(10, graph_area.width - 2), max(4, graph_area.height - 2)}
    layout = current_layout(sg, vp_w)

    {dx, dy} =
      case dir do
        d when d in [:up, :scroll_up] -> {0, -3}
        d when d in [:down, :scroll_down] -> {0, 3}
        d when d in [:left, :scroll_left] -> {-6, 0}
        d when d in [:right, :scroll_right] -> {6, 0}
        _ -> {0, 0}
      end

    pan_canvas(app, layout, vp_w, vp_h, dx, dy)
  end

  @doc "Selects clicked card inside Schema Graph (or opens table if already selected)."
  def handle_click(%{schema_graph: %SchemaGraphState{} = sg} = app, x, y, graph_area) do
    app = Tabs.set_focus(app, :graph)

    if x <= graph_area.x or x >= graph_area.x + graph_area.width - 1 or
         y <= graph_area.y or y >= graph_area.y + graph_area.height - 1 do
      app
    else
      vp_w = max(10, graph_area.width - 2)
      vp_h = max(4, graph_area.height - 2)
      layout = current_layout(sg, vp_w)
      max_sx = max(0, layout.width - vp_w)
      max_sy = max(0, layout.height - vp_h)
      sx = max(0, min(max_sx, sg.scroll_x || 0))
      sy = max(0, min(max_sy, sg.scroll_y || 0))
      cx = x - graph_area.x - 1 + sx
      cy = y - graph_area.y - 1 + sy

      case GraphEngine.node_at(layout, cx, cy) do
        nil ->
          app

        hit_id when is_binary(hit_id) and hit_id == sg.selected_id ->
          open_selected_card(app, layout, sg)

        hit_id ->
          %{
            app
            | schema_graph: %{sg | selected_id: hit_id},
              status_message: selected_node_status(layout, hit_id)
          }
      end
    end
  end

  @doc "Builds layout for `SchemaGraphState` at `vp_w`."
  def current_layout(%SchemaGraphState{raw_graph: raw_graph, filter: filter}, vp_w) do
    GraphEngine.build_layout(raw_graph, vp_w, filter: filter || "")
  end

  defp update_filter(%{schema_graph: sg} = app, next_filter, active?) do
    {vp_w, _vp_h} = viewport_dims(app)
    layout = GraphEngine.build_layout(sg.raw_graph, vp_w, filter: next_filter)

    next_sel =
      if Enum.any?(layout.cards, &(&1.id == sg.selected_id)) do
        sg.selected_id
      else
        case layout.cards do
          [first | _] -> first.id
          [] -> nil
        end
      end

    %{
      app
      | schema_graph: %{
          sg
          | filter: next_filter,
            filter_active: active?,
            selected_id: next_sel,
            scroll_x: 0,
            scroll_y: 0
        }
    }
  end

  defp open_selected_card(app, layout, sg) do
    case Enum.find(layout.cards, &(&1.id == sg.selected_id)) do
      nil ->
        app

      card ->
        case StateHelpers.resolve_profile_by_id(sg.profile_id) do
          nil ->
            %{app | status_message: "⚠️ No database connection configured"}

          profile ->
            target_schema = if card.schema == "", do: nil, else: card.schema
            Grid.load_table_async(app, card.table, schema: target_schema, profile: profile)
        end
    end
  end

  defp pan_canvas(%{schema_graph: sg} = app, layout, vp_w, vp_h, dx, dy) do
    max_sx = max(0, layout.width - vp_w)
    max_sy = max(0, layout.height - vp_h)
    nx = max(0, min(max_sx, (sg.scroll_x || 0) + dx))
    ny = max(0, min(max_sy, (sg.scroll_y || 0) + dy))
    %{app | schema_graph: %{sg | scroll_x: nx, scroll_y: ny}}
  end

  defp viewport_dims(app) do
    layout = Layout.layout(Map.get(app, :window_size, {120, 40}), :graph_view)

    case Map.get(layout, :graph) do
      %{width: w, height: h} -> {max(10, w - 2), max(4, h - 2)}
      _ -> {80, 30}
    end
  end

  defp pick_initial_selected_id(%{nodes: []}, _selected_table, _selected_schema, _prev_id),
    do: nil

  defp pick_initial_selected_id(%{nodes: nodes}, selected_table, selected_schema, prev_id) do
    cond do
      is_binary(selected_table) ->
        match_node =
          if is_binary(selected_schema) and selected_schema != "" do
            Enum.find(nodes, &(&1.table == selected_table and &1.schema == selected_schema))
          end || Enum.find(nodes, &(&1.table == selected_table))

        case match_node do
          %{id: id} -> id
          nil -> hd(nodes).id
        end

      is_binary(prev_id) and Enum.any?(nodes, &(&1.id == prev_id)) ->
        prev_id

      true ->
        hd(nodes).id
    end
  end

  defp graph_summary_status(%{nodes: nodes, edges: edges}) do
    "📊 Schema Graph: #{length(nodes)} tables · #{length(edges)} FK edges · [enter] open · [e] edges · [/] filter · [esc] back"
  end

  defp selected_node_status(layout, id) do
    case Enum.find(layout.cards, &(&1.id == id)) do
      nil ->
        ""

      card ->
        out_edges = Enum.filter(layout.edges, &(&1.from == id))
        in_edges = Enum.filter(layout.edges, &(&1.to == id))

        fk_summary =
          case out_edges do
            [] -> ""
            list -> " · FK→ " <> Enum.map_join(Enum.take(list, 3), ", ", & &1.to_table)
          end

        "📊 #{card.table} (#{card.total_columns} cols · #{length(out_edges)} out / #{length(in_edges)} in FK#{fk_summary}) · [enter] open"
    end
  end

  defp normalize_dir("h"), do: :left
  defp normalize_dir("l"), do: :right
  defp normalize_dir("k"), do: :up
  defp normalize_dir("j"), do: :down
  defp normalize_dir(dir), do: dir
end
