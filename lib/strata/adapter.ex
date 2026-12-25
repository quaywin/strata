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
  @callback execute_query(
              conn :: conn(),
              sql :: String.t(),
              params :: list(),
              opts :: keyword()
            ) ::
              {:ok, %{columns: [String.t()], rows: [list()]}} | {:error, term()}
  @callback execute_transaction(conn :: conn(), statements :: [{String.t(), [term()]}]) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback execute_transaction(
              conn :: conn(),
              statements :: [{String.t(), [term()]}],
              opts :: keyword()
            ) ::
              {:ok, non_neg_integer()} | {:error, term()}
  @callback list_schemas(conn :: conn()) :: [String.t()]
  @callback list_tables(conn :: conn(), schema :: String.t()) :: [String.t()]
  @callback close(conn :: conn()) :: :ok

  @optional_callbacks [
    test_connection: 3,
    probe_connection: 3,
    execute_query: 4,
    execute_transaction: 2,
    execute_transaction: 3
  ]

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
  @spec run_db_transaction(module(), pid(), [{String.t(), [term()]}], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def run_db_transaction(driver_mod, conn, statements, opts \\ [])

  def run_db_transaction(_driver_mod, conn, [], _opts) when is_pid(conn), do: {:ok, 0}

  def run_db_transaction(driver_mod, conn, statements, opts)
      when is_atom(driver_mod) and is_pid(conn) and is_list(statements) and is_list(opts) do
    tx_opts =
      case Keyword.get(opts, :timeout) do
        t when is_integer(t) and t > 0 -> [timeout: t]
        _ -> []
      end

    driver_mod.transaction(
      conn,
      fn tx_conn ->
        Enum.reduce(statements, 0, fn {sql, params}, count ->
          case driver_mod.query(tx_conn, sql, params, tx_opts) do
            {:ok, _res} -> count + 1
            {:error, reason} -> DBConnection.rollback(tx_conn, reason)
          end
        end)
      end,
      tx_opts
    )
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

  @ssl_modes [:disable, :require, :verify_ca, :verify_full]

  @doc "Returns supported SSL modes in UI display order."
  @spec ssl_modes() :: [atom()]
  def ssl_modes, do: @ssl_modes

  @doc "Normalizes an SSL mode atom or string (`disable`, `require`, `verify-ca`, `verify-full`)."
  @spec normalize_ssl_mode(term()) :: :disable | :require | :verify_ca | :verify_full
  def normalize_ssl_mode(mode) when mode in @ssl_modes, do: mode

  def normalize_ssl_mode(mode) when is_binary(mode) do
    case mode |> String.trim() |> String.downcase() |> String.replace("-", "_") do
      "require" -> :require
      "verify_ca" -> :verify_ca
      "verify_identity" -> :verify_full
      "verify_full" -> :verify_full
      _ -> :disable
    end
  end

  def normalize_ssl_mode(_), do: :disable

  @doc "Returns human-readable label for an SSL mode."
  @spec ssl_mode_label(atom()) :: String.t()
  def ssl_mode_label(:disable), do: "Disabled"
  def ssl_mode_label(:require), do: "Require (no CA check)"
  def ssl_mode_label(:verify_ca), do: "Verify CA"
  def ssl_mode_label(:verify_full), do: "Verify Full (CA + Host)"
  def ssl_mode_label(_), do: "Disabled"

  @doc """
  Resolves the effective SSL mode from profile options map.
  Legacy `ssl: true` without explicit `:ssl_mode` stays `:verify_full` to preserve security.
  """
  @spec effective_ssl_mode(map() | nil) :: :disable | :require | :verify_ca | :verify_full
  def effective_ssl_mode(nil), do: :disable

  def effective_ssl_mode(opts) when is_map(opts) do
    raw_mode = Map.get(opts, :ssl_mode) || Map.get(opts, "ssl_mode")
    ssl_flag = Map.get(opts, :ssl) || Map.get(opts, "ssl")

    cond do
      raw_mode != nil -> normalize_ssl_mode(raw_mode)
      ssl_flag == true -> :verify_full
      true -> :disable
    end
  end

  @doc """
  Converts profile options (`:ssl_mode`, `:ssl`, `:cacertfile`, `:ssl_opts`) into
  a driver-compatible `:ssl` option (`false` or keyword list) for Postgrex/MyXQL.
  """
  @spec resolve_ssl_option(map() | nil) :: false | keyword()
  def resolve_ssl_option(nil), do: false

  def resolve_ssl_option(opts) when is_map(opts) do
    explicit_ssl_opts = Map.get(opts, :ssl_opts) || Map.get(opts, "ssl_opts")

    cond do
      is_list(explicit_ssl_opts) and explicit_ssl_opts != [] ->
        explicit_ssl_opts

      true ->
        case effective_ssl_mode(opts) do
          :disable ->
            false

          :require ->
            [verify: :verify_none]

          :verify_ca ->
            ca_opts = build_ca_ssl_opts(opts)

            [
              verify: :verify_peer,
              customize_hostname_check: [match_fun: fn _ref, _id -> true end]
            ] ++ ca_opts

          :verify_full ->
            ca_opts = build_ca_ssl_opts(opts)

            [
              verify: :verify_peer,
              customize_hostname_check: [
                match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
              ]
            ] ++ ca_opts
        end
    end
  end

  defp build_ca_ssl_opts(opts) do
    raw_ca = Map.get(opts, :cacertfile) || Map.get(opts, "cacertfile")
    ca_str = raw_ca |> Strata.Core.EnvResolver.resolve_string() |> to_string() |> String.trim()

    if ca_str != "" do
      [cacertfile: ca_str |> Path.expand() |> String.to_charlist()]
    else
      [cacerts: :public_key.cacerts_get()]
    end
  end
end
