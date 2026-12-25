defmodule Strata.Adapter do
  @moduledoc """
  Behaviour specification for database adapters (Postgres, MySQL, SQLite, etc.).
  Defines standard contracts for connection management, query execution, and schema inspection.
  """

  alias Strata.ConnectionProfile

  @type conn :: term()

  @callback default_port() :: pos_integer()
  @callback probe_query() :: String.t()
  @callback connect(profile :: ConnectionProfile.t(), host :: String.t(), port :: integer()) ::
              {:ok, conn()} | {:error, term()}
  @callback test_connection(
              profile :: ConnectionProfile.t(),
              host :: String.t(),
              port :: integer()
            ) :: :ok | {:error, term()}
  @callback probe_connection(
              profile :: ConnectionProfile.t(),
              host :: String.t(),
              port :: integer()
            ) :: {:ok, map()} | {:error, term()}
  @callback execute_query(conn :: conn(), sql :: String.t(), params :: list()) ::
              {:ok, %{columns: [String.t()], rows: [list()]}} | {:error, term()}
  @callback execute_transaction(conn :: conn(), statements :: [{String.t(), [term()]}]) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback list_schemas(conn :: conn()) :: [String.t()]
  @callback list_tables(conn :: conn(), schema :: String.t()) :: [String.t()]
  @callback close(conn :: conn()) :: :ok

  @optional_callbacks [test_connection: 3, probe_connection: 3, execute_transaction: 2]

  @doc """
  Executes `fun` inside an isolated monitored process so driver-level `trap_exit`
  changes or crashes never leak into the caller and always return `{:error, reason}`.
  Kills the isolated process and returns `{:error, :timeout}` after `timeout_ms`.
  """
  @spec run_isolated((-> :ok | {:ok, term()} | {:error, term()}), timeout()) ::
          :ok | {:ok, term()} | {:error, term()}
  def run_isolated(fun, timeout_ms \\ 15_000) when is_function(fun, 0) do
    parent = self()
    ref = make_ref()

    {pid, mon_ref} =
      spawn_monitor(fn ->
        result =
          try do
            fun.()
          rescue
            e -> {:error, e}
          catch
            kind, reason -> {:error, {kind, reason}}
          end

        send(parent, {ref, result})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(mon_ref, [:flush])
        result

      {:DOWN, ^mon_ref, :process, _pid, reason} ->
        {:error, reason}
    after
      timeout_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(mon_ref, [:flush])
        {:error, :timeout}
    end
  end

  @doc """
  Returns list of all supported driver atoms.
  """
  @spec supported_drivers() :: [atom()]
  def supported_drivers do
    [:postgres, :mysql, :sqlite]
  end

  @doc """
  Maps driver atom or string to its implementing Adapter module.
  Raises ArgumentError if driver is unsupported.
  """
  @spec for_driver(atom() | String.t()) :: module()
  def for_driver(driver) when is_binary(driver) do
    for_driver(String.to_atom(driver))
  end

  def for_driver(driver) when is_atom(driver) do
    case normalize_driver(driver) do
      :postgres -> Strata.Adapter.Postgres
      :mysql -> Strata.Adapter.MySQL
      :sqlite -> Strata.Adapter.SQLite
      other -> raise ArgumentError, "Unsupported database driver: #{inspect(other)}"
    end
  end

  @doc """
  Normalizes driver string/atom alias to canonical driver atom.
  """
  @spec normalize_driver(atom() | String.t()) :: atom()
  def normalize_driver(driver) when is_atom(driver) do
    driver_str = Atom.to_string(driver) |> String.downcase()

    cond do
      driver_str in ["sqlite", "sqlite3"] -> :sqlite
      driver_str in ["postgres", "postgresql", "postgrex"] -> :postgres
      driver_str in ["mysql", "mariadb", "myxql"] -> :mysql
      true -> driver
    end
  end

  def normalize_driver(driver) when is_binary(driver) do
    normalize_driver(String.to_atom(driver))
  end

  @doc """
  Returns default port for given driver atom or string.
  """
  @spec default_port(atom() | String.t()) :: integer()
  def default_port(driver) do
    try do
      adapter = for_driver(driver)
      adapter.default_port()
    rescue
      _ -> 0
    end
  end

  @doc """
  Ensures TCP `keepalive: true` is present in `:socket_options` without overriding
  an explicit caller-provided `:keepalive` setting or other socket options.
  """
  @spec merge_keepalive(term()) :: term()
  def merge_keepalive(sock_opts) when is_list(sock_opts) do
    if Keyword.keyword?(sock_opts) do
      Keyword.put_new(sock_opts, :keepalive, true)
    else
      if :keepalive in sock_opts, do: sock_opts, else: [{:keepalive, true} | sock_opts]
    end
  end

  def merge_keepalive(other), do: other

  @doc """
  Executes `{sql, params}` statements inside a single `DBConnection` transaction
  using `driver_mod.transaction/2` and rolling back on the first error.
  """
  @spec run_db_transaction(module(), pid(), [{String.t(), [term()]}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def run_db_transaction(_driver_mod, conn, []) when is_pid(conn), do: {:ok, 0}

  def run_db_transaction(driver_mod, conn, statements)
      when is_atom(driver_mod) and is_pid(conn) and is_list(statements) do
    driver_mod.transaction(conn, fn tx_conn ->
      Enum.reduce(statements, 0, fn {sql, params}, count ->
        case driver_mod.query(tx_conn, sql, params) do
          {:ok, _res} -> count + 1
          {:error, reason} -> DBConnection.rollback(tx_conn, reason)
        end
      end)
    end)
  end

  @doc """
  Safely quotes a SQL identifier (table or schema name) for the given driver.
  """
  @spec quote_identifier(atom() | String.t(), String.t()) :: String.t()
  def quote_identifier(driver, identifier) when is_binary(identifier) do
    case normalize_driver(driver) do
      :mysql ->
        escaped = String.replace(identifier, "`", "``")
        "`#{escaped}`"

      _ ->
        escaped = String.replace(identifier, "\"", "\"\"")
        "\"#{escaped}\""
    end
  end
end
