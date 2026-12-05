defmodule Strata.UI.Handlers.Grid do
  @moduledoc """
  Handlers for DataGrid table loading, pagination, sorting, structure inspection,
  inline cell editing, staged change commits, data export, and SQL query execution.
  """

  alias Strata.Core.SafeMode
  alias Strata.UI.Components.{ConfirmModal, DataGrid, ExportModal, Sidebar}
  alias Strata.UI.Handlers.{FilterBar, QueryExec, Tabs, Watch}
  alias Strata.UI.{Renderer, StateHelpers}

  @doc "Opens or refreshes a `:table` tab for `table_name`."
  def load_table_async(app, table_name, opts \\ []) when is_binary(table_name) do
    app = StateHelpers.persist_active_tab(app)
    {profile, schema} = Sidebar.resolve_selection_context(app)
    profile_id = profile && profile.id
    refresh? = Keyword.get(opts, :refresh, false)
    new_tab? = Keyword.get(opts, :new_tab, false)

    existing =
      unless new_tab? do
        StateHelpers.find_table_tab(app.tabs, profile_id, schema, table_name)
      end

    if existing != nil and not refresh? do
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

          app
          |> StateHelpers.update_tab_by_id(tab_id, fn t ->
            %{t | table_request_id: req_id, datagrid_state: grid}
          end)
          |> Tabs.set_focus(:datagrid)
          |> Map.put(:status_message, "No database connection configured")

        not refresh? and
            match?({:ok, _}, Strata.DataStore.get_table_cache(profile.id, schema, table_name)) ->
          {:ok, entry} = Strata.DataStore.get_table_cache(profile.id, schema, table_name)

          grid =
            DataGrid.new(entry.columns, entry.rows,
              batch_size: 100,
              has_more: entry.has_more,
              loading_more: false
            )
            |> DataGrid.maybe_promote_to_ets(tab_id)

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
          if refresh? do
            Strata.DataStore.invalidate_table_cache(profile.id, schema, table_name)
          end

          caller = self()

          Strata.TaskRunner.start(fn ->
            result = Sidebar.fetch_table_chunk(profile, table_name, 0, 100, schema: schema)
            send(caller, {:table_data_loaded, req_id, profile.id, schema, table_name, result})
          end)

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

          app
          |> StateHelpers.update_tab_by_id(tab_id, fn t ->
            %{
              t
              | table_request_id: req_id,
                datagrid_state: loading_grid,
                structure_restore_grid: nil,
                active_filter: nil,
                filter_bar_open: false,
                filter_bar_focused: false,
                filter_bar_transient: false,
                filter_bar_focus_part: :value,
                filter_bar_col: "* All",
                filter_bar_op: :contains,
                filter_bar_text: "",
                filter_dropdown: nil,
                filter_dropdown_idx: 0,
                filter_dropdown_search: ""
            }
          end)
          |> Tabs.set_focus(:datagrid)
          |> Map.put(:inline_input_ref, nil)
          |> Map.put(:status_message, "⏳ Loading table '#{table_name}'...")
          |> StateHelpers.start_throbber_timer()
      end
    end
  end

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

      %{
        app
        | datagrid_state: %{restored | view_mode: :data},
          structure_restore_grid: nil,
          inline_input_ref: nil,
          status_message: "Data view '#{tbl}'"
      }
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

            %{
              app
              | datagrid_state: struct_grid,
                structure_restore_grid: %{grid | primary_keys: schema_info.primary_keys},
                inline_input_ref: nil,
                status_message: "Structure view '#{tbl}' (#{length(schema_info.rows)} columns)"
            }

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
      %{app | status_message: "⚠️ Commit (Ctrl+S) or Revert (Ctrl+Z) changes before sorting"}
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
                  qualified = Sidebar.qualify_table(profile.driver, tbl, schema)

                  case Strata.QueryBuilder.build_filter_select(
                         profile.driver,
                         qualified,
                         grid.columns,
                         active_filter,
                         order_by: sort_by,
                         sample_row: sample_row
                       ) do
                    {:ok, {sql, params}} ->
                      case Strata.ConnectionWorker.execute_query_for_profile(profile, sql, params) do
                        {:ok, %{columns: cols, rows: rows}} -> {:ok, cols, rows}
                        {:error, reason} -> {:error, reason}
                      end

                    {:error, reason} ->
                      {:error, reason}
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

            %{app | datagrid_state: in_mem_grid, status_message: sort_msg}
          end
      end
    end
  end

  @doc "Clears any active column sort on the current `DataGrid` and refreshes rows."
  def clear_active_sort(%{datagrid_state: %DataGrid{} = grid} = app) do
    if StateHelpers.dirty_grid?(grid) do
      %{app | status_message: "⚠️ Commit (Ctrl+S) or Revert (Ctrl+Z) changes before clearing sort"}
    else
      cleared = %{grid | sort_by: nil}

      cond do
        is_map(app.active_filter) ->
          FilterBar.apply_smart_filter(%{app | datagrid_state: cleared})

        app.active_view == :table_view and is_binary(app.selected_table) ->
          refresh_active_table(%{app | datagrid_state: cleared}, force: true)

        true ->
          %{app | datagrid_state: cleared, status_message: "Cleared sort"}
      end
    end
  end

  def clear_active_sort(app), do: app

  @doc "Starts inline editing of the currently selected cell."
  def start_inline_edit(%{datagrid_state: %DataGrid{columns: cols} = grid} = app)
      when cols != [] do
    {r, c} = grid.selected_cell
    total_rows = DataGrid.effective_row_count(grid)

    if r >= 0 and r < total_rows and c >= 0 and c < length(cols) do
      row = DataGrid.effective_row_at(grid, r) || []
      raw_val = Enum.at(row, c, nil)

      initial_text =
        cond do
          is_nil(raw_val) -> ""
          is_binary(raw_val) -> String.replace(raw_val, ~r/[\r\n]+/, " ")
          true -> Strata.Formatter.sanitize_cell(raw_val)
        end

      ref = ExRatatui.text_input_new()
      ExRatatui.text_input_set_value(ref, initial_text)
      col_name = Enum.at(cols, c, "Cell")

      %{
        app
        | datagrid_state: %{grid | mode: :selecting, editing_cell: {r, c}},
          inline_input_ref: ref,
          status_message:
            "Editing #{col_name} (row #{r + 1}) · Enter stage · Ctrl+N NULL · Esc cancel"
      }
    else
      app
    end
  end

  def start_inline_edit(app), do: app

  @doc "Handles keystrokes while inline cell editing (`grid.editing_cell`) is active."
  def handle_inline_edit_key(
        %{datagrid_state: %DataGrid{editing_cell: {r, c}} = grid} = app,
        key,
        paste_fn
      ) do
    case key do
      :esc ->
        %{
          app
          | datagrid_state: %{grid | editing_cell: nil},
            inline_input_ref: nil,
            status_message: "Cancelled cell edit"
        }

      {:ctrl, "n"} ->
        updated_grid = DataGrid.stage_cell_edit(grid, r, c, nil)

        %{
          app
          | datagrid_state: updated_grid,
            inline_input_ref: nil,
            status_message:
              "Staged NULL (#{DataGrid.dirty_count(updated_grid)} pending · Ctrl+S commit)"
        }

      {:ctrl, "v"} ->
        case Strata.Clipboard.paste() do
          {:ok, ""} -> app
          {:ok, text} -> paste_fn.(app, text)
          {:error, _} -> %{app | status_message: "📋 Paste failed (no OS clipboard tool)"}
        end

      :enter ->
        raw_input =
          if app.inline_input_ref do
            ExRatatui.text_input_get_value(app.inline_input_ref)
          else
            ""
          end

        orig_val = grid.rows |> Enum.at(r, []) |> Enum.at(c, nil)
        coerced = Strata.QueryBuilder.coerce_value(raw_input, orig_val)
        updated_grid = DataGrid.stage_cell_edit(grid, r, c, coerced)

        %{
          app
          | datagrid_state: updated_grid,
            inline_input_ref: nil,
            status_message:
              "Staged change (#{DataGrid.dirty_count(updated_grid)} pending · Ctrl+S commit · Ctrl+Z revert)"
        }

      other_key ->
        if app.inline_input_ref do
          if nif_key = StateHelpers.map_key_to_text_input(other_key) do
            ExRatatui.text_input_handle_key(app.inline_input_ref, nif_key)
          end
        end

        app
    end
  end

  def handle_inline_edit_key(app, _key, _paste_fn), do: app

  @doc "Compiles and asynchronously commits all staged edits/inserts/deletes in a transaction."
  def commit_staged_changes(app, opts \\ [])

  def commit_staged_changes(%{datagrid_state: %DataGrid{} = grid} = app, opts) do
    dirty = DataGrid.dirty_count(grid)
    tab = StateHelpers.active_tab(app)
    profile = StateHelpers.resolve_tab_profile(app, tab)
    schema = (tab && Map.get(tab, :schema)) || app.selected_schema
    tbl = app.selected_table
    skip_safe_mode? = Keyword.get(opts, :skip_safe_mode, false)

    cond do
      dirty == 0 ->
        %{app | status_message: "No pending changes to commit"}

      is_nil(profile) or not is_binary(tbl) or tbl == "" ->
        %{app | status_message: "❌ Cannot commit: no active database table selected"}

      true ->
        case SafeMode.check_mutation(profile, confirmed: skip_safe_mode?) do
          {:error, {:safe_mode_blocked, msg}} ->
            %{app | status_message: "🔒 #{msg}"}

          {:confirm, reason} ->
            modal =
              ConfirmModal.new(
                kind: :confirm_safe_commit,
                tab_id: app.active_tab_id,
                tab_name: tbl,
                dirty_count: dirty,
                payload: %{reason: reason},
                focused_field: :cancel_button
              )

            StateHelpers.push_modal(app, modal)

          :ok ->
            do_commit_staged_changes(app, grid, profile, schema, tbl)
        end
    end
  end

  def commit_staged_changes(app, _opts), do: app

  defp do_commit_staged_changes(app, grid, profile, schema, tbl) do
    qualified = Sidebar.qualify_table(profile.driver, tbl, schema)

    pks =
      if grid.primary_keys != [] do
        grid.primary_keys
      else
        case Strata.DataStore.get_schema_cache(profile.id, schema, tbl) do
          {:ok, %{primary_keys: cached}} -> cached
          _ -> []
        end
      end

    case Strata.QueryBuilder.build_batch(
           profile.driver,
           qualified,
           grid.columns,
           DataGrid.base_rows(grid),
           pending_edits: grid.pending_edits,
           pending_inserts: grid.pending_inserts,
           pending_deletes: grid.pending_deletes,
           primary_keys: pks
         ) do
      {:ok, statements} ->
        req_id = System.unique_integer([:positive])
        caller = self()

        Strata.TaskRunner.start(fn ->
          res = Strata.ConnectionWorker.execute_transaction_for_profile(profile, statements)
          send(caller, {:commit_finished, req_id, profile.id, schema, tbl, res})
        end)

        %{
          app
          | status_message: "⏳ Committing #{length(statements)} statement(s) to '#{tbl}'..."
        }

      {:error, reason} ->
        %{
          app
          | status_message: "❌ Cannot build commit SQL: #{Strata.Formatter.format_error(reason)}"
        }
    end
  end

  @doc "Exports current grid rows to CSV/JSON/SQL."
  def export_grid_data(app, modal, format, file_path, scope) do
    grid = app.datagrid_state || DataGrid.new()

    rows =
      case scope do
        :visible ->
          layout = Renderer.layout(app.window_size, app.active_view)
          %{grid_area: grid_area} = Renderer.datagrid_areas(layout.datagrid, app)
          vh = max(1, grid_area.height - 3)
          DataGrid.visible_rows(grid, vh)

        _ ->
          grid.rows
      end

    formatted =
      ExportModal.format_export(modal, grid.columns, rows,
        table_name: app.selected_table || "export_table"
      )

    case File.write(file_path, formatted) do
      :ok ->
        %{
          app
          | status_message: "📤 Exported #{length(rows)} rows (#{format}) to #{file_path}"
        }

      {:error, reason} ->
        %{app | status_message: "❌ Export failed: #{Strata.Formatter.format_error(reason)}"}
    end
  end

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

      Strata.TaskRunner.start(fn ->
        result =
          Sidebar.fetch_table_chunk(profile, table_name, offset, batch_size,
            schema: schema,
            order_by: grid.sort_by
          )

        send(target_pid, {:table_chunk_loaded, tab_id, table_name, offset, result})
      end)

      %{
        app
        | datagrid_state: %{grid | loading_more: true},
          status_message: "Loading more rows for '#{table_name}'..."
      }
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

  # --- Async Result Handlers ---

  @doc "Applies `:table_data_loaded` message onto state."
  def handle_table_data_loaded(state, req_id, profile_id, schema, table_name, result) do
    case StateHelpers.find_tab_by_request(state.tabs, req_id, table_name) do
      %{id: tab_id} ->
        state = StateHelpers.cancel_throbber_timer(state)

        case result do
          {:ok, cols, rows} ->
            has_more = length(rows) == 100
            Strata.DataStore.put_table_cache(profile_id, schema, table_name, cols, rows, has_more)

            cached_pks =
              case Strata.DataStore.get_schema_cache(profile_id, schema, table_name) do
                {:ok, %{primary_keys: pks}} -> pks
                _ -> []
              end

            grid =
              DataGrid.new(cols, rows,
                batch_size: 100,
                has_more: has_more,
                loading_more: false,
                primary_keys: cached_pks
              )
              |> DataGrid.maybe_promote_to_ets(tab_id)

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
              | datagrid_state: %{tab.datagrid_state | primary_keys: schema_info.primary_keys}
            }
          else
            tab
          end
        end)

      s = %{s | tabs: updated_tabs}

      case Enum.find(updated_tabs, &(&1.id == s.active_tab_id)) do
        nil -> s
        active -> StateHelpers.hydrate_tab(s, active)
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
                  %DataGrid{} = g -> %{g | primary_keys: schema_info.primary_keys}
                  other -> other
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
                selected_cell: {0, min(old_c, max_c)},
                col_offset: min(old_col_offset, max_c),
                mode: old_mode
              )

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
              %{tab | datagrid_state: %{tab.datagrid_state | loading_more: false}}
            end)
            |> Map.put(:status_message, "❌ Sort error: #{msg}")
        end

      nil ->
        state
    end
  end

  @doc "Applies `:commit_finished` message onto state."
  def handle_commit_finished(state, profile_id, schema, table_name, result) do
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
            |> load_table_async(target_table, refresh: true)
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
            |> load_table_async(table_name, refresh: true)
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
