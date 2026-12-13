defmodule Strata.UI.Handlers.GridCallbacks do
  @moduledoc """
  Async task result handlers for table loading, row counts, schema inspection,
  sorting, staged commit completion, and paginated chunk appending.
  """

  alias Strata.UI.Components.{ConfirmModal, DataGrid, Sidebar}
  alias Strata.UI.Handlers.Tabs
  alias Strata.UI.StateHelpers

  @doc "Applies `:table_data_loaded` message onto state."
  def handle_table_data_loaded(state, req_id, profile_id, schema, table_name, result) do
    case StateHelpers.find_tab_by_request(state.tabs, req_id, table_name) do
      %{id: tab_id} ->
        state = StateHelpers.cancel_throbber_timer(state)

        case result do
          {:ok, cols, rows} ->
            has_more = length(rows) == 100
            Strata.DataStore.put_table_cache(profile_id, schema, table_name, cols, rows, has_more)

            {cached_pks, cached_fks} =
              case Strata.DataStore.get_schema_cache(profile_id, schema, table_name) do
                {:ok, info} ->
                  {Map.get(info, :primary_keys, []), Map.get(info, :foreign_keys, %{})}

                _ ->
                  {[], %{}}
              end

            grid =
              DataGrid.new(cols, rows,
                batch_size: 100,
                has_more: has_more,
                loading_more: false,
                primary_keys: cached_pks,
                foreign_keys: cached_fks
              )
              |> DataGrid.maybe_promote_to_ets(tab_id)

            if is_nil(grid.ets_tab_id), do: Strata.DataStore.delete_tab_grid(tab_id)

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn tab ->
              %{tab | datagrid_state: grid, structure_restore_grid: nil}
            end)
            |> Map.put(
              :status_message,
              "[DB] Loaded table '#{table_name}' (#{length(rows)} rows)"
            )

          {:error, reason} ->
            msg = Strata.Formatter.format_error(reason)
            err_grid = DataGrid.new(["error"], [[msg]], has_more: false, loading_more: false)
            Strata.DataStore.delete_tab_grid(tab_id)

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn tab ->
              %{tab | datagrid_state: err_grid}
            end)
            |> Map.put(:status_message, "❌ Error loading table '#{table_name}': #{msg}")
        end

      nil ->
        state
    end
  end

  @doc "Applies `:table_count_loaded` message onto state."
  def handle_table_count_loaded(state, req_id, table_name, total_count) do
    case StateHelpers.find_tab_by_request(state.tabs, req_id, table_name) do
      %{id: tab_id} ->
        StateHelpers.update_tab_by_id(state, tab_id, fn tab ->
          if tab.datagrid_state != nil and tab.datagrid_state.view_mode == :data do
            %{tab | datagrid_state: %{tab.datagrid_state | total_db_rows: total_count}}
          else
            tab
          end
        end)

      nil ->
        state
    end
  end

  @doc "Applies `:table_schema_loaded` message onto state."
  def handle_table_schema_loaded(state, profile_id, schema, table_name, schema_info) do
    Strata.DataStore.put_schema_cache(profile_id, schema, table_name, schema_info)

    state
    |> StateHelpers.persist_active_tab()
    |> then(fn s ->
      updated_tabs =
        Enum.map(s.tabs, fn tab ->
          if tab.kind == :table and tab.table_name == table_name and tab.schema == schema and
               (is_nil(tab.profile_id) or tab.profile_id == profile_id) and
               tab.datagrid_state != nil do
            %{
              tab
              | datagrid_state: %{
                  tab.datagrid_state
                  | primary_keys: Map.get(schema_info, :primary_keys, []),
                    foreign_keys: Map.get(schema_info, :foreign_keys, %{})
                }
            }
          else
            tab
          end
        end)

      s = %{s | tabs: updated_tabs}

      case Enum.find(updated_tabs, &(&1.id == s.active_tab_id)) do
        nil -> s
        active -> StateHelpers.hydrate_tab(s, active, preserve_graph?: true)
      end
    end)
  end

  @doc "Applies `:structure_view_loaded` message onto state."
  def handle_structure_view_loaded(state, req_id, profile_id, schema, table_name, result) do
    case StateHelpers.find_tab_by_request(state.tabs, req_id, table_name) do
      %{id: tab_id} ->
        state = StateHelpers.cancel_throbber_timer(state)

        case result do
          {:ok, schema_info} ->
            Strata.DataStore.put_schema_cache(profile_id, schema, table_name, schema_info)

            struct_grid =
              DataGrid.new(schema_info.columns, schema_info.rows,
                view_mode: :structure,
                primary_keys: schema_info.primary_keys,
                has_more: false,
                loading_more: false
              )

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn tab ->
              restore_grid =
                case tab.structure_restore_grid do
                  %DataGrid{} = g ->
                    %{
                      g
                      | primary_keys: schema_info.primary_keys,
                        foreign_keys: Map.get(schema_info, :foreign_keys, %{})
                    }

                  other ->
                    other
                end

              %{tab | datagrid_state: struct_grid, structure_restore_grid: restore_grid}
            end)
            |> Map.put(
              :status_message,
              "Structure view '#{table_name}' (#{length(schema_info.rows)} columns)"
            )

          {:error, reason} ->
            msg = Strata.Formatter.format_error(reason)

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn tab ->
              restored = tab.structure_restore_grid || tab.datagrid_state
              %{tab | datagrid_state: restored, structure_restore_grid: nil}
            end)
            |> Map.put(:status_message, "❌ Schema inspect error: #{msg}")
        end

      nil ->
        state
    end
  end

  @doc "Applies `:table_sorted_loaded` message onto state."
  def handle_table_sorted_loaded(state, req_id, table_name, sort_by, result) do
    case StateHelpers.find_tab_by_request(state.tabs, req_id, table_name) do
      %{id: tab_id} = target_tab ->
        state = StateHelpers.cancel_throbber_timer(state)
        old_grid = target_tab.datagrid_state
        existing_total_db = old_grid && old_grid.total_db_rows
        existing_pks = (old_grid && old_grid.primary_keys) || []
        existing_fks = (old_grid && old_grid.foreign_keys) || %{}
        {_old_r, old_c} = (old_grid && old_grid.selected_cell) || {0, 0}
        old_col_offset = (old_grid && old_grid.col_offset) || 0
        old_mode = (old_grid && old_grid.mode) || :browsing

        case result do
          {:ok, cols, rows} ->
            has_more = length(rows) == 100
            max_c = max(0, length(cols) - 1)

            grid =
              DataGrid.new(cols, rows,
                batch_size: 100,
                has_more: has_more,
                loading_more: false,
                sort_by: sort_by,
                total_db_rows: existing_total_db,
                primary_keys: existing_pks,
                foreign_keys: existing_fks,
                selected_cell: {0, min(old_c, max_c)},
                col_offset: min(old_col_offset, max_c),
                mode: old_mode
              )
              |> DataGrid.maybe_promote_to_ets(tab_id)

            if is_nil(grid.ets_tab_id), do: Strata.DataStore.delete_tab_grid(tab_id)

            sort_desc =
              case sort_by do
                {col, dir} -> "Sorted by #{col} #{String.upcase(to_string(dir))}"
                nil -> "Cleared sort"
              end

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn tab -> %{tab | datagrid_state: grid} end)
            |> Map.put(:status_message, "#{sort_desc} (#{length(rows)} rows)")

          {:error, reason} ->
            msg = Strata.Formatter.format_error(reason)

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn tab ->
              if tab.datagrid_state do
                %{tab | datagrid_state: %{tab.datagrid_state | loading_more: false}}
              else
                tab
              end
            end)
            |> Map.put(:status_message, "❌ Sort error: #{msg}")
        end

      nil ->
        state
    end
  end

  @doc "Applies `:commit_finished` message onto state."
  def handle_commit_finished(state, profile_id, schema, table_name, result, load_table_fn)
      when is_function(load_table_fn, 3) do
    state = StateHelpers.cancel_throbber_timer(state)

    case result do
      {:ok, stmt_count} ->
        Strata.DataStore.invalidate_table_cache(profile_id, schema, table_name)

        case state.pending_commit_action do
          {:close_tab, tab_id} ->
            state
            |> StateHelpers.pop_confirm_modal_if_present()
            |> Map.put(:pending_commit_action, nil)
            |> Tabs.close_tab(tab_id, force: true)
            |> Map.put(
              :status_message,
              "✅ Committed #{stmt_count} statement(s) and closed '#{table_name}'"
            )

          {:refresh_tab, _tab_id, target_table} ->
            state
            |> StateHelpers.pop_confirm_modal_if_present()
            |> Map.put(:pending_commit_action, nil)
            |> load_table_fn.(target_table, refresh: true)
            |> Map.put(
              :status_message,
              "✅ Committed #{stmt_count} statement(s) and refreshed '#{target_table}'"
            )

          :quit ->
            state
            |> StateHelpers.pop_confirm_modal_if_present()
            |> Map.put(:pending_commit_action, nil)
            |> Map.put(:quit_requested?, true)
            |> Map.put(
              :status_message,
              "✅ Committed #{stmt_count} statement(s) to '#{table_name}'"
            )

          nil ->
            state
            |> load_table_fn.(table_name, refresh: true)
            |> Map.put(
              :status_message,
              "✅ Committed #{stmt_count} statement(s) to '#{table_name}'"
            )
        end

      {:error, reason} ->
        msg = Strata.Formatter.format_error(reason)

        if state.pending_commit_action != nil do
          case state.modals do
            [%ConfirmModal{} = cm | rest] ->
              updated_cm = %{
                cm
                | status: :error,
                  status_message: "❌ Commit rolled back (changes kept): #{msg}"
              }

              %{
                state
                | modals: [updated_cm | rest],
                  pending_commit_action: nil,
                  status_message: "❌ Commit rolled back: #{msg}"
              }

            _ ->
              %{
                state
                | pending_commit_action: nil,
                  status_message: "❌ Commit rolled back: #{msg}"
              }
          end
        else
          %{state | status_message: "❌ Commit rolled back: #{msg}"}
        end
    end
  end

  @doc "Applies `:table_chunk_loaded` message onto state."
  def apply_table_chunk_loaded(state, tab_id, table_name, result) do
    state = StateHelpers.persist_active_tab(state)

    case Enum.find(state.tabs, &(&1.id == tab_id)) do
      %{kind: :table, table_name: ^table_name, datagrid_state: %DataGrid{} = grid} = tab ->
        case result do
          {:ok, _cols, new_rows} ->
            has_more = length(new_rows) == (grid.batch_size || 100)

            updated_grid =
              grid
              |> DataGrid.append_rows(new_rows, has_more)
              |> DataGrid.maybe_promote_to_ets(tab_id)

            if profile =
                 StateHelpers.resolve_profile_by_id(tab.profile_id) ||
                   Sidebar.resolve_profile_for_selection(state) do
              Strata.DataStore.append_table_cache(
                profile.id,
                tab.schema,
                table_name,
                new_rows,
                has_more
              )
            end

            status_msg =
              "Loaded +#{length(new_rows)} rows for '#{table_name}' (Total: #{DataGrid.base_row_count(updated_grid)} rows)"

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn t ->
              %{t | datagrid_state: updated_grid}
            end)
            |> Map.put(:status_message, status_msg)

          {:error, reason} ->
            status_msg =
              "Error loading more rows for '#{table_name}': #{Strata.Formatter.format_error(reason)}"

            state
            |> StateHelpers.update_tab_by_id(tab_id, fn t ->
              %{t | datagrid_state: %{t.datagrid_state | loading_more: false}}
            end)
            |> Map.put(:status_message, status_msg)
        end

      _ ->
        state
    end
  end
end
