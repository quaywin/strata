defmodule Strata.QueryHistoryStore do
  @moduledoc """
  Persistent ETS + debounced JSON store for SQL query execution history and saved/bookmarked queries.
  Stores latency, row counts, status, and saved snippet titles under `~/.strata/query_history.json`.
  """

  use GenServer
  require Logger

  @max_history_entries 500
  @save_debounce_ms 250

  # Client API

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Records a newly executed SQL query (async cast) with execution latency and row count.
  """
  @spec record(map(), atom() | pid()) :: :ok
  def record(attrs, store \\ __MODULE__) when is_map(attrs) do
    sql = attrs |> Map.get(:sql, "") |> to_string() |> String.trim()

    if sql != "" do
      entry = %{
        id: Map.get(attrs, :id) || new_id(),
        sql: sql,
        profile_id: Map.get(attrs, :profile_id),
        profile_name: Map.get(attrs, :profile_name) || "Connection",
        status: normalize_status(Map.get(attrs, :status, :ok)),
        elapsed_ms: max(0, Map.get(attrs, :elapsed_ms, 0) || 0),
        row_count: max(0, Map.get(attrs, :row_count, 0) || 0),
        saved?: Map.get(attrs, :saved?, false) == true,
        title: Map.get(attrs, :title),
        executed_at: Map.get(attrs, :executed_at) || DateTime.utc_now() |> DateTime.to_iso8601()
      }

      GenServer.cast(store, {:record, entry})
    end

    :ok
  end

  @doc """
  Saves/bookmarks a SQL query with an explicit title (either updating existing entry or creating one).
  """
  @spec save_query(map(), atom() | pid()) :: {:ok, map()}
  def save_query(attrs, store \\ __MODULE__) when is_map(attrs) do
    entry = %{
      id: Map.get(attrs, :id) || new_id(),
      sql: attrs |> Map.get(:sql, "") |> to_string() |> String.trim(),
      profile_id: Map.get(attrs, :profile_id),
      profile_name: Map.get(attrs, :profile_name) || "Saved Query",
      status: normalize_status(Map.get(attrs, :status, :ok)),
      elapsed_ms: max(0, Map.get(attrs, :elapsed_ms, 0) || 0),
      row_count: max(0, Map.get(attrs, :row_count, 0) || 0),
      saved?: true,
      title: Map.get(attrs, :title),
      executed_at: Map.get(attrs, :executed_at) || DateTime.utc_now() |> DateTime.to_iso8601()
    }

    GenServer.call(store, {:save_query, entry})
  end

  @doc """
  Toggles the saved/bookmarked flag of entry `id`.
  """
  @spec toggle_saved(String.t(), atom() | pid()) :: {:ok, map()} | :error
  def toggle_saved(id, store \\ __MODULE__) when is_binary(id) do
    GenServer.call(store, {:toggle_saved, id})
  end

  @doc """
  Deletes a single entry by `id`.
  """
  @spec delete_entry(String.t(), atom() | pid()) :: :ok
  def delete_entry(id, store \\ __MODULE__) when is_binary(id) do
    GenServer.call(store, {:delete_entry, id})
  end

  @doc """
  Lists entries from ETS ordered newest-first, with optional filters:
    - `:saved_only?` (`boolean()`)
    - `:filter` (`String.t()` substring match on sql/title/profile_name)
    - `:profile_id` (`String.t() | nil`)
    - `:limit` (`pos_integer()`)
  """
  @spec list_history(keyword(), atom() | pid()) :: [map()]
  def list_history(opts \\ [], store \\ __MODULE__) do
    saved_only? = Keyword.get(opts, :saved_only?, false)
    filter = opts |> Keyword.get(:filter, "") |> to_string() |> String.trim() |> String.downcase()
    profile_id = Keyword.get(opts, :profile_id)
    limit = Keyword.get(opts, :limit, 200)

    tab = get_table_name(store)

    entries =
      try do
        case :ets.lookup(tab, :entries) do
          [{:entries, list}] when is_list(list) -> list
          _ -> []
        end
      rescue
        _ -> []
      end

    entries
    |> maybe_filter_saved(saved_only?)
    |> maybe_filter_profile(profile_id)
    |> maybe_filter_text(filter)
    |> Enum.take(limit)
  end

  @doc """
  Clears all unbookmarked history entries (or all entries if `include_saved?: true`).
  """
  @spec clear_history(keyword(), atom() | pid()) :: :ok
  def clear_history(opts \\ [], store \\ __MODULE__) do
    include_saved? = Keyword.get(opts, :include_saved?, false)
    GenServer.call(store, {:clear, include_saved?})
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :history_path) || Strata.Config.query_history_path()
    tab = Keyword.get(opts, :table_name) || table_name_for_process(opts)

    if :ets.info(tab) == :undefined do
      :ets.new(tab, [:named_table, :set, :public, read_concurrency: true])
    end

    entries = load_from_disk(path)
    :ets.insert(tab, {:entries, entries})

    {:ok, %{table: tab, history_path: path, save_timer: nil}}
  end

  @impl true
  def handle_cast({:record, entry}, state) do
    entries = current_entries(state.table)

    # Deduplicate consecutive identical SQL entries on the same connection
    updated =
      case entries do
        [first | rest] when first.sql == entry.sql and first.profile_id == entry.profile_id ->
          merged = %{entry | saved?: first.saved?, title: first.title || entry.title}
          [merged | rest]

        _ ->
          trim_entries([entry | entries])
      end

    :ets.insert(state.table, {:entries, updated})
    {:noreply, schedule_save(state)}
  end

  @impl true
  def handle_call({:save_query, entry}, _from, state) do
    entries = current_entries(state.table)

    updated =
      case Enum.find_index(entries, &(&1.id == entry.id or &1.sql == entry.sql)) do
        nil ->
          trim_entries([entry | entries])

        idx ->
          List.update_at(entries, idx, fn existing ->
            %{existing | saved?: true, title: entry.title || existing.title}
          end)
      end

    :ets.insert(state.table, {:entries, updated})
    saved_item = Enum.find(updated, &(&1.id == entry.id or &1.sql == entry.sql)) || entry
    {:reply, {:ok, saved_item}, schedule_save(state)}
  end

  def handle_call({:toggle_saved, id}, _from, state) do
    entries = current_entries(state.table)

    case Enum.find_index(entries, &(&1.id == id)) do
      nil ->
        {:reply, :error, state}

      idx ->
        updated = List.update_at(entries, idx, fn e -> %{e | saved?: not e.saved?} end)
        :ets.insert(state.table, {:entries, updated})
        item = Enum.at(updated, idx)
        {:reply, {:ok, item}, schedule_save(state)}
    end
  end

  def handle_call({:delete_entry, id}, _from, state) do
    updated = current_entries(state.table) |> Enum.reject(&(&1.id == id))
    :ets.insert(state.table, {:entries, updated})
    {:reply, :ok, schedule_save(state)}
  end

  def handle_call({:clear, include_saved?}, _from, state) do
    updated =
      if include_saved? do
        []
      else
        Enum.filter(current_entries(state.table), & &1.saved?)
      end

    :ets.insert(state.table, {:entries, updated})
    persist_to_disk(updated, state.history_path)
    {:reply, :ok, state}
  end

  def handle_call(:table_name, _from, state), do: {:reply, state.table, state}

  @impl true
  def handle_info(:flush_save, state) do
    persist_to_disk(current_entries(state.table), state.history_path)
    {:noreply, %{state | save_timer: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    persist_to_disk(current_entries(state.table), state.history_path)
    :ok
  end

  # Helpers

  defp get_table_name(__MODULE__), do: :strata_query_history

  defp get_table_name(store) when is_atom(store) do
    if :ets.info(store) != :undefined, do: store, else: GenServer.call(store, :table_name)
  end

  defp get_table_name(store) when is_pid(store), do: GenServer.call(store, :table_name)

  defp table_name_for_process(opts) do
    case Keyword.get(opts, :name) do
      nil -> :strata_query_history
      __MODULE__ -> :strata_query_history
      name when is_atom(name) -> name
    end
  end

  defp current_entries(tab) do
    case :ets.lookup(tab, :entries) do
      [{:entries, list}] when is_list(list) -> list
      _ -> []
    end
  end

  defp trim_entries(entries) do
    {saved, history} = Enum.split_with(entries, & &1.saved?)

    if length(entries) <= @max_history_entries do
      entries
    else
      keep_history = MapSet.new(history |> Enum.take(@max_history_entries) |> Enum.map(& &1.id))
      keep_saved = MapSet.new(Enum.map(saved, & &1.id))

      Enum.filter(
        entries,
        &(MapSet.member?(keep_history, &1.id) or MapSet.member?(keep_saved, &1.id))
      )
    end
  end

  defp maybe_filter_saved(entries, false), do: entries
  defp maybe_filter_saved(entries, true), do: Enum.filter(entries, & &1.saved?)

  defp maybe_filter_profile(entries, nil), do: entries
  defp maybe_filter_profile(entries, pid), do: Enum.filter(entries, &(&1.profile_id == pid))

  defp maybe_filter_text(entries, ""), do: entries

  defp maybe_filter_text(entries, filter) do
    Enum.filter(entries, fn e ->
      String.contains?(String.downcase(e.sql || ""), filter) or
        String.contains?(String.downcase(e.title || ""), filter) or
        String.contains?(String.downcase(e.profile_name || ""), filter)
    end)
  end

  defp schedule_save(state) do
    if state.save_timer, do: Process.cancel_timer(state.save_timer)
    timer = Process.send_after(self(), :flush_save, @save_debounce_ms)
    %{state | save_timer: timer}
  end

  defp load_from_disk(path) do
    with true <- File.exists?(path),
         {:ok, raw} <- File.read(path),
         {:ok, list} when is_list(list) <- Jason.decode(raw) do
      Enum.map(list, &from_json_map/1)
    else
      _ -> []
    end
  end

  defp persist_to_disk(entries, path) do
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    payload = entries |> Enum.map(&to_json_map/1) |> Jason.encode!(pretty: true)
    tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp, payload)
    File.rename!(tmp, path)
    _ = File.chmod(path, 0o600)
    :ok
  rescue
    e ->
      Logger.debug("Failed persisting query history: #{Exception.message(e)}")
      :ok
  end

  defp to_json_map(entry) do
    %{
      "id" => entry.id,
      "sql" => entry.sql,
      "profile_id" => entry.profile_id,
      "profile_name" => entry.profile_name,
      "status" => Atom.to_string(entry.status),
      "elapsed_ms" => entry.elapsed_ms,
      "row_count" => entry.row_count,
      "saved" => entry.saved?,
      "title" => entry.title,
      "executed_at" => entry.executed_at
    }
  end

  defp from_json_map(m) do
    %{
      id: Map.get(m, "id") || new_id(),
      sql: Map.get(m, "sql", ""),
      profile_id: Map.get(m, "profile_id"),
      profile_name: Map.get(m, "profile_name", "Connection"),
      status: if(Map.get(m, "status") == "error", do: :error, else: :ok),
      elapsed_ms: Map.get(m, "elapsed_ms", 0),
      row_count: Map.get(m, "row_count", 0),
      saved?: Map.get(m, "saved", false) == true,
      title: Map.get(m, "title"),
      executed_at: Map.get(m, "executed_at", "")
    }
  end

  defp normalize_status(:error), do: :error
  defp normalize_status("error"), do: :error
  defp normalize_status(_), do: :ok

  defp new_id do
    "qh_" <> Integer.to_string(System.unique_integer([:positive]))
  end
end
