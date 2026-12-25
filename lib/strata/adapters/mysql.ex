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

  defp format_mysql_version(v) do
    trimmed = String.trim(v)

    cond do
      trimmed == "" -> nil
      String.contains?(String.downcase(trimmed), ["mariadb", "mysql"]) -> trimmed
      true -> "MySQL #{trimmed}"
    end
  end

  @doc false
  def mysql_opts(%ConnectionProfile{} = profile, host, port, extra_opts \\ []) do
    profile_opts =
      profile.options
      |> Kernel.||(%{})
      |> Map.drop([:safety_mode, :environment])
      |> Map.to_list()

    base = [
      hostname: host || "localhost",
      port: port || default_port(),
      username: profile.username || "root",
      password: profile.password || "",
      database: profile.database
    ]

    (base ++ profile_opts)
    |> Keyword.merge(extra_opts)
    |> Keyword.put_new(:pool_size, 2)
    |> Keyword.put_new(:connect_timeout, 5_000)
    |> Keyword.update(:socket_options, [keepalive: true], &merge_keepalive/1)
  end

  defp merge_keepalive(sock_opts) when is_list(sock_opts) do
    if Keyword.keyword?(sock_opts) do
      Keyword.put_new(sock_opts, :keepalive, true)
    else
      if :keepalive in sock_opts, do: sock_opts, else: [{:keepalive, true} | sock_opts]
    end
  end

  defp merge_keepalive(other), do: other

  @impl true
  def execute_transaction(conn, []) when is_pid(conn), do: {:ok, 0}

  def execute_transaction(conn, statements) when is_pid(conn) and is_list(statements) do
    MyXQL.transaction(conn, fn tx_conn ->
      Enum.reduce(statements, 0, fn {sql, params}, count ->
        case MyXQL.query(tx_conn, sql, params) do
          {:ok, _res} -> count + 1
          {:error, reason} -> DBConnection.rollback(tx_conn, reason)
        end
      end)
    end)
  end

  @impl true
  def execute_query(conn, sql, params) when is_pid(conn) do
    case MyXQL.query(conn, sql, params) do
      {:ok, %MyXQL.Result{columns: cols, rows: rows}} ->
        str_cols = Enum.map(cols, &to_string/1)
        {:ok, %{columns: str_cols, rows: rows}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_schemas(_conn) do
    ["public"]
  end

  @impl true
  def list_tables(conn, _schema) when is_pid(conn) do
    sql = """
    SELECT table_name
    FROM information_schema.tables
    WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE'
    ORDER BY table_name;
    """

    case execute_query(conn, sql, []) do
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
