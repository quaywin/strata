defmodule Strata.Adapter.MySQL do
  @moduledoc """
  MySQL / MariaDB database adapter implementing `Strata.Adapter` behaviour.
  """
  @behaviour Strata.Adapter

  alias Strata.ConnectionProfile

  @impl true
  def default_port, do: 3306

  @impl true
  def probe_query, do: "SELECT 1"

  @impl true
  def connect(%ConnectionProfile{} = profile, host, port) do
    connect(profile, host, port, [])
  end

  @doc "Connects to MySQL / MariaDB with optional driver overrides (e.g. `:after_connect`)."
  def connect(%ConnectionProfile{} = profile, host, port, opts) when is_list(opts) do
    _ = Application.ensure_all_started(:myxql)

    case MyXQL.start_link(mysql_opts(profile, host, port, opts)) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def test_connection(%ConnectionProfile{} = profile, host, port) do
    case probe_connection(profile, host, port) do
      {:ok, _info} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def probe_connection(%ConnectionProfile{} = profile, host, port) do
    _ = Application.ensure_all_started(:myxql)
    opts = Keyword.put_new(mysql_opts(profile, host, port), :disconnect_on_error_codes, [])

    Strata.Adapter.run_isolated(fn ->
      case MyXQL.Connection.connect(opts) do
        {:ok, state} ->
          {version, final_state} =
            try do
              case MyXQL.Connection.handle_execute(
                     %MyXQL.TextQuery{statement: "SELECT VERSION()"},
                     [],
                     [],
                     state
                   ) do
                {:ok, _q, %MyXQL.Result{rows: [[v | _] | _]}, next_state} ->
                  {format_mysql_version(to_string(v)), next_state}

                _ ->
                  {nil, state}
              end
            rescue
              _ -> {nil, state}
            catch
              _, _ -> {nil, state}
            end

          _ = MyXQL.Connection.disconnect(:normal, final_state)
          {:ok, %{server_version: version}}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc false
  def format_mysql_version(v) do
    trimmed = String.trim(v)

    cond do
      trimmed == "" -> nil
      String.contains?(String.downcase(trimmed), ["mariadb", "mysql"]) -> trimmed
      true -> "MySQL #{trimmed}"
    end
  end

  @doc false
  def mysql_opts(%ConnectionProfile{} = profile, host, port, extra_opts \\ []) do
    raw_opts = profile.options || %{}
    ssl_opt = Strata.Adapter.resolve_ssl_option(raw_opts)

    profile_opts =
      raw_opts
      |> Map.drop([
        :safety_mode,
        :environment,
        :ssl,
        :ssl_opts,
        :ssl_mode,
        :cacertfile,
        :query_timeout,
        :strict_host_key
      ])
      |> Map.to_list()

    base = [
      hostname: host || "localhost",
      port: port || default_port(),
      username: profile.username || "root",
      password: profile.password || "",
      database: profile.database,
      ssl: ssl_opt
    ]

    (base ++ profile_opts)
    |> Keyword.merge(extra_opts)
    |> Keyword.put_new(:pool_size, 2)
    |> Keyword.put_new(:connect_timeout, 5_000)
    |> Keyword.update(:socket_options, [keepalive: true], &Strata.Adapter.merge_keepalive/1)
  end

  @impl true
  def execute_transaction(conn, statements) when is_pid(conn) and is_list(statements) do
    execute_transaction(conn, statements, [])
  end

  @impl true
  def execute_transaction(conn, statements, opts)
      when is_pid(conn) and is_list(statements) and is_list(opts) do
    Strata.Adapter.run_db_transaction(MyXQL, conn, statements, opts)
  end

  @impl true
  def execute_query(conn, sql, params) when is_pid(conn) do
    execute_query(conn, sql, params, [])
  end

  @impl true
  def execute_query(conn, sql, params, opts) when is_pid(conn) and is_list(opts) do
    q_opts =
      case Keyword.get(opts, :timeout) do
        t when is_integer(t) and t > 0 -> [timeout: t]
        _ -> []
      end

    case MyXQL.query(conn, sql, params, q_opts) do
      {:ok, %MyXQL.Result{} = result} ->
        {:ok, format_result(result)}

      {:error, %MyXQL.Error{mysql: %{code: 1295}}} when params == [] ->
        case MyXQL.query(conn, sql, [], Keyword.put(q_opts, :query_type, :text)) do
          {:ok, %MyXQL.Result{} = result} -> {:ok, format_result(result)}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def format_result(%MyXQL.Result{columns: cols, rows: rows, num_rows: num_rows}) do
    str_cols = if is_list(cols), do: Enum.map(cols, &to_string/1), else: []
    safe_rows = if is_list(rows), do: rows, else: []
    %{columns: str_cols, rows: safe_rows, num_rows: num_rows || length(safe_rows)}
  end

  @impl true
  def list_schemas(conn) when is_pid(conn) do
    sql = """
    SELECT schema_name
    FROM information_schema.schemata
    WHERE schema_name NOT IN ('information_schema', 'mysql', 'performance_schema', 'sys')
    ORDER BY schema_name;
    """

    case execute_query(conn, sql, []) do
      {:ok, %{rows: rows}} when rows != [] ->
        Enum.map(rows, fn [s] -> to_string(s) end)

      _ ->
        ["public"]
    end
  end

  def list_schemas(_conn), do: ["public"]

  @impl true
  def list_tables(conn, schema) when is_pid(conn) do
    {sql, params} =
      if is_binary(schema) and schema != "" do
        {"""
         SELECT table_name
         FROM information_schema.tables
         WHERE table_schema = ? AND table_type IN ('BASE TABLE', 'VIEW')
         ORDER BY table_name;
         """, [schema]}
      else
        {"""
         SELECT table_name
         FROM information_schema.tables
         WHERE table_schema = DATABASE() AND table_type IN ('BASE TABLE', 'VIEW')
         ORDER BY table_name;
         """, []}
      end

    case execute_query(conn, sql, params) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [tbl] -> to_string(tbl) end)

      _ ->
        []
    end
  end

  @impl true
  def close(conn) when is_pid(conn) do
    if Process.alive?(conn) do
      GenServer.stop(conn)
    end
  rescue
    _ -> :ok
  end

  def close(_conn), do: :ok
end
