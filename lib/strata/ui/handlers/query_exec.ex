defmodule Strata.UI.Handlers.QueryExec do
  @moduledoc """
  Handlers for SQL query execution, pagination, cancellation (`Ctrl+X`), query plan analysis
  (`EXPLAIN` / `EXPLAIN ANALYZE`), query bookmarks, and multi-connection Fan-out queries.
  """

  alias Strata.Core.SafeMode
  alias Strata.UI.Components.{ConfirmModal, DataGrid}
  alias Strata.UI.Handlers.Sidebar, as: SidebarHandler
  alias Strata.UI.StateHelpers

  @ets_offload_threshold 200

  @doc "Runs SQL query or refreshes active table view depending on active tab kind."
  def run_or_refresh_active(app, refresh_table_fn) when is_function(refresh_table_fn, 1) do
    if StateHelpers.active_tab_kind(app) == :query do
      execute_sql_query(app)
    else
      refresh_table_fn.(app)
    end
  end

  @doc "Asynchronously executes active SQL tab content (with SafeMode checks)."
  def execute_sql_query_async(app, opts \\ []) do
    run_sql_query(app, Keyword.put(opts, :async?, true))
  end

  @doc "Synchronously executes active SQL tab content (with SafeMode checks)."
  def execute_sql_query(app, opts \\ []) do
    run_sql_query(app, Keyword.put(opts, :async?, false))
  end

  defp run_sql_query(app, opts) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)
    sql = if tab, do: String.trim(Map.get(tab, :content, "")), else: ""
    async? = Keyword.get(opts, :async?, false)
    skip_safe_mode? = Keyword.get(opts, :skip_safe_mode, false)

    if sql == "" do
      %{app | status_message: "⚠️ Cannot execute empty SQL query"}
    else
      profile = StateHelpers.resolve_tab_profile(app, tab)

      if profile do
        case SafeMode.check_sql(profile, sql, confirmed: skip_safe_mode?) do
          {:error, {:safe_mode_blocked, msg}} ->
            err_grid =
              DataGrid.new(["blocked"], [["🔒 #{msg}"]], has_more: false, loading_more: false)

            app
            |> StateHelpers.update_tab_by_id(tab.id, fn t ->
              Map.merge(t, %{
                datagrid_state: err_grid,
                last_query_error: msg,
                query_running?: false
              })
            end)
            |> Map.put(:status_message, "🔒 #{msg}")

          {:confirm, reason} ->
            modal =
              ConfirmModal.new(
                kind: :confirm_safe_write_sql,
                tab_id: tab.id,
                tab_name: profile.name || "Database",
                payload: %{sql: sql, reason: reason, async?: async?},
                focused_field: :cancel_button
              )

            StateHelpers.push_modal(app, modal)

          :ok ->
            dispatch_sql_execution(app, tab, profile, sql, async?)
        end
      else
        %{app | status_message: "❌ No active database connection configured"}
      end
    end
  end

  defp dispatch_sql_execution(app, tab, profile, sql, true) do
    caller = self()
    tab_id = tab.id
    req_id = System.unique_integer([:positive])
    ddl? = Regex.match?(~r/^\s*(CREATE|DROP|ALTER|TRUNCATE)\b/i, sql)

    app =
      StateHelpers.update_tab_by_id(app, tab_id, fn t ->
        Map.merge(t, %{
          profile_id: Map.get(t, :profile_id) || profile.id,
          executed_sql: sql,
          query_request_id: req_id,
          query_running?: true
        })
      end)

    Strata.TaskRunner.start(fn ->
      start_time = System.monotonic_time(:millisecond)

      res =
        Strata.Core.QueryService.execute_paginated(profile, sql, 100)
        |> maybe_offload_to_ets(tab_id)

      elapsed = max(1, System.monotonic_time(:millisecond) - start_time)
      send(caller, {:sql_query_finished, req_id, tab_id, elapsed, profile, ddl?, res})
    end)

    %{app | status_message: "⏳ Executing SQL query... (ctrl+x to cancel)"}
  end

  defp dispatch_sql_execution(app, tab, profile, sql, false) do
    req_id = System.unique_integer([:positive])

    app =
      StateHelpers.update_tab_by_id(app, tab.id, fn t ->
        Map.merge(t, %{
          profile_id: Map.get(t, :profile_id) || profile.id,
          executed_sql: sql,
          query_request_id: req_id
        })
      end)

    start_time = System.monotonic_time(:millisecond)
    res = Strata.Core.QueryService.execute_paginated(profile, sql, 100)
    elapsed = max(1, System.monotonic_time(:millisecond) - start_time)
    apply_sql_query_result(app, tab.id, elapsed, res)
  end

  @doc "Cancels an in-flight async SQL query on the active tab via `:control` backend cancellation."
  def cancel_active_query(app) do
    tab = StateHelpers.active_tab(app)

    if tab && Map.get(tab, :query_running?, false) do
      profile = StateHelpers.resolve_tab_profile(app, tab)
      caller = self()
      tab_id = tab.id

      status =
        if profile do
          Strata.TaskRunner.start(fn ->
            res = Strata.ConnectionWorker.cancel_active_query(profile)
            send(caller, {:query_cancel_finished, tab_id, res})
          end)

          "⏳ Cancelling active SQL query..."
        else
          "🛑 Cancelled active SQL query"
        end

      app
      |> StateHelpers.update_tab_by_id(tab_id, fn t ->
        Map.merge(t, %{query_running?: false, query_request_id: :cancelled})
      end)
      |> Map.put(:status_message, status)
    else
      app
    end
  end

  @doc "Updates status message when asynchronous backend query cancellation completes."
  def handle_cancel_finished(state, _tab_id, :ok) do
    %{state | status_message: "🛑 Cancelled active SQL query"}
  end

  def handle_cancel_finished(state, _tab_id, {:error, :cancel_not_supported}) do
    %{state | status_message: "⚠️ Stopped locally (backend cancel not supported)"}
  end

  def handle_cancel_finished(state, _tab_id, {:error, reason}) do
    msg = Strata.Formatter.format_error(reason)
    %{state | status_message: "⚠️ Backend cancel failed: #{msg}"}
  end

  @doc "Applies `:sql_query_finished` message onto state and optionally triggers schema refresh."
  def handle_sql_query_finished(state, req_id, tab_id, elapsed, profile, ddl?, result) do
    tab = Enum.find(state.tabs, &(&1.id == tab_id))
    current_req_id = tab && Map.get(tab, :query_request_id)

    if tab && current_req_id != :cancelled && current_req_id in [req_id, nil] do
      handle_sql_query_finished(state, tab_id, elapsed, profile, ddl?, result)
    else
      state
    end
  end

  def handle_sql_query_finished(state, tab_id, elapsed, profile, ddl?, result) do
    state = apply_sql_query_result(state, tab_id, elapsed, result)

    needs_schema_load? =
      ddl? or
        (profile != nil and SidebarHandler.idle_connection_node?(state.sidebar.nodes, profile.id))

    if needs_schema_load? and match?({:ok, _}, result) and profile != nil do
      SidebarHandler.refresh_connection_schema_async(state, profile)
    else
      state
    end
  end

  @doc "Applies a synchronous or async SQL query result onto `tab_id`."
  def apply_sql_query_result(state, tab_id, elapsed, result) do
    case result do
      {:ok, %{columns: cols, rows: rows} = res_map} ->
        has_more? = Map.get(res_map, :has_more, false)
        ets_tab_id = Map.get(res_map, :ets_tab_id)
        num_rows = Map.get(res_map, :num_rows)
        row_count = Map.get(res_map, :total_count, length(rows))

        grid =
          DataGrid.new(cols, rows,
            ets_tab_id: ets_tab_id,
            ets_row_count: row_count,
            has_more: has_more?,
            loading_more: false,
            batch_size: 100
          )

        if is_nil(ets_tab_id), do: Strata.DataStore.delete_tab_grid(tab_id)

        more_hint = if has_more?, do: "+", else: ""
        history_count = if cols == [] and is_integer(num_rows), do: num_rows, else: row_count
        record_query_history(state, tab_id, elapsed, :ok, history_count)

        status_msg =
          if cols == [] and is_integer(num_rows) do
            "⚡ Query executed successfully (#{num_rows} row(s) affected in #{elapsed}ms)"
          else
            "⚡ Query executed successfully (#{row_count}#{more_hint} rows in #{elapsed}ms)"
          end

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn tab ->
          Map.merge(tab, %{datagrid_state: grid, last_query_error: nil, query_running?: false})
        end)
        |> Map.put(:status_message, status_msg)

      {:error, reason} ->
        msg = Strata.Formatter.format_error(reason)
        err_grid = DataGrid.new(["error"], [[msg]], has_more: false, loading_more: false)
        Strata.DataStore.delete_tab_grid(tab_id)
        record_query_history(state, tab_id, elapsed, :error, 0)

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn tab ->
          Map.merge(tab, %{datagrid_state: err_grid, last_query_error: msg, query_running?: false})
        end)
        |> Map.put(:status_message, "❌ SQL Error: #{msg}")
    end
  end

  @doc "Triggers loading the next batch of rows for a paginated SQL query result."
  def load_more_query_data(
        %{
          active_view: :query_view,
          datagrid_state: %DataGrid{has_more: true, loading_more: false} = grid
        } = app
      ) do
    tab = StateHelpers.active_tab(app)
    executed_sql = tab && Map.get(tab, :executed_sql)
    profile = StateHelpers.resolve_tab_profile(app, tab)
    batch_size = grid.batch_size || 100
    offset = DataGrid.base_row_count(grid)

    with true <- is_binary(executed_sql) and String.trim(executed_sql) != "",
         %Strata.ConnectionProfile{} <- profile,
         {:paginated, wrapped_sql, _limit} <-
           Strata.QueryBuilder.paginate_select_query(executed_sql, batch_size, offset) do
      target_pid = self()
      tab_id = tab.id
      req_id = Map.get(tab, :query_request_id)

      Strata.TaskRunner.start(fn ->
        chunk_res =
          case Strata.ConnectionWorker.execute_query_for_profile(profile, wrapped_sql) do
            {:ok, %{rows: rows}} ->
              has_more? = length(rows) > batch_size
              {:ok, %{rows: Enum.take(rows, batch_size), has_more: has_more?}}

            {:error, reason} ->
              {:error, reason}
          end

        send(target_pid, {:query_chunk_loaded, tab_id, req_id, offset, chunk_res})
      end)

      %{
        app
        | datagrid_state: %{grid | loading_more: true},
          status_message: "Loading more query rows..."
      }
    else
      _ -> app
    end
  end

  def load_more_query_data(app), do: app

  @doc "Applies `:query_chunk_loaded` message onto state."
  def apply_query_chunk_loaded(state, tab_id, req_id, result) do
    state = StateHelpers.persist_active_tab(state)

    case Enum.find(state.tabs, &(&1.id == tab_id)) do
      %{kind: :query, datagrid_state: %DataGrid{} = grid} = tab ->
        current_req_id = Map.get(tab, :query_request_id)

        if req_id != nil and (current_req_id == :cancelled or current_req_id not in [nil, req_id]) do
          state
        else
          case result do
            {:ok, %{rows: new_rows, has_more: has_more}} ->
              updated_grid =
                grid
                |> DataGrid.append_rows(new_rows, has_more, dedup: false)
                |> DataGrid.maybe_promote_to_ets(tab_id)

              state
              |> StateHelpers.update_tab_by_id(tab_id, fn t ->
                %{t | datagrid_state: updated_grid}
              end)
              |> Map.put(
                :status_message,
                "Loaded +#{length(new_rows)} rows (Total: #{DataGrid.base_row_count(updated_grid)} rows)"
              )

            {:error, reason} ->
              msg = Strata.Formatter.format_error(reason)

              state
              |> StateHelpers.update_tab_by_id(tab_id, fn t ->
                %{t | datagrid_state: %{t.datagrid_state | loading_more: false}}
              end)
              |> Map.put(:status_message, "Error loading more query rows: #{msg}")
          end
        end

      _ ->
        state
    end
  end

  @doc "Runs EXPLAIN / EXPLAIN ANALYZE on active query tab SQL via `Core.QueryService.explain/3`."
  def explain_active_sql(app, opts \\ []) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)
    sql = if tab, do: String.trim(Map.get(tab, :content, "")), else: ""

    if sql == "" do
      %{app | status_message: "⚠️ Cannot explain empty SQL query"}
    else
      case StateHelpers.resolve_tab_profile(app, tab) do
        nil ->
          %{app | status_message: "❌ No active database connection configured"}

        profile ->
          analyze? = Keyword.get(opts, :analyze, true) and SafeMode.classify_sql(sql).read_only?
          caller = self()
          tab_id = tab.id

          Strata.TaskRunner.start(fn ->
            res = Strata.Core.QueryService.explain(profile, sql, analyze: analyze?)
            send(caller, {:explain_query_finished, tab_id, res})
          end)

          %{app | status_message: "🧠 Running query plan analysis..."}
      end
    end
  end

  @doc "Applies `:explain_query_finished` message onto tab DataGrid, highlighting detected hotspots."
  def handle_explain_query_finished(state, tab_id, res) do
    case res do
      {:ok, %{columns: cols, rows: rows, elapsed_ms: elapsed, explain_sql: exp_sql} = info} ->
        hotspots =
          Map.get(info, :hotspots) || Strata.Core.QueryService.analyze_explain_hotspots(rows)

        hotspot_rows = Map.get(hotspots, :hotspot_rows, [])
        reasons = Map.get(hotspots, :reasons, [])
        col_count = max(1, length(cols))

        diff_cells =
          for r <- hotspot_rows, c <- 0..(col_count - 1), into: MapSet.new(), do: {r, c}

        grid =
          DataGrid.new(cols, rows,
            has_more: false,
            loading_more: false,
            diff_cells: diff_cells
          )

        hotspot_note =
          if hotspot_rows != [] do
            " · ⚠️ #{length(hotspot_rows)} hotspot(s): #{Enum.join(reasons, ", ")}"
          else
            " · ✅ No obvious plan hotspots"
          end

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn t ->
          Map.merge(t, %{datagrid_state: grid, last_query_error: nil})
        end)
        |> then(fn s ->
          if s.active_tab_id == tab_id, do: %{s | datagrid_state: grid}, else: s
        end)
        |> Map.put(
          :status_message,
          "🧠 #{exp_sql} (#{elapsed}ms · #{length(rows)} plan rows#{hotspot_note})"
        )

      {:error, reason} ->
        msg = Strata.Formatter.format_error(reason)
        err_grid = DataGrid.new(["error"], [[msg]], has_more: false, loading_more: false)
        Strata.DataStore.delete_tab_grid(tab_id)

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn t ->
          Map.merge(t, %{datagrid_state: err_grid, last_query_error: msg})
        end)
        |> Map.put(:status_message, "❌ Explain failed: #{msg}")
    end
  end

  @doc "Saves the active query editor SQL as a bookmarked query in `QueryHistoryStore`."
  def save_current_sql_bookmark(app, opts \\ []) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)
    sql = Keyword.get(opts, :sql) || if(tab, do: Map.get(tab, :content, ""), else: "")
    sql = String.trim(sql || "")

    cond do
      sql == "" ->
        %{app | status_message: "⚠️ Cannot save empty SQL query"}

      Process.whereis(Strata.QueryHistoryStore) ->
        profile = StateHelpers.resolve_tab_profile(app, tab)
        custom_title = Keyword.get(opts, :title) |> to_string() |> String.trim()

        title =
          if custom_title != "",
            do: custom_title,
            else: Map.get(tab || %{}, :name) || "Saved Query"

        _ =
          Strata.QueryHistoryStore.save_query(%{
            sql: sql,
            title: title,
            profile_id: Keyword.get(opts, :profile_id) || (profile && profile.id),
            profile_name: Keyword.get(opts, :profile_name) || (profile && profile.name) || "Query"
          })

        %{app | status_message: "★ Saved '#{title}' to Query Bookmarks (ctrl+h to open)"}

      true ->
        %{app | status_message: "⚠️ Query history store not active"}
    end
  end

  @doc """
  Executes the active read-only SQL query across all configured connections concurrently via
  `Strata.Core.QueryService.fan_out/3`.
  """
  @spec fanout_active_sql(map(), keyword()) :: map()
  def fanout_active_sql(app, opts \\ []) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)

    sql =
      if tab,
        do: String.trim(Map.get(tab, :content) || Map.get(tab, :executed_sql) || ""),
        else: ""

    profiles =
      Keyword.get_lazy(opts, :profiles, fn ->
        all =
          if Process.whereis(Strata.ConfigStore), do: Strata.ConfigStore.list_profiles(), else: []

        statuses = Map.get(app, :connection_statuses, %{})
        connected = Enum.filter(all, &(Map.get(statuses, &1.id) == :connected))
        if connected != [], do: connected, else: all
      end)

    cond do
      sql == "" ->
        %{app | status_message: "⚠️ Enter a read-only SELECT query before Fan-out"}

      profiles == [] ->
        %{app | status_message: "❌ No database connections available for Fan-out"}

      not SafeMode.classify_sql(sql).read_only? ->
        %{app | status_message: "🔒 Fan-out query only permits read-only SELECT statements"}

      true ->
        caller = self()
        tab_id = (tab && tab.id) || app.active_tab_id

        Strata.TaskRunner.start(fn ->
          start_ms = System.monotonic_time(:millisecond)
          res = Strata.Core.QueryService.fan_out(profiles, sql)
          elapsed = max(1, System.monotonic_time(:millisecond) - start_ms)
          send(caller, {:fanout_query_finished, tab_id, sql, elapsed, res})
        end)

        %{
          app
          | status_message: "🌐 Fan-out executing across #{length(profiles)} connection(s)..."
        }
    end
  end

  @doc "Applies `:fanout_query_finished` aggregated results onto `tab_id` DataGrid."
  def handle_fanout_query_finished(state, tab_id, _sql, elapsed, res) do
    case res do
      {:ok, entries} when is_list(entries) ->
        {cols, rows} = format_fanout_grid(entries)
        grid = DataGrid.new(cols, rows, has_more: false, loading_more: false)
        ok_cnt = Enum.count(entries, &(&1.status == :ok))

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn t ->
          Map.merge(t, %{datagrid_state: grid, last_query_error: nil})
        end)
        |> then(fn s ->
          if s.active_tab_id == tab_id, do: %{s | datagrid_state: grid}, else: s
        end)
        |> Map.put(
          :status_message,
          "🌐 Fan-out complete: #{ok_cnt}/#{length(entries)} DB(s) ok · #{length(rows)} row(s) in #{elapsed}ms"
        )

      {:error, reason} ->
        msg = Strata.Formatter.format_error(reason)
        err_grid = DataGrid.new(["error"], [[msg]], has_more: false, loading_more: false)
        Strata.DataStore.delete_tab_grid(tab_id)

        state
        |> StateHelpers.update_tab_by_id(tab_id, fn t ->
          Map.merge(t, %{datagrid_state: err_grid, last_query_error: msg})
        end)
        |> Map.put(:status_message, "❌ Fan-out blocked: #{msg}")
    end
  end

  defp maybe_offload_to_ets({:ok, %{columns: cols, rows: rows} = res_map}, tab_id)
       when is_binary(tab_id) and is_list(rows) do
    if length(rows) > @ets_offload_threshold and Strata.DataStore.available?() do
      total_count = Strata.DataStore.put_tab_grid(tab_id, cols, rows)

      {:ok,
       res_map
       |> Map.put(:rows, Enum.take(rows, 50))
       |> Map.put(:ets_tab_id, tab_id)
       |> Map.put(:total_count, total_count)}
    else
      {:ok, res_map}
    end
  end

  defp maybe_offload_to_ets(other, _tab_id), do: other

  defp record_query_history(state, tab_id, elapsed, status, row_count) do
    if Process.whereis(Strata.QueryHistoryStore) do
      tab = Enum.find(state.tabs, &(&1.id == tab_id))
      sql = tab && Map.get(tab, :executed_sql)
      profile = tab && StateHelpers.resolve_tab_profile(state, tab)

      if is_binary(sql) and String.trim(sql) != "" do
        Strata.QueryHistoryStore.record(%{
          sql: sql,
          profile_id: profile && profile.id,
          profile_name: (profile && profile.name) || "Query",
          elapsed_ms: elapsed,
          status: status,
          row_count: row_count
        })
      end
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp format_fanout_grid(entries) do
    ok_entries = Enum.filter(entries, &(&1.status == :ok and &1.columns != []))

    first_cols =
      case ok_entries do
        [h | _] -> h.columns
        [] -> nil
      end

    all_match? =
      ok_entries != [] and length(ok_entries) == length(entries) and
        Enum.all?(ok_entries, &(&1.columns == first_cols))

    if all_match? do
      rows =
        Enum.flat_map(ok_entries, fn e ->
          Enum.map(e.rows, fn r -> [e.profile_name | r] end)
        end)

      {["_connection" | first_cols], rows}
    else
      cols = ["connection", "status", "rows", "elapsed_ms", "result"]

      rows =
        Enum.map(entries, fn e ->
          summary =
            if e.status == :ok do
              preview =
                case e.rows do
                  [first_row | _] ->
                    Enum.map_join(first_row, " | ", &Strata.Formatter.sanitize_cell/1)

                  [] ->
                    "(0 rows)"
                end

              String.slice(preview, 0, 80)
            else
              "ERROR: #{e.error}"
            end

          [e.profile_name, Atom.to_string(e.status), e.row_count, e.elapsed_ms, summary]
        end)

      {cols, rows}
    end
  end
end
