defmodule Strata.UI.Handlers.Grid do
  @moduledoc """
  Handlers for DataGrid table loading, pagination, sorting, structure inspection,
  inline cell editing, staged change commits, data export, and SQL query execution.
  """

  alias Strata.UI.Components.{ConfirmModal, DataGrid, Sidebar}

  alias Strata.UI.Handlers.{
    FilterBar,
    GridCallbacks,
    GridEditing,
    GridFK,
    QueryExec,
    Tabs,
    Watch
  }

  alias Strata.UI.StateHelpers

  @doc "Opens or refreshes a `:table` tab for `table_name`."
  def load_table_async(app, table_name, opts \\ []) when is_binary(table_name) do
    app = StateHelpers.persist_active_tab(app)
    {resolved_profile, resolved_schema} = Sidebar.resolve_selection_context(app)
    profile = Keyword.get(opts, :profile, resolved_profile)

    schema =
      if Keyword.has_key?(opts, :schema),
        do: Keyword.get(opts, :schema),
        else: resolved_schema

    profile_id = profile && profile.id
    refresh? = Keyword.get(opts, :refresh, false)
    new_tab? = Keyword.get(opts, :new_tab, false)
    initial_filter = Keyword.get(opts, :initial_filter)

    existing =
      unless new_tab? do
        StateHelpers.find_table_tab(app.tabs, profile_id, schema, table_name)
      end

    if existing != nil and not refresh? and is_nil(initial_filter) do
      app
      |> StateHelpers.hydrate_tab(existing)
      |> Tabs.set_focus(:datagrid)
      |> Map.put(:status_message, "Switched to tab '#{existing.name}'")
    else
      {app, tab_id} =
        if existing != nil do
          {StateHelpers.hydrate_tab(app, existing), existing.id}
        else
          id = StateHelpers.next_tab_id(app.tabs)

          new_tab =
            StateHelpers.build_table_tab(id, table_name,
              table_name: table_name,
              schema: schema,
              profile_id: profile_id
            )

          {%{app | tabs: app.tabs ++ [new_tab]} |> StateHelpers.hydrate_tab(new_tab), id}
        end

      req_id = System.unique_integer([:positive])

      cond do
        is_nil(profile) ->
          grid = DataGrid.new(["info"], [["No database connection configured"]], has_more: false)
          Strata.DataStore.delete_tab_grid(tab_id)

          app
          |> StateHelpers.update_tab_by_id(tab_id, fn t ->
            %{t | table_request_id: req_id, datagrid_state: grid}
          end)
          |> Tabs.set_focus(:datagrid)
          |> Map.put(:status_message, "No database connection configured")

        not refresh? and is_nil(initial_filter) and
            match?({:ok, _}, Strata.DataStore.get_table_cache(profile.id, schema, table_name)) ->
          {:ok, entry} = Strata.DataStore.get_table_cache(profile.id, schema, table_name)

          {cached_pks, cached_fks} =
            case Strata.DataStore.get_schema_cache(profile.id, schema, table_name) do
              {:ok, info} -> {Map.get(info, :primary_keys, []), Map.get(info, :foreign_keys, %{})}
              _ -> {[], %{}}
            end

          grid =
            DataGrid.new(entry.columns, entry.rows,
              batch_size: 100,
              has_more: entry.has_more,
              loading_more: false,
              primary_keys: cached_pks,
              foreign_keys: cached_fks
            )
            |> DataGrid.maybe_promote_to_ets(tab_id)

          if is_nil(grid.ets_tab_id), do: Strata.DataStore.delete_tab_grid(tab_id)

          app
          |> StateHelpers.update_tab_by_id(tab_id, fn t ->
            %{t | table_request_id: req_id, datagrid_state: grid}
          end)
          |> Tabs.set_focus(:datagrid)
          |> Map.put(
            :status_message,
            "[Cache] Loaded table '#{table_name}' (#{length(entry.rows)} rows)"
          )

        true ->
          if refresh? and is_nil(initial_filter) do
            Strata.DataStore.invalidate_table_cache(profile.id, schema, table_name)
          end

          caller = self()

          Strata.TaskRunner.start(fn ->
            count_res = Sidebar.fetch_table_count(profile, table_name, schema: schema)
            send(caller, {:table_count_loaded, req_id, table_name, count_res})
          end)

          if Strata.DataStore.get_schema_cache(profile.id, schema, table_name) == :miss do
            Strata.TaskRunner.start(fn ->
              schema_res =
                Strata.SchemaInspector.fetch_table_schema(profile, table_name, schema: schema)

              send(
                caller,
                {:table_schema_loaded, req_id, profile.id, schema, table_name, schema_res}
              )
            end)
          end

          loading_grid =
            DataGrid.new(["Status"], [["⏳ Loading '#{table_name}'..."]],
              has_more: false,
              loading_more: true
            )

          case initial_filter do
            %{column: fk_col, value: fk_val} = f ->
              op = Map.get(f, :op, :=)
              text_val = if is_nil(fk_val), do: "", else: Strata.Formatter.sanitize_cell(fk_val)
              op_lbl = Strata.QueryBuilder.operator_label(op)
              summary = "#{fk_col} #{op_lbl} #{text_val}"

              filter_spec = %{
                mode: :builder,
                column: fk_col,
                op: op,
                value: fk_val,
                summary: summary
              }

              existing_fb = app.filter_bar || %Strata.UI.State.FilterBarState{}
              fb_ref = existing_fb.ref || ExRatatui.text_input_new()
              ExRatatui.text_input_set_value(fb_ref, text_val)

              fb_state = %Strata.UI.State.FilterBarState{
                open: true,
                focused: false,
                col: fk_col,
                op: op,
                text: text_val,
                ref: fb_ref,
                history: existing_fb.history
              }

              %{app | filter_bar: %{existing_fb | ref: fb_ref}}
              |> StateHelpers.update_tab_by_id(tab_id, fn t ->
                %{
                  t
                  | table_request_id: req_id,
                    datagrid_state: loading_grid,
                    structure_restore_grid: nil,
                    active_filter: filter_spec,
                    filter_bar: fb_state
                }
              end)
              |> Tabs.set_focus(:datagrid)
              |> Map.put(:inline_input_ref, nil)
              |> FilterBar.run_filter_query(
                profile,
                tab_id,
                schema,
                table_name,
                [fk_col],
                [],
                nil,
                filter_spec
              )
              |> StateHelpers.start_throbber_timer()

            nil ->
              Strata.TaskRunner.start(fn ->
                result = Sidebar.fetch_table_chunk(profile, table_name, 0, 100, schema: schema)
                send(caller, {:table_data_loaded, req_id, profile.id, schema, table_name, result})
              end)

              app
              |> StateHelpers.update_tab_by_id(tab_id, fn t ->
                %{
                  t
                  | table_request_id: req_id,
                    datagrid_state: loading_grid,
                    structure_restore_grid: nil,
                    active_filter: nil,
                    filter_bar: %Strata.UI.State.FilterBarState{}
                }
              end)
              |> Tabs.set_focus(:datagrid)
              |> Map.put(:inline_input_ref, nil)
              |> Map.put(:status_message, "⏳ Loading table '#{table_name}'...")
              |> StateHelpers.start_throbber_timer()
          end
      end
    end
  end

  defdelegate jump_to_foreign_key(app), to: GridFK
  defdelegate jump_back_from_fk(app), to: GridFK

  @doc "Invalidates cache and reloads the currently selected table."
  def refresh_active_table(app, opts \\ [])

  def refresh_active_table(%{active_view: :table_view, selected_table: tbl} = app, opts)
      when is_binary(tbl) do
    force? = Keyword.get(opts, :force, false)
    tab = StateHelpers.active_tab(app)
    {staged_count, inline_editing?} = StateHelpers.dirty_state_for_tab(app, tab)

    if not force? and (staged_count > 0 or inline_editing?) do
      modal =
        ConfirmModal.new(
          kind: :refresh_dirty_table,
          tab_id: tab && tab.id,
          tab_name: tbl,
          dirty_count: staged_count,
          inline_editing?: inline_editing?,
          can_commit?: true,
          focused_field: :cancel_button
        )

      StateHelpers.push_modal(app, modal)
    else
      load_table_async(app, tbl, refresh: true)
    end
  end

  def refresh_active_table(app, _opts), do: app

  @doc "Toggles Table View between `:data` rows and `:structure` schema metadata."
  def toggle_structure_view(%{active_view: :table_view, selected_table: tbl} = app)
      when is_binary(tbl) do
    grid = app.datagrid_state || DataGrid.new()

    if grid.view_mode == :structure do
      restored = app.structure_restore_grid || DataGrid.new()

      app
      |> StateHelpers.put_active_tab_fields(%{
        datagrid_state: %{restored | view_mode: :data},
        structure_restore_grid: nil
      })
      |> Map.merge(%{inline_input_ref: nil, status_message: "Data view '#{tbl}'"})
    else
      tab = StateHelpers.active_tab(app)
      profile = StateHelpers.resolve_tab_profile(app, tab)
      schema = (tab && Map.get(tab, :schema)) || app.selected_schema

      if profile do
        case Strata.DataStore.get_schema_cache(profile.id, schema, tbl) do
          {:ok, schema_info} ->
            struct_grid =
              DataGrid.new(schema_info.columns, schema_info.rows,
                view_mode: :structure,
                primary_keys: schema_info.primary_keys,
                has_more: false,
                loading_more: false
              )

            app
            |> StateHelpers.put_active_tab_fields(%{
              datagrid_state: struct_grid,
              structure_restore_grid: %{
                grid
                | primary_keys: schema_info.primary_keys,
                  foreign_keys: Map.get(schema_info, :foreign_keys, %{})
              }
            })
            |> Map.merge(%{
              inline_input_ref: nil,
              status_message: "Structure view '#{tbl}' (#{length(schema_info.rows)} columns)"
            })

          :miss ->
            req_id = System.unique_integer([:positive])
            caller = self()

            Strata.TaskRunner.start(fn ->
              res = Strata.SchemaInspector.fetch_table_schema(profile, tbl, schema: schema)
              send(caller, {:structure_view_loaded, req_id, profile.id, schema, tbl, res})
            end)

            loading_grid =
              DataGrid.new(["Status"], [["⏳ Inspecting '#{tbl}'..."]],
                view_mode: :structure,
                has_more: false,
                loading_more: true
              )

            tab_id = (tab && tab.id) || app.active_tab_id

            app
            |> StateHelpers.update_tab_by_id(tab_id, fn t ->
              %{
                t
                | table_request_id: req_id,
                  datagrid_state: loading_grid,
                  structure_restore_grid: grid
              }
            end)
            |> Map.put(:inline_input_ref, nil)
            |> Map.put(:status_message, "⏳ Inspecting structure of '#{tbl}'...")
            |> StateHelpers.start_throbber_timer()
        end
      else
        %{app | status_message: "No active connection for structure view"}
      end
    end
  end

  def toggle_structure_view(app), do: app

  @doc "Sorts the active table or grid by column index `col_idx`."
  def sort_active_table_by_col(app, col_idx) do
    grid = app.datagrid_state || DataGrid.new()

    if StateHelpers.dirty_grid?(grid) do
      %{app | status_message: "⚠️ Commit (ctrl+s) or Revert (ctrl+z) changes before sorting"}
    else
      case Enum.at(grid.columns, col_idx) do
        nil ->
          app

        col_name ->
          col_str = to_string(col_name)
          sorted_grid = DataGrid.cycle_sort(grid, col_str)
          tab = StateHelpers.active_tab(app)
          profile = StateHelpers.resolve_tab_profile(app, tab)
          schema = (tab && Map.get(tab, :schema)) || app.selected_schema

          if app.active_view == :table_view and grid.view_mode == :data and
               is_binary(app.selected_table) and profile != nil do
            req_id = System.unique_integer([:positive])
            caller = self()
            tbl = app.selected_table
            sort_by = sorted_grid.sort_by
            active_filter = app.active_filter
            sample_row = List.first(grid.rows) || []

            Strata.TaskRunner.start(fn ->
              res =
                if is_map(active_filter) do
                  case Strata.UI.Handlers.FilterQuery.execute_filter_page(
                         profile,
                         schema,
                         tbl,
                         grid.columns,
                         active_filter,
                         batch_size: 100,
                         offset: 0,
                         order_by: sort_by,
                         sample_row: sample_row
                       ) do
                    {:ok, %{columns: cols, rows: rows}} -> {:ok, cols, rows}
                    {:error, reason} -> {:error, reason}
                  end
                else
                  Sidebar.fetch_table_chunk(profile, tbl, 0, 100,
                    schema: schema,
                    order_by: sort_by
                  )
                end

              send(caller, {:table_sorted_loaded, req_id, tbl, sort_by, res})
            end)

            tab_id = (tab && tab.id) || app.active_tab_id

            app
            |> StateHelpers.update_tab_by_id(tab_id, fn t ->
              %{
                t
                | table_request_id: req_id,
                  datagrid_state: %{sorted_grid | loading_more: true}
              }
            end)
            |> Map.put(:status_message, "⏳ Sorting '#{tbl}' by #{col_str}...")
            |> StateHelpers.start_throbber_timer()
          else
            in_mem_grid = DataGrid.sort_rows_in_memory(sorted_grid)

            sort_msg =
              case in_mem_grid.sort_by do
                {c, dir} -> "Sorted by #{c} #{String.upcase(to_string(dir))}"
                nil -> "Cleared sort"
              end

            app
            |> StateHelpers.put_active_grid(in_mem_grid)
            |> Map.put(:status_message, sort_msg)
          end
      end
    end
  end

  @doc "Clears any active column sort on the current `DataGrid` and refreshes rows."
  def clear_active_sort(%{datagrid_state: %DataGrid{} = grid} = app) do
    if StateHelpers.dirty_grid?(grid) do
      %{app | status_message: "⚠️ Commit (ctrl+s) or Revert (ctrl+z) changes before clearing sort"}
    else
      cleared = %{grid | sort_by: nil}

      cond do
        is_map(app.active_filter) ->
          app |> StateHelpers.put_active_grid(cleared) |> FilterBar.apply_smart_filter()

        app.active_view == :table_view and is_binary(app.selected_table) ->
          app |> StateHelpers.put_active_grid(cleared) |> refresh_active_table(force: true)

        true ->
          app |> StateHelpers.put_active_grid(cleared) |> Map.put(:status_message, "Cleared sort")
      end
    end
  end

  def clear_active_sort(app), do: app

  defdelegate start_inline_edit(app), to: GridEditing
  defdelegate handle_inline_edit_key(app, key, paste_fn), to: GridEditing
  defdelegate commit_staged_changes(app, opts \\ []), to: GridEditing
  defdelegate export_grid_data(app, modal, format, file_path, scope), to: GridEditing

  @doc "Triggers loading the next chunk of table data."
  def load_more_table_data(
        %{
          active_view: :table_view,
          selected_table: table_name,
          datagrid_state: %DataGrid{has_more: true, loading_more: false} = grid
        } = app
      )
      when is_binary(table_name) do
    tab = StateHelpers.active_tab(app)
    tab_id = tab && tab.id
    profile = StateHelpers.resolve_tab_profile(app, tab)

    if profile do
      target_pid = self()
      offset = DataGrid.base_row_count(grid)
      batch_size = grid.batch_size || 100
      schema = (tab && Map.get(tab, :schema)) || app.selected_schema
      active_filter = app.active_filter
      sample_row = List.first(grid.rows) || []

      Strata.TaskRunner.start(fn ->
        result =
          if is_map(active_filter) do
            case Strata.UI.Handlers.FilterQuery.execute_filter_page(
                   profile,
                   schema,
                   table_name,
                   grid.columns,
                   active_filter,
                   batch_size: batch_size,
                   offset: offset,
                   order_by: grid.sort_by,
                   sample_row: sample_row
                 ) do
              {:ok, %{columns: cols, rows: rows}} -> {:ok, cols, rows}
              {:error, reason} -> {:error, reason}
            end
          else
            Sidebar.fetch_table_chunk(profile, table_name, offset, batch_size,
              schema: schema,
              order_by: grid.sort_by
            )
          end

        send(target_pid, {:table_chunk_loaded, tab_id, table_name, offset, result})
      end)

      app
      |> StateHelpers.put_active_grid(%{grid | loading_more: true})
      |> Map.put(:status_message, "Loading more rows for '#{table_name}'...")
    else
      app
    end
  end

  def load_more_table_data(app), do: app

  defdelegate load_more_query_data(app), to: QueryExec

  @doc "Checks near-bottom scroll threshold and triggers pagination if needed."
  def maybe_load_more(%{active_view: :table_view, datagrid_state: %DataGrid{}} = app, vh) do
    if DataGrid.near_bottom?(app.datagrid_state, vh, 25),
      do: load_more_table_data(app),
      else: app
  end

  def maybe_load_more(%{active_view: :query_view, datagrid_state: %DataGrid{}} = app, vh) do
    if DataGrid.near_bottom?(app.datagrid_state, vh, 25),
      do: load_more_query_data(app),
      else: app
  end

  def maybe_load_more(app, _vh), do: app

  @doc "Runs or refreshes the active view (`:query` vs `:table`)."
  def run_or_refresh_active(app),
    do: QueryExec.run_or_refresh_active(app, &refresh_active_table/1)

  defdelegate execute_sql_query_async(app, opts \\ []), to: QueryExec
  defdelegate execute_sql_query(app, opts \\ []), to: QueryExec
  defdelegate explain_active_sql(app, opts \\ []), to: QueryExec
  defdelegate handle_explain_query_finished(state, tab_id, res), to: QueryExec
  defdelegate save_current_sql_bookmark(app, opts \\ []), to: QueryExec
  defdelegate cancel_active_query(app), to: QueryExec

  defdelegate handle_sql_query_finished(state, req_id, tab_id, elapsed, profile, ddl?, result),
    to: QueryExec

  defdelegate handle_sql_query_finished(state, tab_id, elapsed, profile, ddl?, result),
    to: QueryExec

  defdelegate apply_sql_query_result(state, tab_id, elapsed, result), to: QueryExec
  defdelegate apply_query_chunk_loaded(state, tab_id, req_id, result), to: QueryExec
  defdelegate fanout_active_sql(app, opts \\ []), to: QueryExec
  defdelegate handle_fanout_query_finished(state, tab_id, sql, elapsed, res), to: QueryExec

  defdelegate toggle_watch_mode(app, opts \\ []), to: Watch
  defdelegate handle_watch_tick(state, tab_id), to: Watch
  defdelegate handle_watch_notify(state, tab_id, payload), to: Watch
  defdelegate handle_watch_result(state, tab_id, result), to: Watch

  # --- Async Result Handlers (delegated to GridCallbacks) ---

  defdelegate handle_table_data_loaded(state, req_id, profile_id, schema, table_name, result),
    to: GridCallbacks

  defdelegate handle_table_count_loaded(state, req_id, table_name, total_count),
    to: GridCallbacks

  defdelegate handle_table_schema_loaded(state, profile_id, schema, table_name, schema_info),
    to: GridCallbacks

  defdelegate handle_structure_view_loaded(state, req_id, profile_id, schema, table_name, result),
    to: GridCallbacks

  defdelegate handle_table_sorted_loaded(state, req_id, table_name, sort_by, result),
    to: GridCallbacks

  def handle_commit_finished(state, profile_id, schema, table_name, result),
    do:
      GridCallbacks.handle_commit_finished(
        state,
        profile_id,
        schema,
        table_name,
        result,
        &load_table_async/3
      )

  defdelegate apply_table_chunk_loaded(state, tab_id, table_name, result),
    to: GridCallbacks
end
