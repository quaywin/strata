defmodule Strata.DataStore do
  @moduledoc """
  ETS-backed storage for tabular query results, table data caching, schema metadata,
  prefetched column indexes, and runtime connection metadata.
  Splits workloads across dedicated ETS tables so `cached_columns/1` and `tab_grid`
  operations never scan unrelated entries.
  """
  use GenServer

  @table_name :strata_data_store
  @tab_grids_table :strata_tab_grids
  @table_cache_table :strata_table_cache
  @schema_cache_table :strata_schema_cache
  @columns_cache_table :strata_columns_cache
  @grid_chunk_size 64

  @all_tables [
    @table_name,
    @tab_grids_table,
    @table_cache_table,
    @schema_cache_table,
    @columns_cache_table
  ]

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns true when the DataStore ETS tables are initialized."
  @spec available?() :: boolean()
  def available? do
    Enum.all?(@all_tables, &(:ets.info(&1) != :undefined))
  end

  @doc """
  Returns a monotonic version integer for cached columns of `conn_id` (or `:all`).
  Used by `SQLEditor` to avoid re-reading ETS on every keystroke.
  """
  @spec columns_version(String.t() | nil) :: non_neg_integer()
  def columns_version(conn_id \\ nil) do
    if :ets.info(@columns_cache_table) != :undefined do
      key = if is_binary(conn_id), do: {:ver, conn_id}, else: {:ver, :all}

      case :ets.lookup(@columns_cache_table, key) do
        [{^key, v}] when is_integer(v) -> v
        _ -> 0
      end
    else
      0
    end
  end

  @doc """
  Stores a query result set for a tab_id.
  `columns` is a list of column names.
  `rows` is a list of row tuples or lists.
  `total_rows` is optional and represents total records in DB (or length of rows if not provided).
  """
  @spec put_result_set(String.t(), [String.t()], [list()], integer() | nil) :: :ok
  def put_result_set(tab_id, columns, rows, total_rows \\ nil) when is_binary(tab_id) do
    loaded = length(rows)
    total = total_rows || loaded
    true = :ets.insert(@table_name, {tab_id, columns, rows, loaded, total})
    :ok
  end

  @doc """
  Retrieves a paginated slice of rows for a tab_id.
  Returns `{columns, sliced_rows, loaded_rows_count, total_rows}`.
  Page is 1-indexed.
  """
  @spec get_page(String.t(), integer(), integer()) ::
          {[String.t()], [list()], integer(), integer()}
  def get_page(tab_id, page, page_size) when is_binary(tab_id) and page >= 1 and page_size >= 1 do
    case :ets.lookup(@table_name, tab_id) do
      [{^tab_id, columns, rows, loaded_count, total_rows}] ->
        offset = (page - 1) * page_size
        sliced_rows = Enum.slice(rows, offset, page_size)
        {columns, sliced_rows, loaded_count, total_rows}

      [] ->
        {[], [], 0, 0}
    end
  end

  @doc """
  Retrieves all rows stored for a tab_id.
  Returns `{columns, rows}` or `nil`.
  """
  @spec get_rows(String.t()) :: {[String.t()], [list()]} | nil
  def get_rows(tab_id) when is_binary(tab_id) do
    case :ets.lookup(@table_name, tab_id) do
      [{^tab_id, columns, rows, _loaded, _total}] -> {columns, rows}
      [] -> nil
    end
  end

  @doc """
  Deletes result set for a specific tab_id.
  """
  @spec delete_result_set(String.t()) :: :ok
  def delete_result_set(tab_id) when is_binary(tab_id) do
    true = :ets.delete(@table_name, tab_id)
    :ok
  end

  # --- Connection-scoped Table Data Cache (ISSUE-001) ---

  @doc """
  Caches table rows in ETS scoped by `{conn_id, schema, table_name}`.
  """
  @spec put_table_cache(
          String.t(),
          String.t() | nil,
          String.t(),
          [String.t()],
          [list()],
          boolean()
        ) :: :ok
  def put_table_cache(conn_id, schema, table_name, columns, rows, has_more \\ false)
      when is_binary(conn_id) and is_binary(table_name) do
    if :ets.info(@table_cache_table) != :undefined do
      key = cache_key(conn_id, schema, table_name)

      entry = %{
        columns: columns,
        rows: rows,
        total_rows: length(rows),
        has_more: has_more,
        fetched_at: DateTime.utc_now()
      }

      true = :ets.insert(@table_cache_table, {key, entry})
    end

    :ok
  end

  @doc """
  Reads cached table data directly from ETS without blocking.
  Returns `{:ok, entry}` or `:miss`.
  """
  @spec get_table_cache(String.t(), String.t() | nil, String.t()) :: {:ok, map()} | :miss
  def get_table_cache(conn_id, schema, table_name)
      when is_binary(conn_id) and is_binary(table_name) do
    if :ets.info(@table_cache_table) != :undefined do
      key = cache_key(conn_id, schema, table_name)

      case :ets.lookup(@table_cache_table, key) do
        [{^key, entry}] -> {:ok, entry}
        [] -> :miss
      end
    else
      :miss
    end
  end

  @doc """
  Appends rows to an existing cached table entry, optionally deduplicating against the tail window.
  """
  @spec append_table_cache(
          String.t(),
          String.t() | nil,
          String.t(),
          [list()],
          boolean(),
          keyword()
        ) :: :ok
  def append_table_cache(conn_id, schema, table_name, new_rows, has_more, opts \\ [])
      when is_binary(conn_id) and is_binary(table_name) and is_list(new_rows) do
    case get_table_cache(conn_id, schema, table_name) do
      {:ok, entry} ->
        to_append =
          if Keyword.get(opts, :dedup, true) do
            tail_set = entry.rows |> Enum.take(-(@grid_chunk_size * 2)) |> MapSet.new()
            Enum.reject(new_rows, &MapSet.member?(tail_set, &1))
          else
            new_rows
          end

        updated_rows = entry.rows ++ to_append
        put_table_cache(conn_id, schema, table_name, entry.columns, updated_rows, has_more)

      :miss ->
        :ok
    end
  end

  @doc """
  Stores cached schema inspection metadata for a table and updates the column index.
  """
  @spec put_schema_cache(String.t(), String.t() | nil, String.t(), map()) :: :ok
  def put_schema_cache(conn_id, schema, table_name, schema_info)
      when is_binary(conn_id) and is_binary(table_name) and is_map(schema_info) do
    if :ets.info(@schema_cache_table) != :undefined do
      key = cache_key(conn_id, schema, table_name)
      true = :ets.insert(@schema_cache_table, {key, schema_info})

      cols =
        schema_info
        |> Map.get(:rows, [])
        |> Enum.map(fn
          [col | _] when is_binary(col) -> col
          _ -> nil
        end)
        |> Enum.reject(&(&1 in [nil, ""]))

      if cols != [] do
        insert_columns_entry(:schema_cols, conn_id, schema, table_name, cols)
      end
    end

    :ok
  end

  @doc """
  Retrieves cached schema inspection metadata for a table.
  """
  @spec get_schema_cache(String.t(), String.t() | nil, String.t()) :: {:ok, map()} | :miss
  def get_schema_cache(conn_id, schema, table_name)
      when is_binary(conn_id) and is_binary(table_name) do
    if :ets.info(@schema_cache_table) != :undefined do
      case :ets.lookup(@schema_cache_table, cache_key(conn_id, schema, table_name)) do
        [{_key, schema_info}] -> {:ok, schema_info}
        [] -> :miss
      end
    else
      :miss
    end
  end

  @doc """
  Stores lightweight prefetched column names for `table_name` without overwriting
  full Structure Inspector metadata in `:strata_schema_cache`.
  """
  @spec put_columns_cache(String.t(), String.t() | nil, String.t(), [String.t()]) :: :ok
  def put_columns_cache(conn_id, schema, table_name, columns)
      when is_binary(conn_id) and is_binary(table_name) and is_list(columns) do
    clean_cols = Enum.filter(columns, &(is_binary(&1) and &1 != ""))

    if clean_cols != [] do
      insert_columns_entry(:prefetched_cols, conn_id, schema, table_name, clean_cols)
    end

    :ok
  end

  @doc """
  Returns a map of `%{table_name => [column_name]}` from the dedicated `:strata_columns_cache`
  table for `conn_id` (or across all connections when `conn_id` is `nil`).
  """
  @spec cached_columns(String.t() | nil) :: %{String.t() => [String.t()]}
  def cached_columns(conn_id \\ nil) do
    if :ets.info(@columns_cache_table) != :undefined do
      pattern =
        if is_binary(conn_id),
          do: {{:_, conn_id, :_, :_}, :_},
          else: {{:_, :_, :_, :_}, :_}

      :ets.match_object(@columns_cache_table, pattern)
      |> Enum.reduce(%{}, fn {{_kind, _cid, _schema, table_name}, cols}, acc ->
        if cols != [] do
          Map.update(acc, table_name, cols, &Enum.uniq(&1 ++ cols))
        else
          acc
        end
      end)
    else
      %{}
    end
  end

  @doc """
  Stores cached schema graph (`%{nodes: [...], edges: [...]}`) for a connection ID and options.
  """
  @spec put_schema_graph_cache(String.t(), map(), keyword()) :: :ok
  def put_schema_graph_cache(conn_id, graph, opts \\ [])
      when is_binary(conn_id) and is_map(graph) do
    if :ets.info(@schema_cache_table) != :undefined do
      key = schema_graph_cache_key(conn_id, opts)
      true = :ets.insert(@schema_cache_table, {key, graph})
    end

    :ok
  end

  @doc """
  Retrieves cached schema graph for `conn_id` and `opts`, or `:miss`.
  """
  @spec get_schema_graph_cache(String.t(), keyword()) :: {:ok, map()} | :miss
  def get_schema_graph_cache(conn_id, opts \\ []) when is_binary(conn_id) do
    if :ets.info(@schema_cache_table) != :undefined do
      case :ets.lookup(@schema_cache_table, schema_graph_cache_key(conn_id, opts)) do
        [{_key, graph}] -> {:ok, graph}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp schema_graph_cache_key(conn_id, opts) do
    {:schema_graph_cache, conn_id, Keyword.get(opts, :schema), Keyword.get(opts, :max_tables, 60)}
  end

  @doc """
  Invalidates cached data for a single table.
  """
  @spec invalidate_table_cache(String.t(), String.t() | nil, String.t()) :: :ok
  def invalidate_table_cache(conn_id, schema, table_name)
      when is_binary(conn_id) and is_binary(table_name) do
    key = cache_key(conn_id, schema, table_name)

    if :ets.info(@table_cache_table) != :undefined do
      true = :ets.delete(@table_cache_table, key)
    end

    if :ets.info(@schema_cache_table) != :undefined do
      true = :ets.delete(@schema_cache_table, key)
    end

    if :ets.info(@columns_cache_table) != :undefined do
      s = schema || "default"
      :ets.delete(@columns_cache_table, {:schema_cols, conn_id, s, table_name})
      :ets.delete(@columns_cache_table, {:prefetched_cols, conn_id, s, table_name})
      bump_columns_version(conn_id)
    end

    :ok
  end

  @doc """
  Invalidates all cached tables belonging to a connection ID.
  """
  @spec invalidate_connection_cache(String.t()) :: :ok
  def invalidate_connection_cache(conn_id) when is_binary(conn_id) do
    if :ets.info(@table_cache_table) != :undefined do
      :ets.match_delete(@table_cache_table, {{conn_id, :_, :_}, :_})
    end

    if :ets.info(@schema_cache_table) != :undefined do
      :ets.match_delete(@schema_cache_table, {{conn_id, :_, :_}, :_})
      :ets.match_delete(@schema_cache_table, {{:schema_graph_cache, conn_id, :_, :_}, :_})
    end

    if :ets.info(@columns_cache_table) != :undefined do
      :ets.match_delete(@columns_cache_table, {{:_, conn_id, :_, :_}, :_})
      bump_columns_version(conn_id)
    end

    :ok
  end

  defp cache_key(conn_id, schema, table_name) do
    {conn_id, schema || "default", table_name}
  end

  defp insert_columns_entry(kind, conn_id, schema, table_name, cols) do
    if :ets.info(@columns_cache_table) != :undefined do
      key = {kind, conn_id, schema || "default", table_name}
      true = :ets.insert(@columns_cache_table, {key, cols})
      bump_columns_version(conn_id)
    end
  end

  defp bump_columns_version(conn_id) do
    _ = :ets.update_counter(@columns_cache_table, {:ver, conn_id}, 1, {{:ver, conn_id}, 0})
    _ = :ets.update_counter(@columns_cache_table, {:ver, :all}, 1, {{:ver, :all}, 0})
    :ok
  end

  @doc """
  Stores a tab's grid rows in ETS as fixed-size chunks (64 rows per tuple) so background
  query tasks never copy large row lists over process mailboxes or into TUI state.
  """
  @spec put_tab_grid(String.t(), [String.t()], [list()]) :: non_neg_integer()
  def put_tab_grid(tab_id, columns, rows) when is_binary(tab_id) and is_list(rows) do
    if :ets.info(@tab_grids_table) != :undefined do
      old_total =
        case :ets.lookup(@tab_grids_table, {:tab_grid_meta, tab_id}) do
          [{{:tab_grid_meta, ^tab_id}, _cols, t}] when is_integer(t) and t > 0 -> t
          _ -> 0
        end

      total = length(rows)

      chunk_entries =
        rows
        |> Enum.chunk_every(@grid_chunk_size)
        |> Enum.with_index()
        |> Enum.map(fn {chunk, idx} ->
          {{:tab_grid_chunk, tab_id, idx}, List.to_tuple(chunk)}
        end)

      :ets.insert(@tab_grids_table, [{{:tab_grid_meta, tab_id}, columns, total} | chunk_entries])

      old_chunks = if old_total > 0, do: div(old_total - 1, @grid_chunk_size) + 1, else: 0
      new_chunks = if total > 0, do: div(total - 1, @grid_chunk_size) + 1, else: 0

      if old_chunks > new_chunks do
        for idx <- new_chunks..(old_chunks - 1) do
          :ets.delete(@tab_grids_table, {:tab_grid_chunk, tab_id, idx})
        end
      end

      total
    else
      length(rows)
    end
  end

  @doc """
  Appends rows to an existing ETS-backed tab grid without loading prior chunks into caller memory.
  Pass `dedup: false` for arbitrary query result pagination where duplicate rows are legitimate.
  """
  @spec append_tab_grid(String.t(), [list()], keyword()) :: {:ok, non_neg_integer()} | :miss
  def append_tab_grid(tab_id, new_rows, opts \\ [])
      when is_binary(tab_id) and is_list(new_rows) do
    with true <- :ets.info(@tab_grids_table) != :undefined,
         [{{:tab_grid_meta, ^tab_id}, columns, old_total}] <-
           :ets.lookup(@tab_grids_table, {:tab_grid_meta, tab_id}) do
      deduped_new =
        if Keyword.get(opts, :dedup, true) do
          deduplicate_against_tail(tab_id, old_total, new_rows)
        else
          new_rows
        end

      if deduped_new == [] do
        {:ok, old_total}
      else
        rem_in_last = rem(old_total, @grid_chunk_size)
        last_chunk_idx = div(old_total, @grid_chunk_size)

        {entries, remaining, next_chunk_idx} =
          if rem_in_last > 0 do
            fill_count = @grid_chunk_size - rem_in_last
            {head_fill, tail_rows} = Enum.split(deduped_new, fill_count)

            existing_list =
              case :ets.lookup(@tab_grids_table, {:tab_grid_chunk, tab_id, last_chunk_idx}) do
                [{_, tuple}] -> Tuple.to_list(tuple)
                [] -> []
              end

            merged_entry =
              {{:tab_grid_chunk, tab_id, last_chunk_idx},
               List.to_tuple(existing_list ++ head_fill)}

            {[merged_entry], tail_rows, last_chunk_idx + 1}
          else
            {[], deduped_new, last_chunk_idx}
          end

        tail_entries =
          remaining
          |> Enum.chunk_every(@grid_chunk_size)
          |> Enum.with_index(next_chunk_idx)
          |> Enum.map(fn {chunk, idx} ->
            {{:tab_grid_chunk, tab_id, idx}, List.to_tuple(chunk)}
          end)

        new_total = old_total + length(deduped_new)

        :ets.insert(@tab_grids_table, [
          {{:tab_grid_meta, tab_id}, columns, new_total} | entries ++ tail_entries
        ])

        {:ok, new_total}
      end
    else
      _ -> :miss
    end
  end

  defp deduplicate_against_tail(_tab_id, _old_total, []), do: []
  defp deduplicate_against_tail(_tab_id, 0, new_rows), do: new_rows

  defp deduplicate_against_tail(tab_id, old_total, new_rows) do
    tail_count = min(old_total, @grid_chunk_size * 2)
    tail_start = old_total - tail_count
    tail_set = tab_id |> get_tab_grid_slice(tail_start, tail_count) |> MapSet.new()
    Enum.reject(new_rows, &MapSet.member?(tail_set, &1))
  end

  @doc """
  Fetches a single row by 0-based index from an ETS-backed tab grid in O(1).
  """
  @spec get_tab_grid_row(String.t(), non_neg_integer()) :: list() | nil
  def get_tab_grid_row(tab_id, idx)
      when is_binary(tab_id) and is_integer(idx) and idx >= 0 do
    if :ets.info(@tab_grids_table) != :undefined do
      chunk_idx = div(idx, @grid_chunk_size)
      offset = rem(idx, @grid_chunk_size)

      case :ets.lookup(@tab_grids_table, {:tab_grid_chunk, tab_id, chunk_idx}) do
        [{_, chunk_tuple}] when offset < tuple_size(chunk_tuple) ->
          elem(chunk_tuple, offset)

        _ ->
          nil
      end
    else
      nil
    end
  end

  def get_tab_grid_row(_tab_id, _idx), do: nil

  @doc """
  Fetches a slice of `count` rows starting at 0-based `start_idx` from an ETS-backed tab grid.
  """
  @spec get_tab_grid_slice(String.t(), non_neg_integer(), integer()) :: [list()]
  def get_tab_grid_slice(_tab_id, _start_idx, count) when count <= 0, do: []

  def get_tab_grid_slice(tab_id, start_idx, count)
      when is_binary(tab_id) and is_integer(start_idx) and start_idx >= 0 do
    if :ets.info(@tab_grids_table) != :undefined do
      end_idx = start_idx + count - 1
      first_chunk = div(start_idx, @grid_chunk_size)
      last_chunk = div(end_idx, @grid_chunk_size)

      first_chunk..last_chunk
      |> Enum.flat_map(fn chunk_idx ->
        case :ets.lookup(@tab_grids_table, {:tab_grid_chunk, tab_id, chunk_idx}) do
          [{_, chunk_tuple}] ->
            chunk_base = chunk_idx * @grid_chunk_size
            t_size = tuple_size(chunk_tuple)
            from_i = max(0, start_idx - chunk_base)
            to_i = min(t_size - 1, end_idx - chunk_base)

            if from_i <= to_i do
              for i <- from_i..to_i, do: elem(chunk_tuple, i)
            else
              []
            end

          _ ->
            []
        end
      end)
    else
      []
    end
  end

  def get_tab_grid_slice(_tab_id, _start_idx, _count), do: []

  @doc """
  Fetches all rows for an ETS-backed tab grid (used on explicit export/full-scan actions).
  """
  @spec get_tab_grid_rows(String.t()) :: {:ok, [list()]} | :miss
  def get_tab_grid_rows(tab_id) when is_binary(tab_id) do
    with true <- :ets.info(@tab_grids_table) != :undefined,
         [{{:tab_grid_meta, ^tab_id}, _columns, total}] <-
           :ets.lookup(@tab_grids_table, {:tab_grid_meta, tab_id}) do
      {:ok, get_tab_grid_slice(tab_id, 0, total)}
    else
      _ -> :miss
    end
  end

  @doc """
  Deletes all ETS chunks and metadata belonging to `tab_id`.
  """
  @spec delete_tab_grid(String.t()) :: :ok
  def delete_tab_grid(tab_id) when is_binary(tab_id) do
    if :ets.info(@tab_grids_table) != :undefined do
      case :ets.lookup(@tab_grids_table, {:tab_grid_meta, tab_id}) do
        [{{:tab_grid_meta, ^tab_id}, _cols, total}] when is_integer(total) and total > 0 ->
          :ets.delete(@tab_grids_table, {:tab_grid_meta, tab_id})
          last_chunk = div(total - 1, @grid_chunk_size)

          for idx <- 0..last_chunk do
            :ets.delete(@tab_grids_table, {:tab_grid_chunk, tab_id, idx})
          end

        [{{:tab_grid_meta, ^tab_id}, _cols, _total}] ->
          :ets.delete(@tab_grids_table, {:tab_grid_meta, tab_id})

        [] ->
          :ets.match_delete(@tab_grids_table, {{:tab_grid_chunk, tab_id, :_}, :_})
      end
    end

    :ok
  end

  def delete_tab_grid(_), do: :ok

  @doc """
  Stores backend session/connection PID for a `:query` ConnectionWorker so an isolated
  `:control` channel can issue `pg_cancel_backend` / `KILL QUERY` while `:query` is busy.
  """
  @spec put_backend_pid(String.t(), integer() | nil) :: :ok
  def put_backend_pid(profile_id, backend_pid) when is_binary(profile_id) do
    if :ets.info(@table_name) != :undefined do
      if is_integer(backend_pid) do
        :ets.insert(@table_name, {{:backend_pid, profile_id}, backend_pid})
      else
        :ets.delete(@table_name, {:backend_pid, profile_id})
      end
    end

    :ok
  end

  @doc """
  Records a pooled backend PID for `profile_id` atomically (capped at the 16 most recent PIDs)
  and updates the single latest `backend_pid` entry for backward compatibility.
  """
  @spec add_backend_pid(String.t(), integer()) :: :ok
  def add_backend_pid(profile_id, backend_pid)
      when is_binary(profile_id) and is_integer(backend_pid) do
    if Process.whereis(__MODULE__) != nil do
      try do
        GenServer.call(__MODULE__, {:add_backend_pid, profile_id, backend_pid})
      catch
        :exit, _ -> do_add_backend_pid(profile_id, backend_pid)
      end
    else
      do_add_backend_pid(profile_id, backend_pid)
    end
  end

  defp do_add_backend_pid(profile_id, backend_pid) do
    if :ets.info(@table_name) != :undefined do
      put_backend_pid(profile_id, backend_pid)

      existing =
        case :ets.lookup(@table_name, {:backend_pids, profile_id}) do
          [{_, list}] when is_list(list) -> list
          _ -> []
        end

      updated = [backend_pid | List.delete(existing, backend_pid)] |> Enum.take(16)
      :ets.insert(@table_name, {{:backend_pids, profile_id}, updated})
    end

    :ok
  end

  @doc """
  Reads the backend session/connection PID registered by the `:query` worker for `profile_id`.
  """
  @spec get_backend_pid(String.t()) :: integer() | nil
  def get_backend_pid(profile_id) when is_binary(profile_id) do
    if :ets.info(@table_name) != :undefined do
      case :ets.lookup(@table_name, {:backend_pid, profile_id}) do
        [{_, pid}] when is_integer(pid) -> pid
        _ -> nil
      end
    else
      nil
    end
  end

  @doc """
  Returns all recorded backend PIDs for `profile_id` (supporting pooled connections).
  """
  @spec get_backend_pids(String.t()) :: [integer()]
  def get_backend_pids(profile_id) when is_binary(profile_id) do
    if :ets.info(@table_name) != :undefined do
      pooled =
        case :ets.lookup(@table_name, {:backend_pids, profile_id}) do
          [{_, list}] when is_list(list) -> Enum.filter(list, &is_integer/1)
          _ -> []
        end

      case get_backend_pid(profile_id) do
        pid when is_integer(pid) -> Enum.uniq([pid | pooled])
        _ -> pooled
      end
    else
      []
    end
  end

  @doc """
  Removes the registered backend PID(s) for `profile_id`.
  """
  @spec delete_backend_pid(String.t()) :: :ok
  def delete_backend_pid(profile_id) when is_binary(profile_id) do
    if Process.whereis(__MODULE__) != nil do
      try do
        GenServer.call(__MODULE__, {:delete_backend_pid, profile_id})
      catch
        :exit, _ -> do_delete_backend_pid(profile_id)
      end
    else
      do_delete_backend_pid(profile_id)
    end
  end

  defp do_delete_backend_pid(profile_id) do
    if :ets.info(@table_name) != :undefined do
      :ets.delete(@table_name, {:backend_pid, profile_id})
      :ets.delete(@table_name, {:backend_pids, profile_id})
    end

    :ok
  end

  @doc """
  Caches an active SSH tunnel endpoint `{host, port, tunnel_pid}` for `profile_id`
  so an isolated `:control` channel can connect immediately without opening a second SSH tunnel
  or making a blocking GenServer call into a busy `:query` worker.
  """
  @spec put_tunnel_endpoint(String.t(), String.t(), pos_integer(), pid() | nil) :: :ok
  def put_tunnel_endpoint(profile_id, host, port, tunnel_pid)
      when is_binary(profile_id) and is_pid(tunnel_pid) do
    if :ets.info(@table_name) != :undefined do
      :ets.insert(@table_name, {{:tunnel_endpoint, profile_id}, {host, port, tunnel_pid}})
    end

    :ok
  end

  def put_tunnel_endpoint(_profile_id, _host, _port, _tunnel_pid), do: :ok

  @doc """
  Returns `{:ok, host, port}` if an active SSH tunnel is alive for `profile_id`, else `:miss`.
  """
  @spec get_tunnel_endpoint(String.t()) :: {:ok, String.t(), pos_integer()} | :miss
  def get_tunnel_endpoint(profile_id) when is_binary(profile_id) do
    if :ets.info(@table_name) != :undefined do
      case :ets.lookup(@table_name, {:tunnel_endpoint, profile_id}) do
        [{_, {host, port, pid}}] when is_pid(pid) ->
          if Process.alive?(pid), do: {:ok, host, port}, else: :miss

        _ ->
          :miss
      end
    else
      :miss
    end
  end

  @doc """
  Removes cached SSH tunnel endpoint metadata for `profile_id`.
  """
  @spec delete_tunnel_endpoint(String.t()) :: :ok
  def delete_tunnel_endpoint(profile_id) when is_binary(profile_id) do
    if :ets.info(@table_name) != :undefined do
      :ets.delete(@table_name, {:tunnel_endpoint, profile_id})
    end

    :ok
  end

  @doc """
  Clears all result sets and caches from DataStore ETS tables.
  """
  @spec clear() :: :ok
  def clear do
    Enum.each([@table_name, @tab_grids_table, @table_cache_table, @schema_cache_table], fn tbl ->
      if :ets.info(tbl) != :undefined do
        :ets.delete_all_objects(tbl)
      end
    end)

    if :ets.info(@columns_cache_table) != :undefined do
      :ets.match_delete(@columns_cache_table, {{:schema_cols, :_, :_, :_}, :_})
      :ets.match_delete(@columns_cache_table, {{:prefetched_cols, :_, :_, :_}, :_})

      :ets.match_object(@columns_cache_table, {{:ver, :_}, :_})
      |> Enum.each(fn {{:ver, scope}, _val} ->
        :ets.update_counter(@columns_cache_table, {:ver, scope}, 1, {{:ver, scope}, 0})
      end)
    end

    :ok
  end

  # Server Callbacks

  @impl true
  def init(_opts) do
    tables =
      Enum.map(@all_tables, fn tbl ->
        case :ets.info(tbl) do
          :undefined ->
            :ets.new(tbl, [:named_table, :set, :public, read_concurrency: true])

          _ ->
            tbl
        end
      end)

    {:ok, %{tables: tables}}
  end

  @impl true
  def handle_call({:add_backend_pid, profile_id, backend_pid}, _from, state) do
    {:reply, do_add_backend_pid(profile_id, backend_pid), state}
  end

  def handle_call({:delete_backend_pid, profile_id}, _from, state) do
    {:reply, do_delete_backend_pid(profile_id), state}
  end
end
