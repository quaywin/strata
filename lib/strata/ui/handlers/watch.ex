defmodule Strata.UI.Handlers.Watch do
  @moduledoc """
  Live Watch Mode handler with coalesced polling (`Process.send_after`), optional
  PostgreSQL `Postgrex.Notifications` push triggers (`LISTEN strata_watch_<table>`),
  and cell-level diff highlighting (`DataGrid.diff_cells`).
  """

  alias Strata.Core.{EnvResolver, SafeMode}
  alias Strata.{ConnectionProfile, DataStore, TaskRunner}
  alias Strata.UI.Components.{DataGrid, Sidebar}
  alias Strata.UI.StateHelpers

  @doc """
  Toggles live Watch Mode on the active `:table` or `:query` tab.
  """
  @spec toggle_watch_mode(map(), keyword()) :: map()
  def toggle_watch_mode(app, opts \\ []) do
    app = StateHelpers.persist_active_tab(app)
    tab = StateHelpers.active_tab(app)
    interval_ms = Keyword.get(opts, :interval_ms, 2_000)
    watch_limit = Keyword.get(opts, :watch_limit, 100)

    cond do
      is_nil(tab) ->
        %{app | status_message: "⚠️ No active tab to watch"}

      Map.get(tab, :watch_enabled?, false) ->
        stop_watch_resources(tab)

        grid =
          if tab.datagrid_state,
            do: %{
              tab.datagrid_state
              | diff_cells: MapSet.new(),
                version: tab.datagrid_state.version + 1
            },
            else: nil

        app
        |> StateHelpers.update_tab_by_id(tab.id, fn t ->
          Map.merge(t, %{
            watch_enabled?: false,
            watch_pending?: false,
            watch_timer: nil,
            watch_listener_pid: nil,
            datagrid_state: grid
          })
        end)
        |> then(fn s ->
          if grid && s.active_tab_id == tab.id, do: %{s | datagrid_state: grid}, else: s
        end)
        |> Map.put(:status_message, "👁️ Watch Mode paused")

      tab.kind == :table and is_binary(Map.get(tab, :table_name) || app.selected_table) ->
        stop_watch_resources(tab)
        profile = StateHelpers.resolve_tab_profile(app, tab)
        tbl = Map.get(tab, :table_name) || app.selected_table
        listener_pid = maybe_start_pg_listener(profile, tab.id, tbl, opts)
        effective_interval = if listener_pid, do: max(interval_ms, 5_000), else: interval_ms
        next_timer = Process.send_after(self(), {:watch_tick, tab.id}, effective_interval)

        listen_note =
          if listener_pid,
            do: "PG LISTEN active (fallback Poll #{div(effective_interval, 1000)}s)",
            else: "Poll #{div(effective_interval, 1000)}s"

        app
        |> StateHelpers.update_tab_by_id(tab.id, fn t ->
          Map.merge(t, %{
            watch_enabled?: true,
            watch_interval_ms: effective_interval,
            watch_limit: watch_limit,
            watch_pending?: false,
            watch_timer: next_timer,
            watch_listener_pid: listener_pid
          })
        end)
        |> Map.put(
          :status_message,
          "👁️ Watch Mode active (#{listen_note} · cap #{watch_limit} rows · w to stop)"
        )

      tab.kind == :query and
          String.trim(Map.get(tab, :executed_sql) || Map.get(tab, :content) || "") != "" ->
        sql = String.trim(Map.get(tab, :executed_sql) || Map.get(tab, :content) || "")
        profile = StateHelpers.resolve_tab_profile(app, tab)

        case SafeMode.check_sql(profile || %ConnectionProfile{}, sql, force_read_only: true) do
          :ok ->
            stop_watch_resources(tab)
            next_timer = Process.send_after(self(), {:watch_tick, tab.id}, interval_ms)

            app
            |> StateHelpers.update_tab_by_id(tab.id, fn t ->
              Map.merge(t, %{
                executed_sql: sql,
                watch_enabled?: true,
                watch_interval_ms: interval_ms,
                watch_limit: watch_limit,
                watch_pending?: false,
                watch_timer: next_timer,
                watch_listener_pid: nil
              })
            end)
            |> Map.put(
              :status_message,
              "👁️ Watch Mode active (Poll #{div(interval_ms, 1000)}s · cap #{watch_limit} rows · w to stop)"
            )

          {:error, {:safe_mode_blocked, msg}} ->
            %{app | status_message: "🔒 Watch Mode only permits read-only SELECT queries (#{msg})"}
        end

      true ->
        %{app | status_message: "⚠️ Run a SELECT query or open a table before starting Watch Mode"}
    end
  end

  @doc "Cancels Watch timers and stops any active PG notification listener for `tab`."
  @spec stop_watch_for_tab(map() | nil) :: :ok
  def stop_watch_for_tab(nil), do: :ok
  def stop_watch_for_tab(tab), do: stop_watch_resources(tab)

  @doc "Coalesced poll tick handler for Watch Mode."
  @spec handle_watch_tick(map(), String.t()) :: map()
  def handle_watch_tick(state, tab_id) do
    trigger_watch_refresh(state, tab_id, reschedule?: true)
  end

  @doc "Handles push notification `{:watch_notify, tab_id, payload}` from `Postgrex.Notifications`."
  @spec handle_watch_notify(map(), String.t(), term()) :: map()
  def handle_watch_notify(state, tab_id, _payload) do
    trigger_watch_refresh(state, tab_id, reschedule?: false)
  end

  @doc "Applies `:watch_result_loaded` snapshot and highlights changed cells via `diff_cells`."
  @spec handle_watch_result(map(), String.t(), {:ok, map()} | {:error, term()}) :: map()
  def handle_watch_result(state, tab_id, result) do
    tab = Enum.find(state.tabs || [], &(&1.id == tab_id))

    if is_nil(tab) do
      state
    else
      case result do
        {:ok, %{columns: cols, rows: new_rows} = res_map} ->
          old_grid =
            if state.active_tab_id == tab_id,
              do: state.datagrid_state,
              else: Map.get(tab, :datagrid_state)

          old_rows =
            if match?(%DataGrid{}, old_grid) do
              watch_cap = max(Map.get(tab, :watch_limit, 100) || 100, length(new_rows))
              DataGrid.effective_rows_slice(old_grid, 0, watch_cap)
            else
              []
            end

          pks = (old_grid && old_grid.primary_keys) || []

          pk_indices =
            Enum.flat_map(pks, fn pk ->
              case Enum.find_index(cols, &(to_string(&1) == to_string(pk))) do
                nil -> []
                idx -> [idx]
              end
            end)

          diff_cells =
            if (old_rows != [] and old_grid) && old_grid.columns == cols do
              DataGrid.compute_diff_cells(old_rows, new_rows, pk_indices)
            else
              MapSet.new()
            end

          has_more? = Map.get(res_map, :has_more, false)

          new_grid =
            DataGrid.new(cols, new_rows,
              has_more: has_more?,
              loading_more: false,
              primary_keys: pks,
              sort_by: old_grid && old_grid.sort_by,
              scroll_offset: (old_grid && old_grid.scroll_offset) || 0,
              col_offset: (old_grid && old_grid.col_offset) || 0,
              selected_cell: (old_grid && old_grid.selected_cell) || {0, 0},
              mode: (old_grid && old_grid.mode) || :browsing,
              diff_cells: diff_cells
            )
            |> DataGrid.maybe_promote_to_ets(tab_id)

          diff_cnt = MapSet.size(diff_cells)

          status_msg =
            if diff_cnt > 0,
              do: "👁️ Watch update: #{diff_cnt} cell(s) changed",
              else: "👁️ Watch active (#{DataGrid.base_row_count(new_grid)} rows · no changes)"

          state
          |> StateHelpers.update_tab_by_id(tab_id, fn t ->
            Map.merge(t, %{watch_pending?: false, datagrid_state: new_grid})
          end)
          |> then(fn s ->
            if s.active_tab_id == tab_id, do: %{s | datagrid_state: new_grid}, else: s
          end)
          |> Map.put(:status_message, status_msg)

        {:error, reason} ->
          msg = Strata.Formatter.format_error(reason)

          state
          |> StateHelpers.update_tab_by_id(tab_id, &Map.put(&1, :watch_pending?, false))
          |> Map.put(:status_message, "⚠️ Watch refresh error: #{msg}")
      end
    end
  end

  # --- Private Helpers ---

  defp trigger_watch_refresh(state, tab_id, opts) do
    reschedule? = Keyword.get(opts, :reschedule?, true)
    tab = Enum.find(state.tabs || [], &(&1.id == tab_id))

    cond do
      is_nil(tab) or not Map.get(tab, :watch_enabled?, false) ->
        state

      Map.get(tab, :watch_pending?, false) ->
        if reschedule? do
          interval = Map.get(tab, :watch_interval_ms, 2_000)
          next_timer = Process.send_after(self(), {:watch_tick, tab_id}, interval)
          StateHelpers.update_tab_by_id(state, tab_id, &Map.put(&1, :watch_timer, next_timer))
        else
          state
        end

      true ->
        profile = StateHelpers.resolve_tab_profile(state, tab)
        interval = Map.get(tab, :watch_interval_ms, 2_000)

        next_timer =
          if reschedule?,
            do: Process.send_after(self(), {:watch_tick, tab_id}, interval),
            else: Map.get(tab, :watch_timer)

        caller = self()
        watch_limit = Map.get(tab, :watch_limit, 100) || 100
        watch_query = build_watch_query(tab, profile, watch_limit)

        if profile && watch_query != nil do
          {sql, params} = watch_query

          TaskRunner.start(fn ->
            res = execute_watch_query(tab, profile, watch_limit, sql, params)
            send(caller, {:watch_result_loaded, tab_id, res})
          end)

          StateHelpers.update_tab_by_id(state, tab_id, fn t ->
            Map.merge(t, %{watch_pending?: true, watch_timer: next_timer})
          end)
        else
          StateHelpers.update_tab_by_id(state, tab_id, &Map.put(&1, :watch_timer, next_timer))
        end
    end
  end

  defp stop_watch_resources(tab) do
    if timer = Map.get(tab, :watch_timer), do: Process.cancel_timer(timer)

    if lpid = Map.get(tab, :watch_listener_pid) do
      if is_pid(lpid) and Process.alive?(lpid) do
        send(lpid, :stop)
      end
    end

    :ok
  end

  defp maybe_start_pg_listener(
         %ConnectionProfile{driver: driver} = raw_profile,
         tab_id,
         table_name,
         opts
       )
       when is_binary(table_name) and table_name != "" do
    if Strata.Adapter.normalize_driver(driver) == :postgres and
         Keyword.get(opts, :pg_listen, true) do
      app_pid = self()
      channel = sanitize_pg_channel("strata_watch_" <> table_name)
      resolved = EnvResolver.resolve_profile(raw_profile)

      spawn(fn ->
        Process.flag(:trap_exit, true)
        app_ref = Process.monitor(app_pid)
        run_pg_notification_loop(resolved, channel, tab_id, app_pid, app_ref, 1_000)
      end)
    else
      nil
    end
  end

  defp maybe_start_pg_listener(_profile, _tab_id, _table_name, _opts), do: nil

  @doc false
  @spec next_backoff_ms(pos_integer()) :: pos_integer()
  def next_backoff_ms(1_000), do: 2_000
  def next_backoff_ms(2_000), do: 5_000
  def next_backoff_ms(_), do: 10_000

  defp run_pg_notification_loop(resolved, channel, tab_id, app_pid, app_ref, backoff_ms) do
    {host, port} =
      case DataStore.get_tunnel_endpoint(resolved.id) do
        {:ok, h, p} -> {h, p}
        :miss -> {resolved.host || "localhost", resolved.port || 5432}
      end

    pg_opts = Strata.Adapter.Postgres.pg_opts(resolved, host, port)
    _ = Application.ensure_all_started(:postgrex)

    connect_res =
      try do
        with {:ok, pid} <- Postgrex.Notifications.start_link(pg_opts),
             {:ok, ref} <- Postgrex.Notifications.listen(pid, channel) do
          {:ok, pid, ref}
        else
          {:error, reason} -> {:error, reason}
          other -> {:error, other}
        end
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    case connect_res do
      {:ok, pid, ref} ->
        case pg_listen_loop(pid, ref, app_ref, tab_id, app_pid) do
          :stop ->
            :ok

          :reconnect ->
            case wait_pg_backoff(app_ref, app_pid, 1_000) do
              :stop ->
                :ok

              :retry ->
                run_pg_notification_loop(resolved, channel, tab_id, app_pid, app_ref, 2_000)
            end
        end

      {:error, _reason} ->
        case wait_pg_backoff(app_ref, app_pid, backoff_ms) do
          :stop ->
            :ok

          :retry ->
            run_pg_notification_loop(
              resolved,
              channel,
              tab_id,
              app_pid,
              app_ref,
              next_backoff_ms(backoff_ms)
            )
        end
    end
  end

  defp wait_pg_backoff(app_ref, app_pid, delay_ms) do
    receive do
      {:DOWN, ^app_ref, :process, ^app_pid, _reason} -> :stop
      :stop -> :stop
    after
      delay_ms -> :retry
    end
  end

  defp pg_listen_loop(notif_pid, ref, app_ref, tab_id, app_pid) do
    receive do
      {:notification, ^notif_pid, ^ref, _channel, payload} ->
        send(app_pid, {:watch_notify, tab_id, payload})
        pg_listen_loop(notif_pid, ref, app_ref, tab_id, app_pid)

      {:EXIT, ^notif_pid, _reason} ->
        :reconnect

      {:DOWN, ^app_ref, :process, ^app_pid, _reason} ->
        stop_pg_notif(notif_pid)
        :stop

      :stop ->
        stop_pg_notif(notif_pid)
        :stop
    end
  end

  defp stop_pg_notif(pid) when is_pid(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal, 500)
  catch
    _, _ -> :ok
  end

  defp sanitize_pg_channel(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_]/, "_")
    |> String.slice(0, 60)
  end

  defp execute_watch_query(%{kind: :table} = tab, profile, watch_limit, sql, params) do
    filter = Map.get(tab, :active_filter)
    grid = Map.get(tab, :datagrid_state)
    cols = (grid && grid.columns) || []

    cond do
      is_map(filter) and Map.has_key?(filter, :mode) and cols != [] ->
        Strata.UI.Handlers.FilterQuery.execute_filter_page(
          profile,
          Map.get(tab, :schema),
          Map.get(tab, :table_name),
          cols,
          filter,
          batch_size: watch_limit,
          offset: 0,
          order_by: grid && grid.sort_by,
          sample_row: (grid && List.first(grid.rows)) || []
        )

      params != [] ->
        run_bounded_query(profile, sql, params, watch_limit)

      true ->
        Strata.Core.QueryService.execute_paginated(profile, sql, watch_limit)
    end
  end

  defp execute_watch_query(_tab, profile, watch_limit, sql, []) do
    Strata.Core.QueryService.execute_paginated(profile, sql, watch_limit)
  end

  defp execute_watch_query(_tab, profile, watch_limit, sql, params) do
    run_bounded_query(profile, sql, params, watch_limit)
  end

  defp run_bounded_query(profile, sql, params, watch_limit) do
    case Strata.ConnectionWorker.execute_query_for_profile(profile, sql, params) do
      {:ok, %{columns: cols, rows: rows}} ->
        has_more? = length(rows) > watch_limit
        {:ok, %{columns: cols, rows: Enum.take(rows, watch_limit), has_more: has_more?}}

      other ->
        other
    end
  end

  @doc false
  def build_watch_query(%{kind: :query} = tab, _profile, _watch_limit) do
    sql = String.trim(Map.get(tab, :executed_sql) || Map.get(tab, :content) || "")
    if sql == "", do: nil, else: {sql, []}
  end

  def build_watch_query(%{kind: :table} = tab, %ConnectionProfile{} = profile, watch_limit) do
    tbl = Map.get(tab, :table_name)
    schema = Map.get(tab, :schema)
    qualified = Sidebar.qualify_table(profile.driver, tbl, schema)
    filter = Map.get(tab, :active_filter)
    grid = Map.get(tab, :datagrid_state)
    cols = (grid && grid.columns) || []
    sort_by = grid && grid.sort_by
    sample_row = (grid && List.first(grid.rows)) || []

    cond do
      is_map(filter) and is_binary(Map.get(filter, :where_clause)) ->
        {"SELECT * FROM #{qualified} WHERE #{filter.where_clause}", []}

      is_map(filter) and Map.has_key?(filter, :mode) and cols != [] ->
        col_types = Strata.QueryBuilder.column_type_map(profile.id, schema, tbl)

        case Strata.QueryBuilder.build_filter_select(
               profile.driver,
               qualified,
               cols,
               filter,
               order_by: sort_by,
               limit: watch_limit + 1,
               offset: 0,
               sample_row: sample_row,
               column_types: col_types
             ) do
          {:ok, {sql, params}} -> {sql, params}
          _ -> {"SELECT * FROM #{qualified}", []}
        end

      true ->
        {"SELECT * FROM #{qualified}", []}
    end
  end

  def build_watch_query(_, _, _), do: nil
end
