defmodule Strata.Adapter.Postgres do
  @moduledoc """
  PostgreSQL database adapter implementing `Strata.Adapter` behaviour.
  """
  @behaviour Strata.Adapter

  alias Strata.ConnectionProfile

  @impl true
  def default_port, do: 5432

  @impl true
  def probe_query, do: "SELECT 1"

  @impl true
  def connect(%ConnectionProfile{} = profile, host, port) do
    connect(profile, host, port, [])
  end

  @doc "Connects to PostgreSQL with optional driver overrides (e.g. `:after_connect`)."
  def connect(%ConnectionProfile{} = profile, host, port, opts) when is_list(opts) do
    _ = Application.ensure_all_started(:postgrex)

    case Postgrex.start_link(pg_opts(profile, host, port, opts)) do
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
    _ = Application.ensure_all_started(:postgrex)
    opts = profile |> pg_opts(host, port) |> Postgrex.Utils.default_opts()

    Strata.Adapter.run_isolated(fn ->
      case Postgrex.Protocol.connect(opts) do
        {:ok, state} ->
          version =
            case Postgrex.Parameters.fetch(state.parameters) do
              {:ok, %{"server_version" => v}} when is_binary(v) and v != "" ->
                "PostgreSQL #{v}"

              _ ->
                nil
            end

          _ = Postgrex.Protocol.disconnect(:normal, state)
          {:ok, %{server_version: version}}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  @doc false
  def pg_opts(%ConnectionProfile{} = profile, host, port, extra_opts \\ []) do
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
      username: profile.username || "postgres",
      password: profile.password || "",
      database: profile.database || "postgres",
      ssl: ssl_opt
    ]

    (base ++ profile_opts)
    |> Keyword.merge(extra_opts)
    |> Keyword.put_new(:pool_size, 2)
    |> Keyword.put_new(:connect_timeout, 5_000)
    |> Keyword.put_new(:idle_interval, 15_000)
    |> Keyword.update(:socket_options, [keepalive: true], &Strata.Adapter.merge_keepalive/1)
  end

  @impl true
  def execute_transaction(conn, statements) when is_pid(conn) and is_list(statements) do
    execute_transaction(conn, statements, [])
  end

  @impl true
  def execute_transaction(conn, statements, opts)
      when is_pid(conn) and is_list(statements) and is_list(opts) do
    Strata.Adapter.run_db_transaction(Postgrex, conn, statements, opts)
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

    case Postgrex.query(conn, sql, params, q_opts) do
      {:ok, %Postgrex.Result{} = result} ->
        {:ok, format_result(result)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def format_result(%Postgrex.Result{columns: cols, rows: rows, num_rows: num_rows}) do
    str_cols = if is_list(cols), do: Enum.map(cols, &to_string/1), else: []
    safe_rows = if is_list(rows), do: rows, else: []
    %{columns: str_cols, rows: safe_rows, num_rows: num_rows || length(safe_rows)}
  end

  @impl true
  def list_schemas(conn) when is_pid(conn) do
    sql = """
    SELECT schema_name
    FROM information_schema.schemata
    WHERE schema_name NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
      AND schema_name NOT LIKE 'pg_temp%'
      AND schema_name NOT LIKE 'pg_toast_temp%'
    ORDER BY schema_name;
    """

    case execute_query(conn, sql, []) do
      {:ok, %{rows: rows}} ->
        schemas = Enum.map(rows, fn [s] -> to_string(s) end)
        if schemas != [], do: schemas, else: ["public"]

      _ ->
        ["public"]
    end
  end

  @impl true
  def list_tables(conn, schema) when is_pid(conn) do
    schema_name = if is_binary(schema) and schema != "", do: schema, else: "public"

    sql = """
    SELECT cl.relname
    FROM pg_catalog.pg_class cl
    JOIN pg_catalog.pg_namespace ns ON ns.oid = cl.relnamespace
    WHERE ns.nspname = $1
      AND cl.relkind IN ('r', 'p', 'v', 'm')
    ORDER BY cl.relname;
    """

    case execute_query(conn, sql, [schema_name]) do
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
