defmodule Strata.UI.Handlers.Sidebar do
  @moduledoc """
  State and async handlers for the left Sidebar connection/schema tree.
  """

  alias Strata.UI.Components.{ConfirmModal, Sidebar}
  alias Strata.UI.StateHelpers

  @doc "Refreshes the selected sidebar connection schema or reloads the selected table/view."
  def refresh_sidebar_selection(state, load_table_fn) when is_function(load_table_fn, 3) do
    visible = Sidebar.visible_nodes(state)
    selected_item = Enum.find(visible, &(&1.id == state.sidebar.selected_id))

    if selected_item && selected_item.type in [:table, :view] do
      {profile, schema} = Sidebar.resolve_selection_context(state)
      profile_id = profile && profile.id

      existing_tab =
        StateHelpers.find_table_tab(state.tabs, profile_id, schema, selected_item.label)

      {staged_count, inline_editing?} = StateHelpers.dirty_state_for_tab(state, existing_tab)

      if staged_count > 0 or inline_editing? do
        modal =
          ConfirmModal.new(
            kind: :refresh_dirty_table,
            tab_id: existing_tab && existing_tab.id,
            tab_name: selected_item.label,
            dirty_count: staged_count,
            inline_editing?: inline_editing?,
            can_commit?: true,
            focused_field: :cancel_button
          )

        StateHelpers.push_modal(put_in(state.sidebar.filter_active, false), modal)
      else
        load_table_fn.(put_in(state.sidebar.filter_active, false), selected_item.label,
          refresh: true
        )
      end
    else
      refresh_selected_connection_schema_async(state)
    end
  end

  @doc "Stops the ConnectionWorker for the currently selected profile and resets its tree node."
  def disconnect_selected_connection(state) do
    case Sidebar.resolve_profile_for_selection(state) do
      nil ->
        %{state | status_message: "No database connection selected"}

      profile ->
        _ = Strata.ConnectionSupervisor.stop_worker(profile.id)

        updated_nodes =
          Enum.map(state.sidebar.nodes, fn node ->
            if node.id == profile.id, do: Sidebar.idle_node(profile), else: node
          end)

        selected_id =
          if is_binary(state.sidebar.selected_id) and
               String.starts_with?(state.sidebar.selected_id, profile.id) do
            profile.id
          else
            state.sidebar.selected_id
          end

        statuses = Map.delete(state.connection_statuses, profile.id)
        req_ids = Map.delete(Map.get(state, :schema_request_ids, %{}), profile.id)

        %{
          state
          | sidebar: %{state.sidebar | nodes: updated_nodes, selected_id: selected_id},
            connection_statuses: statuses,
            schema_request_ids: req_ids,
            status_message: "🔌 Disconnected '#{profile.name}'"
        }
    end
  end

  @doc "Handles `:right` key in Sidebar, triggering on-demand connection when on an idle node."
  def handle_sidebar_right_async(state) do
    visible = Sidebar.visible_nodes(state)
    selected_item = Enum.find(visible, &(&1.id == state.sidebar.selected_id))

    if unconnected_sidebar_item?(state, selected_item) do
      {:noreply, refresh_selected_connection_schema_async(state)}
    else
      {:noreply, Sidebar.handle_key(state, :right)}
    end
  end

  @doc "Handles connection/table action keys (`r`, `enter`, `space`) in Sidebar."
  def handle_sidebar_action_async(state, key, load_table_fn) when is_function(load_table_fn, 3) do
    visible = Sidebar.visible_nodes(state)
    selected_item = Enum.find(visible, &(&1.id == state.sidebar.selected_id))

    cond do
      key == "r" ->
        {:noreply, refresh_sidebar_selection(state, load_table_fn)}

      key in [:enter, :space, " "] and unconnected_sidebar_item?(state, selected_item) ->
        {:noreply, refresh_selected_connection_schema_async(state)}

      selected_item && selected_item.type in [:table, :view] ->
        {:noreply,
         load_table_fn.(put_in(state.sidebar.filter_active, false), selected_item.label,
           refresh: false
         )}

      true ->
        {:noreply, Sidebar.handle_key(state, key)}
    end
  end

  @doc "Handles incremental typing inside the Sidebar filter input."
  def handle_sidebar_filter_key(state, key, load_table_fn) when is_function(load_table_fn, 3) do
    sb = state.sidebar

    case key do
      :esc ->
        %{state | sidebar: %{sb | filter: "", filter_active: false, scroll_offset: 0}}

      :backspace ->
        curr = sb.filter || ""
        next = String.slice(curr, 0, max(0, String.length(curr) - 1))
        sync_sidebar_filter_selection(%{state | sidebar: %{sb | filter: next, scroll_offset: 0}})

      dir when dir in [:up, :down] ->
        Sidebar.handle_key(put_in(state.sidebar.filter_active, false), dir)
        |> put_in([:sidebar, :filter_active], true)

      :enter ->
        visible = Sidebar.visible_nodes(state)
        selected = Enum.find(visible, &(&1.id == sb.selected_id))

        target =
          if selected && selected.type in [:table, :view],
            do: selected,
            else: Enum.find(visible, &(&1.type in [:table, :view]))

        if target do
          %{state | sidebar: %{sb | selected_id: target.id, filter_active: false}}
          |> load_table_fn.(target.label, [])
        else
          conn_target =
            if unconnected_sidebar_item?(state, selected),
              do: selected,
              else: Enum.find(visible, &unconnected_sidebar_item?(state, &1))

          cleared = put_in(state.sidebar.filter_active, false)

          if conn_target do
            cleared
            |> put_in([:sidebar, :selected_id], conn_target.id)
            |> refresh_selected_connection_schema_async()
          else
            cleared
          end
        end

      k when is_binary(k) ->
        if String.length(k) == 1 do
          next = (sb.filter || "") <> k

          sync_sidebar_filter_selection(%{
            state
            | sidebar: %{sb | filter: next, scroll_offset: 0}
          })
        else
          state
        end

      _ ->
        state
    end
  end

  defp sync_sidebar_filter_selection(state) do
    visible = Sidebar.visible_nodes(state)
    next_sel = Enum.find(visible, &(&1.type in [:table, :view])) || List.first(visible)
    put_in(state.sidebar.selected_id, (next_sel && next_sel.id) || state.sidebar.selected_id)
  end

  @doc "Starts asynchronous schema loading tasks for auto-connect profiles."
  def start_schema_stream_tasks(state, []), do: state

  def start_schema_stream_tasks(state, profiles) do
    caller = self()
    all_profiles = StateHelpers.safe_list_profiles()
    default_expanded? = length(all_profiles) <= 1

    base_req_ids = Map.get(state, :schema_request_ids, %{})

    {updated_nodes, updated_statuses, updated_req_ids} =
      Enum.reduce(
        profiles,
        {state.sidebar.nodes, state.connection_statuses, base_req_ids},
        fn profile, {nodes_acc, statuses_acc, req_acc} ->
          loading = Sidebar.loading_node(profile, expanded?: default_expanded?)
          req_id = make_ref()

          Strata.TaskRunner.start(fn ->
            node = Strata.SchemaInspector.fetch_tree_nodes(profile, expanded?: default_expanded?)
            send(caller, {:connection_schema_loaded, req_id, profile.id, node})
          end)

          {upsert_connection_node(nodes_acc, profile.id, loading),
           Map.put(statuses_acc, profile.id, :connecting), Map.put(req_acc, profile.id, req_id)}
        end
      )

    %{
      state
      | sidebar: %{state.sidebar | nodes: updated_nodes},
        connection_statuses: updated_statuses,
        schema_request_ids: updated_req_ids
    }
  end

  @doc "Reconciles sidebar connection nodes after profiles are saved/edited/deleted."
  def reconcile_sidebar_profiles(_existing_nodes, []), do: Sidebar.load_nodes()

  def reconcile_sidebar_profiles(existing_nodes, profiles) do
    existing_by_id =
      existing_nodes
      |> Enum.reject(&(&1.id == "no_conn_prompt"))
      |> Map.new(&{&1.id, &1})

    Enum.map(profiles, fn profile ->
      env = Strata.Core.ConnectionEnv.get(profile)

      case Map.get(existing_by_id, profile.id) do
        nil ->
          Sidebar.idle_node(profile)

        existing ->
          existing
          |> Map.put(:label, Strata.SchemaInspector.connection_label(profile))
          |> Map.put(:environment, env)
      end
    end)
  end

  @doc "Refreshes schema for the currently selected connection."
  def refresh_selected_connection_schema_async(state) do
    case Sidebar.resolve_profile_for_selection(state) do
      nil -> %{state | status_message: "No database connection selected"}
      profile -> refresh_connection_schema_async(state, profile)
    end
  end

  @doc "Invalidates cache and reloads schema tree asynchronously for `profile`."
  def refresh_connection_schema_async(state, profile) do
    Strata.DataStore.invalidate_connection_cache(profile.id)
    caller = self()

    updated_nodes =
      if connection_node_placeholder?(state.sidebar.nodes, profile.id) or
           not Enum.any?(state.sidebar.nodes, &(&1.id == profile.id)) do
        upsert_connection_node(
          state.sidebar.nodes,
          profile.id,
          Sidebar.loading_node(profile, expanded?: true)
        )
      else
        state.sidebar.nodes
      end

    updated_statuses = Map.put(state.connection_statuses, profile.id, :connecting)
    req_id = make_ref()
    updated_req_ids = Map.put(Map.get(state, :schema_request_ids, %{}), profile.id, req_id)

    Strata.TaskRunner.start(fn ->
      node = Strata.SchemaInspector.fetch_tree_nodes(profile, expanded?: true)
      send(caller, {:connection_schema_loaded, req_id, profile.id, node})
    end)

    %{
      state
      | sidebar: %{state.sidebar | nodes: updated_nodes},
        connection_statuses: updated_statuses,
        schema_request_ids: updated_req_ids,
        status_message: "⏳ Connecting & loading schema for '#{profile.name}'..."
    }
  end

  @doc "Applies `:connection_schema_loaded` only when `req_id` matches the active request token."
  def handle_schema_loaded(state, req_id, profile_id, new_node) do
    if Map.get(Map.get(state, :schema_request_ids, %{}), profile_id) == req_id do
      cleared =
        Map.put(state, :schema_request_ids, Map.delete(state.schema_request_ids, profile_id))

      {:apply, handle_schema_loaded(cleared, profile_id, new_node)}
    else
      :stale
    end
  end

  @doc "Applies `:connection_schema_loaded` message to sidebar state and triggers column prefetch."
  def handle_schema_loaded(state, profile_id, new_node) do
    updated_nodes = upsert_connection_node(state.sidebar.nodes, profile_id, new_node)

    first_id =
      case List.first(updated_nodes) do
        nil -> state.sidebar.selected_id
        n -> state.sidebar.selected_id || n.id
      end

    offline_reason = offline_node_message(new_node)
    offline? = offline_reason != nil

    updated_statuses =
      Map.put(
        state.connection_statuses,
        profile_id,
        if(offline?, do: :disconnected, else: :connected)
      )

    updated_status_msg =
      if String.starts_with?(to_string(state.status_message || ""), "⏳ ") do
        if offline? do
          "❌ #{Map.get(new_node, :label, profile_id)}: #{offline_reason}"
        else
          "✅ Connected '#{Map.get(new_node, :label, profile_id)}'"
        end
      else
        state.status_message
      end

    if not offline? and Map.get(state, :terminal, false) do
      caller = self()

      Strata.TaskRunner.start(fn ->
        profile = StateHelpers.resolve_profile_by_id(profile_id)

        if match?(%Strata.ConnectionProfile{}, profile) do
          res = Strata.SchemaInspector.fetch_all_columns(profile)
          send(caller, {:columns_prefetched, profile_id, res})
        end
      end)
    end

    %{
      state
      | sidebar: %{state.sidebar | nodes: updated_nodes, selected_id: first_id},
        connection_statuses: updated_statuses,
        status_message: updated_status_msg
    }
  end

  @doc "Applies `:profiles_updated` PubSub broadcast."
  def handle_profiles_updated(state, profiles) do
    nodes = reconcile_sidebar_profiles(state.sidebar.nodes, profiles)

    first_id =
      case List.first(nodes) do
        nil -> nil
        n -> n.id
      end

    prev_sel = state.sidebar.selected_id

    sel_id =
      if prev_sel &&
           Enum.any?(
             Sidebar.flatten_visible_nodes(nodes, prev_sel),
             &(&1.id == prev_sel)
           ) do
        prev_sel
      else
        first_id
      end

    %{state | sidebar: %{state.sidebar | nodes: nodes, selected_id: sel_id}}
  end

  @doc "Returns true if `selected_item` represents an idle/offline/loading connection node."
  def unconnected_sidebar_item?(_state, nil), do: false

  def unconnected_sidebar_item?(state, selected_item) do
    id = Map.get(selected_item, :id)

    placeholder_child? =
      is_binary(id) and
        (String.ends_with?(id, "_idle") or String.ends_with?(id, "_status") or
           String.ends_with?(id, "_loading"))

    placeholder_conn? =
      selected_item.type == :connection and
        connection_node_placeholder?(state.sidebar.nodes, id)

    placeholder_child? or placeholder_conn?
  end

  @doc "Returns true if the connection node is currently in an idle state."
  def idle_connection_node?(nodes, profile_id) when is_binary(profile_id) do
    case Enum.find(nodes, &(&1.id == profile_id)) do
      %{children: [%{id: child_id}]} -> String.ends_with?(to_string(child_id), "_idle")
      _ -> false
    end
  end

  def idle_connection_node?(_nodes, _profile_id), do: false

  @doc "Clamps sidebar scroll offset so `selected_idx` stays visible inside `viewport_h`."
  def clamp_sidebar_offset(current_offset, selected_idx, viewport_h, total) do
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

  defp connection_node_placeholder?(nodes, profile_id) when is_binary(profile_id) do
    case Enum.find(nodes, &(&1.id == profile_id)) do
      %{children: [%{id: child_id}]} ->
        String.ends_with?(to_string(child_id), "_idle") or
          String.ends_with?(to_string(child_id), "_status")

      _ ->
        false
    end
  end

  defp connection_node_placeholder?(_nodes, _profile_id), do: false

  defp offline_node_message(new_node) do
    node_label = to_string(Map.get(new_node, :label, ""))

    if String.contains?(node_label, "(Offline") do
      node_label
    else
      new_node
      |> Map.get(:children, [])
      |> Enum.find_value(fn child ->
        lbl = to_string(Map.get(child, :label, ""))
        if String.contains?(lbl, "(Offline"), do: lbl, else: nil
      end)
    end
  end

  defp upsert_connection_node(nodes, profile_id, new_node) do
    case Enum.split_with(nodes, &(&1.id == profile_id)) do
      {[], _} ->
        filtered = Enum.reject(nodes, &(&1.id == "no_conn_prompt"))
        filtered ++ [new_node]

      {[existing | _], _rest} ->
        preserved = preserve_tree_expansion(existing, new_node)
        Enum.map(nodes, fn n -> if n.id == profile_id, do: preserved, else: n end)
    end
  end

  defp preserve_tree_expansion(old_node, new_node) do
    old_loading? =
      case Map.get(old_node, :children, []) do
        [%{id: id} | _] -> String.ends_with?(to_string(id), "_loading")
        _ -> false
      end

    exp? =
      if old_loading?,
        do: Map.get(new_node, :expanded?, true),
        else: Map.get(old_node, :expanded?, Map.get(new_node, :expanded?, true))

    old_children_by_id = Map.new(Map.get(old_node, :children, []), &{&1.id, &1})

    updated_children =
      Enum.map(Map.get(new_node, :children, []), fn child ->
        case Map.get(old_children_by_id, child.id) do
          nil ->
            child

          old_child ->
            if Map.has_key?(child, :expanded?) do
              Map.put(
                child,
                :expanded?,
                Map.get(old_child, :expanded?, Map.get(child, :expanded?, false))
              )
            else
              child
            end
        end
      end)

    new_node
    |> Map.put(:expanded?, exp?)
    |> Map.put(:children, updated_children)
  end
end
