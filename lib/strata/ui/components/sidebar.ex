defmodule Strata.UI.Components.Sidebar do
  @moduledoc """
  Sidebar component rendering connections and database schemas in a collapsible Tree View.
  """

  alias Strata.UI.Components.Sidebar.Queries
  alias Strata.UI.Handlers.{Grid, SchemaGraph, Tabs}
  alias Strata.UI.Handlers.Sidebar, as: SidebarHandler
  alias Strata.UI.StateHelpers

  defdelegate load_nodes(opts \\ []), to: Queries
  defdelegate idle_node(profile), to: Queries
  defdelegate loading_node(profile, opts \\ []), to: Queries
  defdelegate fetch_all_tree_nodes(profiles \\ nil), to: Queries
  defdelegate qualify_table(driver, table_name, schema), to: Queries

  defdelegate fetch_table_chunk(profile, table_name, offset, limit \\ 100, opts \\ []),
    to: Queries

  defdelegate fetch_table_count(profile, table_name, opts \\ []), to: Queries

  @doc """
  Flattens hierarchical tree nodes into visible flat items based on `expanded?` state.
  """
  @spec flatten_visible_nodes([map()], String.t() | nil, integer()) :: [map()]
  def flatten_visible_nodes(nodes, selected_id \\ nil, depth \\ 0) do
    Enum.flat_map(nodes, fn node ->
      id = Map.get(node, :id)
      label = Map.get(node, :label, "")
      type = Map.get(node, :type, :generic)
      children = Map.get(node, :children, [])
      expanded? = Map.get(node, :expanded?, false)
      has_children? = children != []

      item = %{
        id: id,
        label: label,
        type: type,
        depth: depth,
        expanded?: expanded?,
        has_children?: has_children?,
        child_count: length(children),
        schema: Map.get(node, :schema),
        environment: Map.get(node, :environment, :none),
        selected?: id == selected_id
      }

      if expanded? and has_children? do
        [item | flatten_visible_nodes(children, selected_id, depth + 1)]
      else
        [item]
      end
    end)
  end

  @doc """
  Returns the visible flattened list of tree nodes for `app`, applying `sidebar.filter` when present.
  """
  @spec visible_nodes(map()) :: [map()]
  def visible_nodes(app) when is_map(app) do
    sb = Map.get(app, :sidebar) || %Strata.UI.State.SidebarState{}
    filter = sb.filter || ""

    if String.trim(filter) == "" do
      flatten_visible_nodes(sb.nodes, sb.selected_id)
    else
      filtered = filter_tree_nodes(sb.nodes, String.downcase(String.trim(filter)))
      flatten_visible_nodes(filtered, sb.selected_id)
    end
  end

  defp filter_tree_nodes(nodes, needle) do
    Enum.flat_map(nodes, fn node ->
      label_match? = node |> Map.get(:label, "") |> String.downcase() |> String.contains?(needle)
      children = Map.get(node, :children, [])
      filtered_children = filter_tree_nodes(children, needle)

      cond do
        filtered_children != [] ->
          [Map.merge(node, %{expanded?: true, children: filtered_children})]

        label_match? ->
          [node]

        true ->
          []
      end
    end)
  end

  @doc """
  Handles navigation keys in tree view (:up, :down, :right, :left, :enter).
  """
  def handle_key(%{sidebar: %{selected_id: sel_id} = sb} = app, key) do
    visible = visible_nodes(app)

    case key do
      :down ->
        next_node = get_neighbor(visible, sel_id, 1)

        if next_node do
          new_idx = Enum.find_index(visible, &(&1.id == next_node.id)) || 0
          viewport_h = sidebar_viewport_h(app)
          offset = sb.scroll_offset || 0
          new_offset = ensure_visible(offset, new_idx, viewport_h, length(visible))
          %{app | sidebar: %{sb | selected_id: next_node.id, scroll_offset: new_offset}}
        else
          app
        end

      :up ->
        prev_node = get_neighbor(visible, sel_id, -1)

        if prev_node do
          new_idx = Enum.find_index(visible, &(&1.id == prev_node.id)) || 0
          viewport_h = sidebar_viewport_h(app)
          offset = sb.scroll_offset || 0
          new_offset = ensure_visible(offset, new_idx, viewport_h, length(visible))
          %{app | sidebar: %{sb | selected_id: prev_node.id, scroll_offset: new_offset}}
        else
          app
        end

      :right ->
        selected_item = Enum.find(visible, &(&1.id == sel_id))

        cond do
          (selected_item && selected_item.has_children? == true) and
              selected_item.expanded? != true ->
            update_node_expanded(app, sel_id, true)

          true ->
            Tabs.set_focus(app, :datagrid)
        end

      :left ->
        selected_item = Enum.find(visible, &(&1.id == sel_id))

        cond do
          (selected_item && selected_item.expanded?) and selected_item.has_children? ->
            update_node_expanded(app, sel_id, false)

          selected_item && selected_item.depth > 0 ->
            sel_idx = Enum.find_index(visible, &(&1.id == sel_id)) || 0

            parent_node =
              visible
              |> Enum.take(sel_idx)
              |> Enum.reverse()
              |> Enum.find(fn n -> n.depth < selected_item.depth end)

            if parent_node do
              new_idx = Enum.find_index(visible, &(&1.id == parent_node.id)) || 0
              viewport_h = sidebar_viewport_h(app)
              offset = sb.scroll_offset || 0
              new_offset = ensure_visible(offset, new_idx, viewport_h, length(visible))
              %{app | sidebar: %{sb | selected_id: parent_node.id, scroll_offset: new_offset}}
            else
              app
            end

          true ->
            app
        end

      k when k in [:enter, :space, " "] ->
        selected_item = Enum.find(visible, &(&1.id == sel_id))

        if selected_item && selected_item.type in [:table, :view] do
          load_table_data(app, selected_item.label)
        else
          toggle_node_expanded(app, sel_id)
        end

      "r" ->
        SidebarHandler.refresh_sidebar_selection(app, &Grid.load_table_async/3)

      "u" ->
        SidebarHandler.disconnect_selected_connection(app)

      "c" ->
        collapse_all_nodes(app)

      "o" ->
        expand_all_nodes(app)

      "a" ->
        StateHelpers.push_modal(app, Strata.UI.Components.ConnectionModal.new())

      "e" ->
        case resolve_profile_for_selection(app) do
          nil ->
            %{app | status_message: "No connection selected to edit"}

          profile ->
            StateHelpers.push_modal(
              app,
              Strata.UI.Components.ConnectionModal.new(profile: profile)
            )
        end

      "i" ->
        Strata.UI.Handlers.ModalActions.open_connection_info_modal(app)

      "y" ->
        copy_selected_connection_uri(app)

      "p" ->
        duplicate_selected_connection(app)

      "d" ->
        delete_selected_connection(app)

      "g" ->
        SchemaGraph.open_schema_graph(app)

      "/" ->
        put_in(app.sidebar.filter_active, true)

      _other ->
        app
    end
  end

  defp copy_selected_connection_uri(app) do
    case resolve_profile_for_selection(app) do
      nil ->
        %{app | status_message: "No connection selected to copy"}

      profile ->
        uri = Strata.UI.Components.ConnectionURI.format_uri(profile, include_password?: false)

        case Strata.Clipboard.copy(uri) do
          :ok ->
            %{
              app
              | status_message:
                  "📋 Copied URI for '#{profile.name}' (press [i] for full info / password)"
            }

          {:error, _} ->
            %{app | status_message: "📋 Copy failed (no OS clipboard tool)"}
        end
    end
  end

  defp duplicate_selected_connection(app) do
    case resolve_profile_for_selection(app) do
      nil ->
        %{app | status_message: "No connection selected to duplicate"}

      profile ->
        modal =
          Strata.UI.Components.ConnectionModal.new(
            profile: profile,
            id: nil,
            name: "#{profile.name} (Copy)",
            focused_field: :name,
            status_message: "📋 Duplicated '#{profile.name}' — edit and press ctrl+s to save"
          )

        StateHelpers.push_modal(app, modal)
    end
  end

  defp delete_selected_connection(app) do
    sel_id = app.sidebar.selected_id

    profile =
      try do
        Strata.ConfigStore.list_profiles()
        |> Enum.find(&(&1.id == sel_id))
      catch
        _, _ -> nil
      end

    if profile do
      modal = Strata.UI.Components.ConfirmDeleteModal.new(profile)
      StateHelpers.push_modal(app, modal)
    else
      %{app | status_message: "Select a connection node to delete"}
    end
  end

  @doc """
  Executes actual deletion of connection `profile_id` after user confirmation.
  """
  def delete_connection_by_id(app, profile_id) when is_binary(profile_id) do
    profile =
      try do
        Strata.ConfigStore.get_profile(profile_id)
      catch
        _, _ -> nil
      end

    _ = Strata.ConnectionSupervisor.stop_worker(profile_id)
    _ = Strata.DataStore.invalidate_connection_cache(profile_id)

    try do
      Strata.ConfigStore.delete_profile(profile_id)
    catch
      _, _ -> :ok
    end

    nodes = load_nodes()

    first_id =
      case List.first(nodes) do
        nil -> nil
        n -> n.id
      end

    name = (profile && profile.name) || profile_id

    %{
      app
      | sidebar: %{app.sidebar | nodes: nodes, selected_id: first_id},
        status_message: "🗑️ Deleted connection '#{name}'"
    }
  end

  @doc """
  Resolves `{profile, schema}` for the selected tree node.
  """
  def resolve_selection_context(app) do
    profile = resolve_profile_for_selection(app)
    node = find_node_by_id(app.sidebar.nodes, app.sidebar.selected_id)
    schema = if node, do: Map.get(node, :schema), else: nil
    {profile, schema}
  end

  defp find_node_by_id([], _id), do: nil
  defp find_node_by_id(_nodes, nil), do: nil

  defp find_node_by_id([node | rest], id) do
    if node.id == id do
      node
    else
      find_node_by_id(Map.get(node, :children, []), id) || find_node_by_id(rest, id)
    end
  end

  @doc """
  Resolves matching `ConnectionProfile` for the selected tree node.
  """
  def resolve_profile_for_selection(app) do
    sel_id = app.sidebar.selected_id

    if sel_id in ["no_conn_prompt", "add_conn_hint"] do
      nil
    else
      profiles =
        try do
          Strata.ConfigStore.list_profiles()
        catch
          _, _ -> []
        end

      Enum.find(profiles, &(&1.id == sel_id)) ||
        Enum.find(profiles, fn p -> sel_id && String.starts_with?(sel_id, p.id) end) ||
        List.first(profiles)
    end
  end

  @doc """
  Loads inspect data for selected table, auto-focuses DataGrid, and switches to Table View.
  Reads from ETS DataStore cache first (scoped by `{profile_id, schema, table}`),
  otherwise queries the persistent connection worker and caches the result.
  """
  def load_table_data(app, table_name, opts \\ []) do
    Grid.load_table_async(app, table_name, opts)
  end

  @doc """
  Collapses all expandable tree nodes in sidebar.
  """
  def collapse_all_nodes(%{sidebar: %{nodes: nodes} = sb} = app) do
    updated = map_all_nodes(nodes, fn n -> Map.put(n, :expanded?, false) end)
    %{app | sidebar: %{sb | nodes: updated, scroll_offset: 0}}
  end

  @doc """
  Expands/explores all expandable tree nodes in sidebar.
  """
  def expand_all_nodes(%{sidebar: %{nodes: nodes} = sb} = app) do
    updated = map_all_nodes(nodes, fn n -> Map.put(n, :expanded?, true) end)
    %{app | sidebar: %{sb | nodes: updated}}
  end

  defp map_all_nodes(nodes, func) do
    Enum.map(nodes, fn node ->
      node = func.(node)
      children = Map.get(node, :children, [])

      if children != [] do
        Map.put(node, :children, map_all_nodes(children, func))
      else
        node
      end
    end)
  end

  defp get_neighbor([], _sel_id, _delta), do: nil

  defp get_neighbor(visible, nil, _delta) do
    List.first(visible)
  end

  defp get_neighbor(visible, sel_id, delta) do
    idx = Enum.find_index(visible, &(&1.id == sel_id))

    case idx do
      nil -> List.first(visible)
      i -> Enum.at(visible, max(0, min(length(visible) - 1, i + delta)))
    end
  end

  defp update_node_expanded(%{sidebar: %{nodes: nodes} = sb} = app, target_id, expanded?)
       when is_binary(target_id) do
    updated_nodes = map_tree(nodes, target_id, fn n -> Map.put(n, :expanded?, expanded?) end)
    %{app | sidebar: %{sb | nodes: updated_nodes}}
  end

  defp update_node_expanded(app, _target_id, _expanded?), do: app

  defp toggle_node_expanded(%{sidebar: %{nodes: nodes} = sb} = app, target_id)
       when is_binary(target_id) do
    updated_nodes =
      map_tree(nodes, target_id, fn n ->
        Map.update(n, :expanded?, true, &(not &1))
      end)

    %{app | sidebar: %{sb | nodes: updated_nodes}}
  end

  defp toggle_node_expanded(app, _target_id), do: app

  defp map_tree(nodes, target_id, func) do
    Enum.map(nodes, fn node ->
      node =
        if node.id == target_id do
          func.(node)
        else
          node
        end

      children = Map.get(node, :children, [])

      if children != [] do
        Map.put(node, :children, map_tree(children, target_id, func))
      else
        node
      end
    end)
  end

  defp sidebar_viewport_h(app) do
    {_w, h} = Map.get(app, :window_size, {120, 40})
    footer_height = 1
    content_height = max(1, h - footer_height)
    # sidebar viewport = content_height - 2 (top + bottom borders)
    max(1, content_height - 2)
  end

  defp ensure_visible(current_offset, selected_idx, viewport_h, total) do
    max_offset = max(0, total - viewport_h)

    cond do
      selected_idx < current_offset ->
        max(0, selected_idx)

      selected_idx >= current_offset + viewport_h ->
        min(selected_idx - viewport_h + 1, max_offset)

      true ->
        min(current_offset, max_offset)
    end
  end
end
