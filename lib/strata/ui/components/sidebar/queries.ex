defmodule Strata.UI.Components.Sidebar.Queries do
  @moduledoc """
  Connection tree builders and database metadata/chunk queries for `Strata.UI.Components.Sidebar`.
  """

  @doc """
  Loads connection profiles from ConfigStore and builds lightweight initial tree nodes
  without blocking on network/DB I/O. Pass `live: true` to fetch live schemas synchronously.
  """
  def load_nodes(opts \\ []) do
    profiles =
      try do
        Strata.ConfigStore.list_profiles()
      catch
        _, _ -> []
      end

    if profiles == [] do
      [
        %{
          id: "no_conn_prompt",
          label: "(No connections configured)",
          type: :connection,
          expanded?: true,
          children: [
            %{
              id: "add_conn_hint",
              label: "Press [a] to Add Connection",
              type: :schema,
              expanded?: false,
              children: []
            }
          ]
        }
      ]
    else
      if Keyword.get(opts, :live, false) do
        fetch_all_tree_nodes(profiles)
      else
        Enum.map(profiles, &idle_node/1)
      end
    end
  end

  @doc """
  Builds an unconnected/idle sidebar node for `profile` without opening any DB or SSH connection.
  """
  def idle_node(profile) do
    %{
      id: profile.id,
      label: Strata.SchemaInspector.connection_label(profile),
      type: :connection,
      environment: Strata.Core.ConnectionEnv.get(profile),
      expanded?: false,
      children: [
        %{
          id: "#{profile.id}_idle",
          label: "Not connected (enter to connect)",
          type: :schema,
          expanded?: false,
          children: []
        }
      ]
    }
  end

  @doc """
  Builds a loading placeholder sidebar node while connecting and inspecting schema for `profile`.
  """
  def loading_node(profile, opts \\ []) do
    %{
      id: profile.id,
      label: Strata.SchemaInspector.connection_label(profile),
      type: :connection,
      environment: Strata.Core.ConnectionEnv.get(profile),
      expanded?: Keyword.get(opts, :expanded?, false),
      children: [
        %{
          id: "#{profile.id}_loading",
          label: "Loading schema...",
          type: :schema,
          expanded?: false,
          children: []
        }
      ]
    }
  end

  @doc """
  Fetches live schema trees across all configured profiles concurrently.
  """
  def fetch_all_tree_nodes(profiles \\ nil) do
    profiles =
      profiles ||
        try do
          Strata.ConfigStore.list_profiles()
        catch
          _, _ -> []
        end

    if profiles == [] do
      load_nodes()
    else
      default_expanded? = length(profiles) == 1

      profiles
      |> Task.async_stream(
        fn profile ->
          Strata.SchemaInspector.fetch_tree_nodes(profile, expanded?: default_expanded?)
        end,
        max_concurrency: 4,
        timeout: 10_000,
        on_timeout: :kill_task
      )
      |> Enum.zip(profiles)
      |> Enum.map(fn
        {{:ok, node}, _profile} ->
          node

        {{:exit, _reason}, profile} ->
          Strata.SchemaInspector.fetch_fallback_nodes(profile, :timeout,
            expanded?: default_expanded?
          )
      end)
    end
  end

  @doc """
  Builds a safely quoted `table` or `schema.table` reference for the given driver.
  """
  def qualify_table(driver, table_name, nil),
    do: Strata.Adapter.quote_identifier(driver, table_name)

  def qualify_table(driver, table_name, ""),
    do: Strata.Adapter.quote_identifier(driver, table_name)

  def qualify_table(driver, table_name, schema) do
    case Strata.Adapter.normalize_driver(driver) do
      :postgres ->
        Strata.Adapter.quote_identifier(driver, schema) <>
          "." <> Strata.Adapter.quote_identifier(driver, table_name)

      _ ->
        Strata.Adapter.quote_identifier(driver, table_name)
    end
  end

  @doc """
  Fetches a chunk of rows from `table_name` starting at `offset` with limit `limit`.
  Supports optional `:schema`, `:order_by` (`{col_name, :asc | :desc}`), and `:where`.
  Reuses persistent ConnectionWorker and preserves raw cell types for `Strata.Formatter`.
  Returns `{:ok, columns, rows}` or `{:error, reason}`.
  """
  def fetch_table_chunk(profile, table_name, offset, limit \\ 100, opts \\ []) do
    schema = Keyword.get(opts, :schema)
    order_by = Keyword.get(opts, :order_by)
    where_clause = Keyword.get(opts, :where)
    qualified_table = qualify_table(profile.driver, table_name, schema)

    where_sql =
      if is_binary(where_clause) and String.trim(where_clause) != "" do
        " WHERE #{String.trim(where_clause)}"
      else
        ""
      end

    order_sql =
      case order_by do
        {col_name, dir} when is_binary(col_name) and dir in [:asc, :desc] ->
          q_col = Strata.Adapter.quote_identifier(profile.driver, col_name)
          dir_sql = if dir == :asc, do: "ASC", else: "DESC"
          " ORDER BY #{q_col} #{dir_sql}"

        _ ->
          ""
      end

    sql =
      "SELECT * FROM #{qualified_table}#{where_sql}#{order_sql} LIMIT #{limit} OFFSET #{offset};"

    case Strata.ConnectionWorker.execute_query_for_profile(profile, sql) do
      {:ok, %{columns: cols, rows: rows}} ->
        {:ok, cols, rows}

      {:error, reason} ->
        {:error, Strata.Formatter.format_error(reason)}

      _ ->
        {:error, "Failed to query table"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  Fetches exact total row count (`SELECT COUNT(*)`) for a table.
  """
  @spec fetch_table_count(Strata.ConnectionProfile.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def fetch_table_count(profile, table_name, opts \\ []) do
    schema = Keyword.get(opts, :schema)
    qualified_table = qualify_table(profile.driver, table_name, schema)
    sql = "SELECT COUNT(*) FROM #{qualified_table};"

    case Strata.ConnectionWorker.execute_query_for_profile(profile, sql) do
      {:ok, %{rows: [[count | _] | _]}} when is_integer(count) ->
        {:ok, count}

      {:ok, %{rows: [[count | _] | _]}} when is_binary(count) ->
        case Integer.parse(count) do
          {int, _} -> {:ok, int}
          :error -> {:error, :invalid_count}
        end

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :invalid_count}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end
end
