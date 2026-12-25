defmodule Strata.Core.QueryService do
  @moduledoc """
  Headless SQL execution, EXPLAIN insights, and multi-connection fan-out query service.
  Enforces `Strata.Core.SafeMode`, measures latency, and optionally caches results into `Strata.DataStore`.
  """

  alias Strata.{Adapter, ConnectionProfile, ConnectionWorker, DataStore, QueryBuilder, TaskRunner}
  alias Strata.Core.SafeMode

  @doc """
  Executes `sql` on `profile` subject to `SafeMode`.
  Options:
    - `:params` - query parameters (default `[]`)
    - `:paginate` - wrap SELECT queries (default `false`)
    - `:batch_size` - pagination batch size (default `100`)
    - `:tab_id` - when set, stores rows in `Strata.DataStore` ETS
    - `:force_read_only` - enforce read-only mode regardless of profile setting
    - `:confirmed` - bypass `:confirm_writes` / destructive confirmation
  """
  @spec execute(ConnectionProfile.t(), String.t(), keyword()) ::
          {:ok, map()} | {:confirm, String.t()} | {:error, term()}
  def execute(%ConnectionProfile{} = profile, sql, opts \\ []) when is_binary(sql) do
    with :ok <- SafeMode.check_sql(profile, sql, opts) do
      params = Keyword.get(opts, :params, [])
      paginate? = Keyword.get(opts, :paginate, false)
      batch_size = Keyword.get(opts, :batch_size, 100)
      tab_id = Keyword.get(opts, :tab_id)

      start_ms = System.monotonic_time(:millisecond)

      res =
        cond do
          paginate? and params == [] ->
            execute_paginated(profile, sql, batch_size)

          params == [] ->
            execute_statements(profile, sql)

          true ->
            ConnectionWorker.execute_query_for_profile(profile, sql, params)
        end

      elapsed_ms = max(1, System.monotonic_time(:millisecond) - start_ms)

      case res do
        {:ok, %{columns: cols, rows: rows} = result_map} ->
          has_more? = Map.get(result_map, :has_more, false)
          num_rows = Map.get(result_map, :num_rows)
          row_count = if cols == [] and is_integer(num_rows), do: num_rows, else: length(rows)

          if is_binary(tab_id) and DataStore.available?() do
            DataStore.put_tab_grid(tab_id, cols, rows)
          end

          maybe_record_history(profile, sql, elapsed_ms, :ok, row_count)

          payload = %{
            columns: cols,
            rows: rows,
            has_more: has_more?,
            row_count: row_count,
            elapsed_ms: elapsed_ms
          }

          payload =
            if is_integer(num_rows), do: Map.put(payload, :num_rows, num_rows), else: payload

          {:ok, payload}

        {:error, reason} = err ->
          maybe_record_history(profile, sql, elapsed_ms, {:error, reason}, 0)
          err
      end
    end
  end

  @doc """
  Runs an `EXPLAIN` (or `EXPLAIN ANALYZE` / `EXPLAIN QUERY PLAN`) plan inspection for `sql`.
  """
  @spec explain(ConnectionProfile.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def explain(%ConnectionProfile{} = profile, sql, opts \\ []) when is_binary(sql) do
    trimmed = String.trim(sql) |> String.trim_trailing(";")
    analyze? = Keyword.get(opts, :analyze, false)
    info = SafeMode.classify_sql(trimmed)

    cond do
      trimmed == "" ->
        {:error, :empty_sql}

      analyze? and not info.read_only? ->
        {:error, {:safe_mode_blocked, "Refusing EXPLAIN ANALYZE on non-read-only SQL"}}

      true ->
        explain_sql = build_explain_sql(profile.driver, trimmed, analyze?)
        start_ms = System.monotonic_time(:millisecond)

        case ConnectionWorker.execute_query_for_profile(profile, explain_sql, []) do
          {:ok, %{columns: cols, rows: rows}} ->
            elapsed_ms = max(1, System.monotonic_time(:millisecond) - start_ms)
            hotspots = analyze_explain_hotspots(rows)

            {:ok,
             %{
               explain_sql: explain_sql,
               columns: cols,
               rows: rows,
               elapsed_ms: elapsed_ms,
               hotspots: hotspots
             }}

          {:error, _} = err ->
            err
        end
    end
  end

  @doc """
  Detects common performance bottleneck indicators across EXPLAIN / EXPLAIN ANALYZE / QUERY PLAN
  rows (`Seq Scan`, unindexed `SCAN`, `Using filesort` / `temporary`, external disk sort, or high cost/time).
  """
  @spec analyze_explain_hotspots([list()]) :: %{
          hotspot_rows: [non_neg_integer()],
          reasons: [String.t()]
        }
  def analyze_explain_hotspots(rows) when is_list(rows) do
    {rev_rows, rev_reasons} =
      rows
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {row, idx}, {r_acc, msg_acc} ->
        text = Enum.map_join(row, " ", &Strata.Formatter.sanitize_cell/1)

        case detect_row_hotspot(text) do
          nil -> {r_acc, msg_acc}
          reason -> {[idx | r_acc], [reason | msg_acc]}
        end
      end)

    %{
      hotspot_rows: Enum.reverse(rev_rows),
      reasons: rev_reasons |> Enum.reverse() |> Enum.uniq()
    }
  end

  defp detect_row_hotspot(text) when is_binary(text) do
    cond do
      Regex.match?(~r/\bSeq Scan\b/i, text) ->
        "Seq Scan"

      Regex.match?(~r/\bSCAN\b/, text) and
          not Regex.match?(~r/USING\s+(COVERING\s+)?INDEX/i, text) ->
        "Full Table SCAN"

      Regex.match?(~r/Using temporary|Using filesort/i, text) ->
        "Temp/Filesort"

      Regex.match?(~r/External Merge|Disk:/i, text) ->
        "Disk Spill"

      high_metric?(text, ~r/actual time=[0-9.]+\.\.([0-9.]+)/, 100.0) ->
        "Slow Node (>=100ms)"

      high_metric?(text, ~r/cost=[0-9.]+\.\.([0-9.]+)/, 10_000.0) ->
        "High Cost (>=10k)"

      true ->
        nil
    end
  end

  defp high_metric?(text, regex, threshold) do
    case Regex.run(regex, text) do
      [_, num_str] ->
        case Float.parse(num_str) do
          {val, _} -> val >= threshold
          :error -> false
        end

      _ ->
        false
    end
  end

  @doc """
  Builds the driver-appropriate EXPLAIN statement for `sql`.
  """
  @spec build_explain_sql(atom() | String.t(), String.t(), boolean()) :: String.t()
  def build_explain_sql(driver, sql, analyze? \\ false) do
    clean = sql |> String.trim() |> String.trim_trailing(";")

    case Adapter.normalize_driver(driver) do
      :postgres ->
        if analyze?, do: "EXPLAIN (ANALYZE, BUFFERS) #{clean};", else: "EXPLAIN #{clean};"

      :mysql ->
        if analyze?, do: "EXPLAIN ANALYZE #{clean};", else: "EXPLAIN #{clean};"

      :sqlite ->
        "EXPLAIN QUERY PLAN #{clean};"

      _ ->
        "EXPLAIN #{clean};"
    end
  end

  @doc """
  Executes a read-only `sql` query concurrently across multiple `profiles` via `TaskRunner.async_stream/3`.
  Returns `{:ok, [%{profile_id, profile_name, status, columns, rows, elapsed_ms, error}]}`
  or `{:error, {:safe_mode_blocked, reason}}` when `sql` is not read-only.
  """
  @spec fan_out(
          [ConnectionProfile.t()],
          String.t(),
          keyword()
        ) :: {:ok, [map()]} | {:error, term()}
  def fan_out(profiles, sql, opts \\ []) when is_list(profiles) and is_binary(sql) do
    info = SafeMode.classify_sql(sql)

    if not info.read_only? do
      {:error, {:safe_mode_blocked, "Fan-out query only permits read-only SELECT statements"}}
    else
      results =
        profiles
        |> TaskRunner.async_stream(
          fn profile ->
            start_ms = System.monotonic_time(:millisecond)

            case ConnectionWorker.execute_query_for_profile(profile, sql, []) do
              {:ok, %{columns: cols, rows: rows}} ->
                elapsed = max(1, System.monotonic_time(:millisecond) - start_ms)

                %{
                  profile_id: profile.id,
                  profile_name: profile.name,
                  status: :ok,
                  columns: cols,
                  rows: rows,
                  row_count: length(rows),
                  elapsed_ms: elapsed,
                  error: nil
                }

              {:error, reason} ->
                elapsed = max(1, System.monotonic_time(:millisecond) - start_ms)

                %{
                  profile_id: profile.id,
                  profile_name: profile.name,
                  status: :error,
                  columns: ["error"],
                  rows: [[Strata.Formatter.format_error(reason)]],
                  row_count: 0,
                  elapsed_ms: elapsed,
                  error: Strata.Formatter.format_error(reason)
                }
            end
          end,
          Keyword.take(opts, [:max_concurrency, :timeout])
        )
        |> Enum.zip(profiles)
        |> Enum.map(fn
          {{:ok, entry}, _prof} ->
            entry

          {{:exit, reason}, prof} ->
            %{
              profile_id: prof.id,
              profile_name: prof.name,
              status: :error,
              columns: ["error"],
              rows: [["Task exited: #{inspect(reason)}"]],
              row_count: 0,
              elapsed_ms: 0,
              error: inspect(reason)
            }
        end)

      {:ok, results}
    end
  end

  @doc """
  Executes `sql` on `profile` with safe `SELECT` pagination wrapping when possible, returning
  `{:ok, %{columns: cols, rows: rows, has_more: boolean()}}` (or executing multi-statement scripts sequentially).
  Avoids silently re-running unbounded queries when derived-table wrapping fails due to duplicate columns.
  """
  @spec execute_paginated(ConnectionProfile.t(), String.t(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def execute_paginated(%ConnectionProfile{} = profile, sql, batch_size \\ 100) do
    stmts = SafeMode.scan_statements(sql)

    if length(stmts) > 1 do
      execute_multi_statements(profile, stmts, paginate_limit: batch_size)
    else
      execute_single_paginated(profile, sql, batch_size)
    end
  end

  defp execute_single_paginated(profile, sql, batch_size) do
    case QueryBuilder.paginate_select_query(sql, batch_size, 0) do
      {:paginated, wrapped_sql, limit} ->
        case ConnectionWorker.execute_query_for_profile(profile, wrapped_sql, []) do
          {:ok, %{columns: cols, rows: rows}} ->
            has_more? = length(rows) > limit
            {:ok, %{columns: cols, rows: Enum.take(rows, limit), has_more: has_more?}}

          {:error, wrapped_err} ->
            handle_pagination_error(profile, sql, wrapped_err)
        end

      :passthrough ->
        ConnectionWorker.execute_query_for_profile(profile, sql, [])
    end
  end

  defp handle_pagination_error(profile, sql, wrapped_err) do
    msg = wrapped_err |> Strata.Formatter.format_error() |> String.downcase()

    cond do
      String.contains?(msg, [
        "specified more than once",
        "duplicate column",
        "ambiguous column"
      ]) ->
        {:error,
         "Cannot paginate query with duplicate column names — alias duplicate columns (e.g. SELECT u.id AS user_id, o.id AS order_id) or add an explicit LIMIT."}

      ConnectionWorker.connection_error?(wrapped_err) or
        wrapped_err in [:timeout, :query_canceled] or
          String.contains?(msg, [
            "timeout",
            "timed out",
            "canceled",
            "cancelled",
            "permission denied"
          ]) ->
        {:error, wrapped_err}

      String.contains?(msg, [
        "_strata_page",
        "data-modifying",
        "cannot be used in subquery",
        "returning"
      ]) ->
        ConnectionWorker.execute_query_for_profile(profile, sql, [])

      true ->
        {:error, wrapped_err}
    end
  end

  defp execute_statements(profile, sql) do
    stmts = SafeMode.scan_statements(sql)

    if length(stmts) > 1 do
      execute_multi_statements(profile, stmts)
    else
      ConnectionWorker.execute_query_for_profile(profile, sql, [])
    end
  end

  defp execute_multi_statements(profile, stmts, opts \\ []) do
    total = length(stmts)
    paginate_limit = Keyword.get(opts, :paginate_limit)

    stmts
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{columns: [], rows: [], num_rows: 0}}, fn {stmt, idx},
                                                                          {:ok, last_res} ->
      query_res =
        if idx == total and is_integer(paginate_limit) do
          execute_single_paginated(profile, stmt, paginate_limit)
        else
          ConnectionWorker.execute_query_for_profile(profile, stmt, [])
        end

      case query_res do
        {:ok, %{columns: cols} = res} ->
          next_res =
            if cols == [] do
              prev_n = Map.get(last_res, :num_rows, 0)
              curr_n = Map.get(res, :num_rows, 0)

              if Map.get(last_res, :columns, []) == [] do
                %{columns: [], rows: [], num_rows: prev_n + curr_n}
              else
                last_res
              end
            else
              res
            end

          {:cont, {:ok, next_res}}

        {:error, reason} ->
          msg = Strata.Formatter.format_error(reason)
          {:halt, {:error, "Statement #{idx}/#{total} failed: #{msg}"}}
      end
    end)
  end

  defp maybe_record_history(profile, sql, elapsed_ms, status, row_count) do
    mod = Strata.QueryHistoryStore

    if Code.ensure_loaded?(mod) and Process.whereis(mod) do
      apply(mod, :record, [
        %{
          profile_id: profile.id,
          profile_name: profile.name,
          sql: sql,
          elapsed_ms: elapsed_ms,
          status: if(status == :ok, do: :ok, else: :error),
          row_count: row_count
        }
      ])
    end

    :ok
  catch
    _, _ -> :ok
  end
end
