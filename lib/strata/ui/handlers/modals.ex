defmodule Strata.UI.Handlers.Modals do
  @moduledoc """
  Handlers for modal overlays, dropdowns, connection/AI CLI tests, self-update checks,
  confirm-commit flows, and the context-aware Actions Menu.
  """

  alias Strata.UI.Components.{
    ActionsModal,
    AISettingsModal,
    ConfirmModal,
    ConnectionInfoModal,
    ConnectionModal,
    DataGrid,
    ExportModal,
    FanoutPickerModal,
    QueryHistoryModal,
    SaveBookmarkModal,
    Sidebar,
    SQLTabPickerModal,
    UpdateModal
  }

  alias Strata.UI.Handlers.{Grid, ModalActions, Tabs}
  alias Strata.UI.Handlers.Sidebar, as: SidebarHandler

  alias Strata.UI.{Renderer, StateHelpers}

  defdelegate open_actions_modal(app), to: ModalActions
  defdelegate open_connection_info_modal(app), to: ModalActions
  defdelegate probe_connection_info_async(state), to: ModalActions
  defdelegate handle_connection_info_probed(state, profile_id, res), to: ModalActions
  defdelegate open_update_modal(app), to: ModalActions
  defdelegate open_query_history_modal(app, opts \\ []), to: ModalActions
  defdelegate open_save_bookmark_modal(app), to: ModalActions
  defdelegate open_fanout_picker_modal(app, opts \\ []), to: ModalActions
  defdelegate check_updates_async(state, opts \\ []), to: ModalActions
  defdelegate install_update_async(state, opts \\ []), to: ModalActions
  defdelegate test_connection_async(state), to: ModalActions
  defdelegate test_ai_cli_async(state), to: ModalActions
  defdelegate maybe_start_background_update_check(state, env), to: ModalActions
  defdelegate handle_connection_test_finished(state, res), to: ModalActions
  defdelegate handle_ai_cli_test_finished(state, res), to: ModalActions
  defdelegate handle_startup_update_check(state, res), to: ModalActions
  defdelegate handle_update_check_finished(state, res), to: ModalActions
  defdelegate handle_update_install_finished(state, res), to: ModalActions
  defdelegate execute_actions_modal_item(app, action_id, key_dispatch_fn), to: ModalActions

  # --- Keyboard & Mouse Dispatch ---

  @doc "Handles keys inside an open modal select dropdown."
  def handle_modal_dropdown_key(app, top, rest, dd, key) do
    dd_data = Renderer.modal_dropdown_data(app, app.window_size)
    items = (dd_data && dd_data.items) || []
    count = length(items)
    cur_idx = if dd_data, do: dd_data.selected_index, else: 0

    case key do
      :esc ->
        %{app | modal_dropdown: nil}

      k when k == :enter or (k in [:space, " "] and dd.search == "") ->
        case Enum.at(items, cur_idx) do
          %{value: val} -> apply_modal_dropdown_choice(app, top, rest, dd.field, val)
          nil -> %{app | modal_dropdown: nil}
        end

      k when k in [:space, " "] ->
        %{app | modal_dropdown: %{dd | search: dd.search <> " ", index: 0}}

      k when k in [:down, :tab] ->
        next_idx = if count > 0, do: rem(cur_idx + 1, count), else: 0
        %{app | modal_dropdown: %{dd | index: next_idx}}

      k when k in [:up, :shift_tab] ->
        prev_idx = if count > 0, do: rem(cur_idx - 1 + count, count), else: 0
        %{app | modal_dropdown: %{dd | index: prev_idx}}

      :backspace ->
        len = String.length(dd.search)

        %{
          app
          | modal_dropdown: %{dd | search: String.slice(dd.search, 0, max(0, len - 1)), index: 0}
        }

      k when is_binary(k) ->
        if String.printable?(k) do
          %{app | modal_dropdown: %{dd | search: dd.search <> k, index: 0}}
        else
          app
        end

      _ ->
        app
    end
  end

  @doc "Dispatches keys to the top modal (opening dropdown if focused on a `:select` field)."
  def handle_top_modal_key(app, top, rest, key, opts \\ []) do
    async? = Keyword.get(opts, :async, false)

    cond do
      async? and match?(%ConnectionModal{focused_field: :test_button}, top) and
          key in [:enter, :space, " "] ->
        ModalActions.test_connection_async(app)

      async? and match?(%AISettingsModal{focused_field: :test_button}, top) and
          key in [:enter, :space, " "] ->
        ModalActions.test_ai_cli_async(app)

      key in [:enter, :space, " "] and select_field_focused?(app, top) ->
        open_modal_dropdown(app, top, top.focused_field)

      true ->
        handle_modal_key_dispatch(app, top, rest, key)
    end
  end

  @doc "Handles mouse click inside the active modal overlay."
  def handle_modal_click(%{modals: [top | rest]} = app, x, y, modal_area, key_dispatch_fn) do
    rel_y = y - modal_area.y - 1

    cond do
      rel_y >= 0 and match?(%{items: _}, Strata.UI.Modal.list_spec(top)) ->
        handle_list_modal_click(app, top, rest, rel_y, modal_area, key_dispatch_fn)

      rel_y >= 0 and Strata.UI.Modal.form_modal?(top) ->
        handle_form_modal_click(app, top, rest, x, rel_y, modal_area, key_dispatch_fn)

      match?(%{type: :confirm_delete_connection}, top) and rel_y == 5 ->
        rel_x = x - modal_area.x - 1
        inner_w = max(2, modal_area.width - 2)

        if rel_x < div(inner_w, 2) do
          key_dispatch_fn.(app, "y")
        else
          key_dispatch_fn.(app, :esc)
        end

      true ->
        app
    end
  end

  defp handle_list_modal_click(app, top, rest, rel_y, modal_area, key_dispatch_fn) do
    %{items: items, selected_index: sel_idx} = Strata.UI.Modal.list_spec(top)
    idx = Strata.UI.Modal.clicked_list_index(sel_idx, rel_y, modal_area)
    item = if is_integer(idx), do: Enum.at(items, idx), else: nil

    case {top, item} do
      {_, nil} ->
        app

      {%SQLTabPickerModal{}, %{kind: :new_blank}} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        Tabs.open_tab(app)

      {%SQLTabPickerModal{}, %{kind: :closed_tab, tab: closed_tab}} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        Tabs.reopen_closed_tab(app, closed_tab)

      {%QueryHistoryModal{}, %{entry: entry}} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        ModalActions.open_history_entry(app, entry)

      {%FanoutPickerModal{}, %{id: _id}} ->
        toggled = FanoutPickerModal.handle_key(%{top | selected_index: idx}, :space)
        %{app | modals: [toggled | rest]}

      {%ActionsModal{}, %{id: action_id}} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        execute_actions_modal_item(app, action_id, key_dispatch_fn)

      _ ->
        app
    end
  end

  @doc "Applies a dropdown choice to a struct modal."
  def apply_modal_dropdown_choice(app, top, rest, field, value) when is_struct(top) do
    mod = top.__struct__

    updated_top =
      if Code.ensure_loaded?(mod) and function_exported?(mod, :apply_dropdown_selection, 3) do
        mod.apply_dropdown_selection(top, field, value)
      else
        top
      end

    %{app | modals: [updated_top | rest], modal_dropdown: nil}
  end

  defp handle_modal_key_dispatch(app, %{type: :confirm_delete_connection} = top, rest, :esc) do
    dispatch_by_modal_type(app, top, rest, :esc)
  end

  defp handle_modal_key_dispatch(app, top, rest, key) do
    case key do
      :esc when not is_struct(top, SQLTabPickerModal) ->
        {_popped, app} = StateHelpers.pop_modal(app)
        if is_struct(top, ConfirmModal), do: %{app | pending_commit_action: nil}, else: app

      _ ->
        dispatch_by_modal_type(app, top, rest, key)
    end
  end

  defp dispatch_by_modal_type(app, %SQLTabPickerModal{} = top, rest, key) do
    case SQLTabPickerModal.handle_key(top, key) do
      {:new_blank, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        Tabs.open_tab(app)

      {:reopen, closed_tab, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        Tabs.reopen_closed_tab(app, closed_tab)

      {:delete_closed, closed_id, updated_modal} ->
        remaining_closed =
          Enum.reject(app.closed_tabs || [], &(Map.get(&1, :id) == closed_id))

        %{app | closed_tabs: remaining_closed, modals: [updated_modal | rest]}
        |> StateHelpers.save_workspace_async()

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %SQLTabPickerModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %QueryHistoryModal{} = top, rest, key) do
    case QueryHistoryModal.handle_key(top, key) do
      {:open, entry, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        ModalActions.open_history_entry(app, entry)

      {:toggle_saved, id, modal} ->
        if Process.whereis(Strata.QueryHistoryStore) do
          _ = Strata.QueryHistoryStore.toggle_saved(id)
        end

        %{app | modals: [QueryHistoryModal.reload(modal) | rest]}

      {:delete, id, modal} ->
        if Process.whereis(Strata.QueryHistoryStore) do
          _ = Strata.QueryHistoryStore.delete_entry(id)
        end

        %{app | modals: [QueryHistoryModal.reload(modal) | rest]}

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %QueryHistoryModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %SaveBookmarkModal{} = top, rest, key) do
    case SaveBookmarkModal.handle_key(top, key) do
      {:save, modal} ->
        {_popped, popped_app} = StateHelpers.pop_modal(app)

        Grid.save_current_sql_bookmark(popped_app,
          title: modal.title,
          sql: modal.sql,
          profile_id: modal.profile_id,
          profile_name: modal.profile_name
        )

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %SaveBookmarkModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %FanoutPickerModal{} = top, rest, key) do
    case FanoutPickerModal.handle_key(top, key) do
      {:run, selected_profiles, _modal} ->
        {_popped, popped_app} = StateHelpers.pop_modal(app)
        Grid.fanout_active_sql(popped_app, profiles: selected_profiles)

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %FanoutPickerModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %ActionsModal{} = top, rest, key) do
    case ActionsModal.handle_key(top, key) do
      {:execute, action_id, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        execute_actions_modal_item(app, action_id, &Strata.UI.Handlers.Input.handle_key/2)

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %ActionsModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %ConnectionModal{} = top, rest, key) do
    case ConnectionModal.handle_key(top, key) do
      {:save, modal} ->
        profile = ConnectionModal.to_profile(modal)
        is_new? = is_nil(modal.id)
        was_connected? = match?({:ok, _}, Strata.ConnectionSupervisor.lookup_worker(profile.id))

        _ = Strata.ConnectionSupervisor.stop_worker(profile.id)
        _ = Strata.DataStore.invalidate_connection_cache(profile.id)

        try do
          Strata.ConfigStore.put_profile(profile)
        catch
          _, _ -> :ok
        end

        {_popped, app} = StateHelpers.pop_modal(app)

        updated_nodes =
          SidebarHandler.reconcile_sidebar_profiles(
            app.sidebar.nodes,
            StateHelpers.safe_list_profiles()
          )

        app = %{app | sidebar: %{app.sidebar | nodes: updated_nodes, selected_id: profile.id}}

        if is_new? or was_connected? or Map.get(profile, :auto_connect, false) == true do
          SidebarHandler.refresh_connection_schema_async(app, profile)
        else
          %{app | status_message: "Saved connection '#{profile.name}'"}
        end

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %ConnectionModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %ConnectionInfoModal{} = top, rest, key) do
    case ConnectionInfoModal.handle_key(top, key) do
      {:edit, modal} ->
        {_popped, popped_app} = StateHelpers.pop_modal(app)
        StateHelpers.push_modal(popped_app, ConnectionModal.new(profile: modal.profile))

      {:probe, _modal} ->
        probe_connection_info_async(app)

      {:cancel, _modal} ->
        {_popped, popped_app} = StateHelpers.pop_modal(app)
        popped_app

      %ConnectionInfoModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %AISettingsModal{} = top, rest, key) do
    case AISettingsModal.handle_key(top, key) do
      {:save, modal} ->
        settings = AISettingsModal.to_settings(modal)

        try do
          Strata.AISettingsStore.put(settings)
        catch
          _, _ -> :ok
        end

        {_popped, app} = StateHelpers.pop_modal(app)

        %{
          app
          | status_message:
              "Saved AI settings (#{Strata.AISettings.cli_command(settings.provider)})"
        }

      {:test, _modal} ->
        test_ai_cli_async(app)

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %AISettingsModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %UpdateModal{} = top, rest, key) do
    case UpdateModal.handle_key(top, key) do
      {:check, _modal} ->
        check_updates_async(app)

      {:install, _modal} ->
        install_update_async(app)

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %UpdateModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %ConfirmModal{} = top, rest, key) do
    case ConfirmModal.handle_key(top, key) do
      {:discard, modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app = %{app | pending_commit_action: nil}

        case modal.kind do
          :quit_with_dirty_tabs ->
            %{app | quit_requested?: true}

          :refresh_dirty_table ->
            app =
              if modal.tab_id && modal.tab_id != app.active_tab_id,
                do: Tabs.switch_tab(app, modal.tab_id),
                else: app

            app = StateHelpers.cancel_inline_edit_if_active(app)
            Grid.load_table_async(app, modal.tab_name || app.selected_table, refresh: true)

          _ ->
            app =
              if modal.tab_id == app.active_tab_id,
                do: StateHelpers.cancel_inline_edit_if_active(app),
                else: app

            Tabs.close_tab(app, modal.tab_id, force: true)
        end

      {:commit, modal} ->
        commit_and_complete_confirm_modal(app, modal, rest)

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        %{app | pending_commit_action: nil}

      %ConfirmModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, %{type: :confirm_delete_connection} = top, _rest, key) do
    case key do
      k when k in ["y", :enter] ->
        {_popped, app} = StateHelpers.pop_modal(app)
        Sidebar.delete_connection_by_id(app, top.profile_id)

      k when k in ["n", :esc] ->
        {_popped, app} = StateHelpers.pop_modal(app)
        %{app | status_message: "Cancelled connection delete"}

      _ ->
        app
    end
  end

  defp dispatch_by_modal_type(app, %ExportModal{} = top, rest, key) do
    case ExportModal.handle_key(top, key) do
      {:apply, {:export, format, file_path, scope}, modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        Grid.export_grid_data(app, modal, format, file_path, scope)

      {:cancel, _modal} ->
        {_popped, app} = StateHelpers.pop_modal(app)
        app

      %ExportModal{} = updated_modal ->
        %{app | modals: [updated_modal | rest]}
    end
  end

  defp dispatch_by_modal_type(app, _top, _rest, key) do
    if key in [:enter, :space, " "] do
      {_popped, app} = StateHelpers.pop_modal(app)
      app
    else
      app
    end
  end

  defp commit_and_complete_confirm_modal(
         app,
         %ConfirmModal{kind: :confirm_safe_write_sql} = modal,
         _rest
       ) do
    {_popped, popped_app} = StateHelpers.pop_modal(app)
    async? = get_in(modal.payload || %{}, [:async?]) == true

    target_app =
      if modal.tab_id && modal.tab_id != popped_app.active_tab_id,
        do: Tabs.switch_tab(popped_app, modal.tab_id),
        else: popped_app

    if async? do
      Grid.execute_sql_query_async(target_app, skip_safe_mode: true)
    else
      Grid.execute_sql_query(target_app, skip_safe_mode: true)
    end
  end

  defp commit_and_complete_confirm_modal(
         app,
         %ConfirmModal{kind: :confirm_safe_commit} = modal,
         _rest
       ) do
    {_popped, popped_app} = StateHelpers.pop_modal(app)

    target_app =
      if modal.tab_id && modal.tab_id != popped_app.active_tab_id,
        do: Tabs.switch_tab(popped_app, modal.tab_id),
        else: popped_app

    Grid.commit_staged_changes(target_app, skip_safe_mode: true)
  end

  defp commit_and_complete_confirm_modal(app, modal, rest) do
    target_tab_id = modal.tab_id || app.active_tab_id

    app =
      if target_tab_id && target_tab_id != app.active_tab_id,
        do: Tabs.switch_tab(app, target_tab_id),
        else: app

    app =
      if match?(%DataGrid{editing_cell: {_r, _c}}, app.datagrid_state) do
        if app.inline_input_ref do
          Grid.handle_inline_edit_key(app, :enter, &Strata.UI.Handlers.Input.paste_text/2)
        else
          StateHelpers.put_active_grid(app, %{app.datagrid_state | editing_cell: nil})
        end
      else
        app
      end

    dirty = if app.datagrid_state, do: DataGrid.dirty_count(app.datagrid_state), else: 0

    if dirty == 0 do
      {_popped, popped_app} = StateHelpers.pop_modal(app)
      popped_app = %{popped_app | pending_commit_action: nil}

      case modal.kind do
        :quit_with_dirty_tabs ->
          %{popped_app | quit_requested?: true}

        :refresh_dirty_table ->
          Grid.load_table_async(popped_app, modal.tab_name || popped_app.selected_table,
            refresh: true
          )

        _ ->
          Tabs.close_tab(popped_app, target_tab_id, force: true)
      end
    else
      committed_app = Grid.commit_staged_changes(app)

      if String.starts_with?(to_string(committed_app.status_message || ""), "❌") do
        err_modal = %{modal | status: :error, status_message: committed_app.status_message}
        %{committed_app | modals: [err_modal | rest], pending_commit_action: nil}
      else
        action =
          case modal.kind do
            :quit_with_dirty_tabs ->
              :quit

            :refresh_dirty_table ->
              {:refresh_tab, target_tab_id, modal.tab_name || app.selected_table}

            _ ->
              {:close_tab, target_tab_id}
          end

        saving_modal = %{modal | status: :saving, status_message: "⏳ Committing changes..."}
        %{committed_app | modals: [saving_modal | rest], pending_commit_action: action}
      end
    end
  end

  defp select_field_focused?(%{window_size: ws}, top) when is_struct(top) do
    focused = Map.get(top, :focused_field)

    if is_atom(focused) do
      modal_area = Renderer.modal_area_for(%{modals: [top]}, ws)

      modal_area
      |> then(&Renderer.modal_rendered_info(top, &1))
      |> Map.get(:fields, [])
      |> Enum.any?(fn f -> f.key == focused and Map.get(f, :type) == :select end)
    else
      false
    end
  end

  defp select_field_focused?(_app, _top), do: false

  defp open_modal_dropdown(app, top, field) do
    opts = Renderer.modal_dropdown_options(top, field)

    if opts == [] do
      app
    else
      sel_idx = Enum.find_index(opts, & &1.selected?) || 0
      %{app | modal_dropdown: %{field: field, index: sel_idx, search: ""}}
    end
  end

  defp handle_form_modal_click(app, top, rest, x, rel_y, modal_area, key_dispatch_fn) do
    fields =
      modal_area
      |> then(&Renderer.modal_rendered_info(top, &1))
      |> Map.get(:fields, [])

    {input_fields, button_fields} = Enum.split_with(fields, &(&1.type != :button))
    inner_width = max(12, modal_area.width - 2)
    row_map = Renderer.modal_field_row_map(input_fields, inner_width)
    total_input_rows = Enum.reduce(row_map, 0, fn {_f, count}, acc -> acc + count end)
    button_row_y = total_input_rows + 1

    cond do
      rel_y < total_input_rows ->
        case field_at_row(row_map, rel_y) do
          %{type: :info} ->
            app

          %{type: :select, key: key} ->
            updated_top = %{top | focused_field: key}
            open_modal_dropdown(%{app | modals: [updated_top | rest]}, updated_top, key)

          %{key: key} ->
            updated_top =
              if is_struct(top, ConnectionModal),
                do: %{top | focused_field: key, cursor_pos: nil},
                else: %{top | focused_field: key}

            %{app | modals: [updated_top | rest]}

          nil ->
            app
        end

      rel_y == button_row_y and button_fields != [] ->
        rel_x = x - modal_area.x - 1
        layout = Renderer.modal_button_bar_layout(button_fields, inner_width)

        case Enum.find(layout.all, fn item -> rel_x >= item.start_x and rel_x <= item.end_x end) do
          %{key: btn_key} -> activate_modal_button(app, top, rest, btn_key, key_dispatch_fn)
          nil -> app
        end

      true ->
        app
    end
  end

  defp field_at_row([], _target_y), do: nil

  defp field_at_row([{field, count} | rest], target_y) do
    if target_y < count do
      field
    else
      field_at_row(rest, target_y - count)
    end
  end

  defp activate_modal_button(app, %ConnectionModal{} = top, rest, :test_button, _key_dispatch_fn) do
    updated_top = %{top | focused_field: :test_button}
    test_connection_async(%{app | modals: [updated_top | rest]})
  end

  defp activate_modal_button(app, %AISettingsModal{} = top, rest, :test_button, _key_dispatch_fn) do
    updated_top = %{top | focused_field: :test_button}
    test_ai_cli_async(%{app | modals: [updated_top | rest]})
  end

  defp activate_modal_button(app, top, rest, btn_key, key_dispatch_fn) do
    updated_top = %{top | focused_field: btn_key}
    key_dispatch_fn.(%{app | modals: [updated_top | rest]}, :enter)
  end
end
