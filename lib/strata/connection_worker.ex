defmodule Strata.ConnectionWorker do
  @moduledoc """
  GenServer handling persistent database connections for Postgres, MySQL, and SQLite.
  Supports SSH tunneling via Strata.SSHTunnel and supervised lifecycle via Strata.ConnectionSupervisor.
  """
  use GenServer, restart: :temporary

  alias Strata.ConnectionProfile
  alias Strata.ConnectionSupervisor
  alias Strata.Core.EnvResolver
  alias Strata.SSHProfileStore
  alias Strata.SSHTunnel

  # Client API

  @doc """
  Starts a ConnectionWorker with a given ConnectionProfile or `{profile, opts}` tuple.
  """
  def start_link({%ConnectionProfile{} = profile, opts}) when is_list(opts) do
    {name_opt, worker_opts} = Keyword.pop(opts, :name)

    if name_opt do
      GenServer.start_link(__MODULE__, {profile, worker_opts}, name: name_opt)
    else
      GenServer.start_link(__MODULE__, {profile, worker_opts})
    end
  end

  def start_link(%ConnectionProfile{} = profile, opts \\ []) do
    start_link({profile, opts})
  end

  @doc """
  Executes a SQL query using the supervised persistent ConnectionWorker for `profile`.
  Falls back to a transient worker if `ConnectionSupervisor` is not started.
  """
  def execute_query_for_profile(%ConnectionProfile{} = profile, sql, params \\ [])
      when is_binary(sql) do
    if Process.whereis(ConnectionSupervisor) && Process.whereis(Strata.ConnectionRegistry) do
      case ConnectionSupervisor.get_or_start_worker(profile) do
        {:ok, pid} ->
          execute_query(pid, sql, params)

        {:error, reason} ->
          {:error, reason}
      end
    else
      with_transient_worker(profile, fn pid -> execute_query(pid, sql, params) end)
    end
  end

  @doc """
  Returns true when `profile` supports a dedicated `:control` connection channel
  distinct from `:query` (true for PostgreSQL, MySQL, and file-backed SQLite; false for `:memory:`).
  """
  @spec control_channel_supported?(ConnectionProfile.t()) :: boolean()
  def control_channel_supported?(%ConnectionProfile{} = profile) do
    driver = Strata.Adapter.normalize_driver(profile.driver)
    !(driver == :sqlite and profile.database in [":memory:", "", nil])
  end

  @doc """
  Executes a metadata/control SQL query on an isolated `:control` channel (sharing any open SSH
  tunnel) so background schema refreshes and query cancellation never wait behind long queries.
  Falls back to `:query` for `:sqlite` `:memory:` databases.
  """
  @spec execute_control_query_for_profile(ConnectionProfile.t(), String.t(), [term()]) ::
          {:ok, map()} | {:error, term()}
  def execute_control_query_for_profile(%ConnectionProfile{} = profile, sql, params \\ [])
      when is_binary(sql) do
    if control_channel_supported?(profile) and is_pid(Process.whereis(ConnectionSupervisor)) and
         is_pid(Process.whereis(Strata.ConnectionRegistry)) do
      case ConnectionSupervisor.get_or_start_worker(profile, channel: :control) do
        {:ok, pid} -> execute_query(pid, sql, params)
        {:error, reason} -> {:error, reason}
      end
    else
      execute_query_for_profile(profile, sql, params)
    end
  end

  @doc """
  Runs `fun.(worker_pid)` against the isolated `:control` worker when supported,
  falling back to `with_worker/2` for `:sqlite` `:memory:`.
  """
  @spec with_control_worker(ConnectionProfile.t(), (pid() -> term())) ::
          {:ok, term()} | {:error, term()}
  def with_control_worker(%ConnectionProfile{} = profile, fun) when is_function(fun, 1) do
    if control_channel_supported?(profile) and is_pid(Process.whereis(ConnectionSupervisor)) and
         is_pid(Process.whereis(Strata.ConnectionRegistry)) do
      case ConnectionSupervisor.get_or_start_worker(profile, channel: :control) do
        {:ok, pid} -> {:ok, fun.(pid)}
        {:error, reason} -> {:error, reason}
      end
    else
      with_worker(profile, fun)
    end
  end

  @doc """
  Attempts to cancel an in-flight query running on the `:query` worker for `profile`
  via the isolated `:control` channel (`pg_cancel_backend` on Postgres, `KILL QUERY` on MySQL).
  """
  @spec cancel_active_query(ConnectionProfile.t()) :: :ok | {:error, term()}
  def cancel_active_query(%ConnectionProfile{} = profile) do
    driver = Strata.Adapter.normalize_driver(profile.driver)
    backend_pid = Strata.DataStore.get_backend_pid(profile.id)

    case {driver, backend_pid} do
      {:postgres, pid} when is_integer(pid) ->
        case execute_control_query_for_profile(profile, "SELECT pg_cancel_backend($1)", [pid]) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:mysql, pid} when is_integer(pid) ->
        case execute_control_query_for_profile(profile, "KILL QUERY #{pid}", []) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      _ ->
        {:error, :cancel_not_supported}
    end
  end

  @doc """
  Runs `fun.(worker_pid)` against a persistent supervised ConnectionWorker for `profile`
  (or a transient worker when the supervisor is unavailable).
  """
  def with_worker(%ConnectionProfile{} = profile, fun) when is_function(fun, 1) do
    if Process.whereis(ConnectionSupervisor) && Process.whereis(Strata.ConnectionRegistry) do
      case ConnectionSupervisor.get_or_start_worker(profile) do
        {:ok, pid} -> {:ok, fun.(pid)}
        {:error, reason} -> {:error, reason}
      end
    else
      case start_link(profile) do
        {:ok, pid} ->
          try do
            {:ok, fun.(pid)}
          after
            stop(pid)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Executes a list of `{sql, params}` statements inside an explicit database
  transaction (`BEGIN` ... `COMMIT`, or `ROLLBACK` on failure) on the persistent
  or transient worker for `profile`.
  """
  @spec execute_transaction_for_profile(ConnectionProfile.t(), [{String.t(), [term()]}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def execute_transaction_for_profile(%ConnectionProfile{} = profile, statements)
      when is_list(statements) do
    case with_worker(profile, fn pid -> execute_transaction(pid, statements) end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Executes `{sql, params}` statements inside a single DB transaction on `worker`.
  """
  @spec execute_transaction(pid() | atom(), [{String.t(), [term()]}]) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def execute_transaction(worker, statements) when is_list(statements) do
    GenServer.call(worker, {:execute_transaction, statements}, 30_000)
  catch
    :exit, reason -> {:error, reason}
  end

  @doc """
  Executes a SQL query on the connection worker process.
  Returns `{:ok, %{columns: [String.t()], rows: [list()]}}` or `{:error, term()}`.
  """
  def execute_query(worker, sql, params \\ []) when is_binary(sql) do
    GenServer.call(worker, {:execute_query, sql, params}, 30_000)
  catch
    :exit, reason -> {:error, reason}
  end

  @doc """
  Returns the current connection status (`:connected`, `:disconnected`, etc.).
  """
  def get_status(worker) do
    GenServer.call(worker, :get_status, 1_000)
  catch
    :exit, _ -> :disconnected
  end

  @doc """
  Returns the normalized driver atom for this worker.
  """
  def get_driver(worker) do
    GenServer.call(worker, :get_driver, 1_000)
  catch
    :exit, _ -> :sqlite
  end

  @doc """
  Tests connection for either a ConnectionProfile struct or a running worker PID.
  Returns `:ok` or `{:error, term()}`.
  """
  def test_connection(%ConnectionProfile{} = raw_profile) do
    profile = EnvResolver.resolve_profile(raw_profile)
    driver = Strata.Adapter.normalize_driver(profile.driver)
    adapter = Strata.Adapter.for_driver(driver)

    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :test_connection, 3) do
      case setup_network(profile, driver) do
        {:ok, host, port, tunnel_pid} ->
          try do
            adapter.test_connection(profile, host, port)
          after
            cleanup_tunnel(tunnel_pid)
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      with_transient_worker(profile, &test_connection/1)
    end
  end

  def test_connection(pid) when is_pid(pid) or is_atom(pid) do
    case execute_query(pid, probe_query(pid)) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Probes a `%ConnectionProfile{}` and returns rich connection metadata
  (`{:ok, %{latency_ms: integer(), server_version: String.t() | nil, driver: atom(), ssh?: boolean()}}`)
  or `{:error, reason}`.
  """
  @spec probe_connection(ConnectionProfile.t()) :: {:ok, map()} | {:error, term()}
  def probe_connection(%ConnectionProfile{} = raw_profile) do
    t0 = System.monotonic_time(:microsecond)
    profile = EnvResolver.resolve_profile(raw_profile)
    driver = Strata.Adapter.normalize_driver(profile.driver)
    adapter = Strata.Adapter.for_driver(driver)

    result =
      if Code.ensure_loaded?(adapter) and function_exported?(adapter, :probe_connection, 3) do
        case setup_network(profile, driver) do
          {:ok, host, port, tunnel_pid} ->
            ssh? = tunnel_pid != nil

            try do
              case adapter.probe_connection(profile, host, port) do
                {:ok, info} when is_map(info) -> {:ok, Map.put(info, :ssh?, ssh?)}
                {:error, reason} -> {:error, reason}
              end
            after
              cleanup_tunnel(tunnel_pid)
            end

          {:error, reason} ->
            {:error, reason}
        end
      else
        case test_connection(raw_profile) do
          :ok -> {:ok, %{server_version: nil, ssh?: false}}
          {:error, reason} -> {:error, reason}
        end
      end

    case result do
      {:ok, info} ->
        latency_ms = max(0, div(System.monotonic_time(:microsecond) - t0, 1_000))

        {:ok,
         %{
           latency_ms: latency_ms,
           server_version: Map.get(info, :server_version),
           driver: driver,
           ssh?: Map.get(info, :ssh?, false)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns live server version & latency diagnostics for an active supervised connection worker
  when running, or `{:ok, %{status: :idle, latency_ms: nil, server_version: nil}}`.
  """
  @spec live_diagnostics(ConnectionProfile.t()) :: {:ok, map()} | {:error, term()}
  def live_diagnostics(%ConnectionProfile{} = profile) do
    running? =
      Process.whereis(Strata.ConnectionRegistry) != nil and
        match?({:ok, _}, ConnectionSupervisor.lookup_worker(profile.id))

    if running? do
      driver = Strata.Adapter.normalize_driver(profile.driver)

      sql =
        case driver do
          :postgres -> "SHOW server_version"
          :mysql -> "SELECT VERSION()"
          :sqlite -> "SELECT sqlite_version()"
          _ -> "SELECT 1"
        end

      t0 = System.monotonic_time(:microsecond)

      case execute_control_query_for_profile(profile, sql) do
        {:ok, %{rows: [[ver | _] | _]}} ->
          latency_ms = max(0, div(System.monotonic_time(:microsecond) - t0, 1_000))

          formatted_ver =
            case driver do
              :postgres -> "PostgreSQL #{ver}"
              :sqlite -> "SQLite #{ver}"
              :mysql -> format_mysql_diag_version(to_string(ver))
              _ -> to_string(ver)
            end

          {:ok, %{status: :connected, latency_ms: latency_ms, server_version: formatted_ver}}

        {:ok, _} ->
          latency_ms = max(0, div(System.monotonic_time(:microsecond) - t0, 1_000))
          {:ok, %{status: :connected, latency_ms: latency_ms, server_version: nil}}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:ok, %{status: :idle, latency_ms: nil, server_version: nil}}
    end
  end

  defp format_mysql_diag_version(v) do
    trimmed = String.trim(v)

    cond do
      trimmed == "" -> nil
      String.contains?(String.downcase(trimmed), ["mariadb", "mysql"]) -> trimmed
      true -> "MySQL #{trimmed}"
    end
  end

  def stop(pid) when is_pid(pid) or is_atom(pid) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  defp with_transient_worker(%ConnectionProfile{} = profile, fun) do
    case GenServer.start(__MODULE__, {profile, []}) do
      {:ok, pid} ->
        try do
          fun.(pid)
        after
          stop(pid)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Server Callbacks

  @impl true
  def init({%ConnectionProfile{} = profile, opts}) do
    Process.flag(:trap_exit, true)
    channel = Keyword.get(opts, :channel, :query)
    broadcast_status(channel, profile.id, :connecting)

    case connect_db(profile, channel) do
      {:ok, state} ->
        broadcast_status(channel, profile.id, :connected)
        {:ok, Map.put(state, :status, :connected)}

      {:error, reason} ->
        broadcast_status(channel, profile.id, :disconnected)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:execute_query, sql, params}, _from, state) do
    case ensure_connected(state) do
      {:ok, active_state} ->
        case run_query(active_state.driver, active_state.conn, sql, params) do
          {:ok, res} ->
            {:reply, {:ok, res}, active_state}

          {:error, reason} ->
            {:reply, {:error, reason}, active_state}
        end

      {:error, reason, failed_state} ->
        {:reply, {:error, reason}, failed_state}
    end
  end

  @impl true
  def handle_call({:execute_transaction, statements}, _from, state) do
    case ensure_connected(state) do
      {:ok, active_state} ->
        result = run_transaction(active_state.driver, active_state.conn, statements)
        {:reply, result, active_state}

      {:error, reason, failed_state} ->
        {:reply, {:error, reason}, failed_state}
    end
  end

  @impl true
  def handle_call(:get_driver, _from, state) do
    {:reply, state.driver, state}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    {:reply, Map.get(state, :status, :connected), state}
  end

  defp run_transaction(_driver, _conn, []), do: {:ok, 0}

  defp run_transaction(driver, conn, statements) do
    with {:ok, _} <- run_query(driver, conn, "BEGIN", []),
         :ok <- run_transaction_steps(driver, conn, statements),
         {:ok, _} <- run_query(driver, conn, "COMMIT", []) do
      {:ok, length(statements)}
    else
      {:error, reason} ->
        _ = run_query(driver, conn, "ROLLBACK", [])
        {:error, reason}
    end
  end

  defp run_transaction_steps(_driver, _conn, []), do: :ok

  defp run_transaction_steps(driver, conn, [{sql, params} | rest]) do
    case run_query(driver, conn, sql, params) do
      {:ok, _res} -> run_transaction_steps(driver, conn, rest)
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, _reason}, %{conn: pid} = state) when is_pid(pid) do
    channel = Map.get(state, :channel, :query)

    if channel == :query do
      Strata.DataStore.delete_backend_pid(state.profile.id)
    end

    broadcast_status(channel, state.profile.id, :disconnected)
    {:noreply, %{state | conn: nil, status: :disconnected}}
  end

  def handle_info({:EXIT, pid, _reason}, %{tunnel_pid: pid} = state) when is_pid(pid) do
    channel = Map.get(state, :channel, :query)
    close_db(state.driver, state.conn)

    if channel == :query do
      Strata.DataStore.delete_backend_pid(state.profile.id)
      Strata.DataStore.delete_tunnel_endpoint(state.profile.id)
    end

    broadcast_status(channel, state.profile.id, :disconnected)
    {:noreply, %{state | conn: nil, tunnel_pid: nil, status: :disconnected}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    channel = Map.get(state, :channel, :query)
    close_db(state.driver, state.conn)

    if Map.get(state, :tunnel_pid) do
      if channel == :query, do: Strata.DataStore.delete_tunnel_endpoint(state.profile.id)
      SSHTunnel.stop(state.tunnel_pid)
    end

    if channel == :query do
      Strata.DataStore.delete_backend_pid(state.profile.id)
    end

    broadcast_status(channel, state.profile.id, :disconnected)
    :ok
  end

  # Private Helpers

  defp ensure_connected(%{conn: conn} = state) when is_pid(conn) do
    if Process.alive?(conn) do
      {:ok, state}
    else
      reconnect_db(state)
    end
  end

  defp ensure_connected(%{conn: nil} = state), do: reconnect_db(state)
  defp ensure_connected(state), do: {:ok, state}

  defp reconnect_db(state) do
    channel = Map.get(state, :channel, :query)
    if state.tunnel_pid, do: Strata.DataStore.delete_tunnel_endpoint(state.profile.id)
    cleanup_tunnel(state.tunnel_pid)
    broadcast_status(channel, state.profile.id, :connecting)

    case connect_db(state.profile, channel) do
      {:ok, new_state} ->
        broadcast_status(channel, state.profile.id, :connected)
        {:ok, Map.put(new_state, :status, :connected)}

      {:error, reason} ->
        if channel == :query, do: Strata.DataStore.delete_backend_pid(state.profile.id)
        broadcast_status(channel, state.profile.id, :disconnected)
        {:error, reason, %{state | conn: nil, tunnel_pid: nil, status: :disconnected}}
    end
  end

  defp broadcast_status(:query, profile_id, status) do
    if is_binary(profile_id) && Process.whereis(Strata.PubSub) do
      Phoenix.PubSub.broadcast(
        Strata.PubSub,
        "connections",
        {:connection_status, profile_id, status}
      )
    end
  end

  defp broadcast_status(_channel, _profile_id, _status), do: :ok

  defp probe_query(pid) do
    driver = get_driver(pid)
    adapter = Strata.Adapter.for_driver(driver)
    adapter.probe_query()
  rescue
    _ -> "SELECT 1"
  end

  defp connect_db(%ConnectionProfile{} = raw_profile, channel) do
    profile = EnvResolver.resolve_profile(raw_profile)
    driver = Strata.Adapter.normalize_driver(profile.driver)

    with {:ok, host, port, tunnel_pid} <- setup_network_for_channel(profile, driver, channel) do
      try do
        adapter = Strata.Adapter.for_driver(driver)

        case adapter.connect(profile, host, port) do
          {:ok, conn} ->
            if channel == :query do
              if is_pid(tunnel_pid) do
                Strata.DataStore.put_tunnel_endpoint(profile.id, host, port, tunnel_pid)
              end

              Strata.DataStore.put_backend_pid(profile.id, fetch_backend_pid(driver, conn))
            end

            {:ok,
             %{
               channel: channel,
               driver: driver,
               adapter: adapter,
               conn: conn,
               tunnel_pid: tunnel_pid,
               profile: profile
             }}

          {:error, reason} ->
            cleanup_tunnel(tunnel_pid)
            {:error, reason}
        end
      rescue
        e ->
          cleanup_tunnel(tunnel_pid)
          {:error, Exception.message(e)}
      end
    end
  end

  defp setup_network_for_channel(%ConnectionProfile{} = profile, _driver, :control) do
    case Strata.DataStore.get_tunnel_endpoint(profile.id) do
      {:ok, host, port} ->
        {:ok, host, port, nil}

      :miss ->
        setup_network(profile, Strata.Adapter.normalize_driver(profile.driver))
    end
  end

  defp setup_network_for_channel(profile, driver, _channel) do
    setup_network(profile, driver)
  end

  defp fetch_backend_pid(:postgres, conn) do
    case run_query(:postgres, conn, "SELECT pg_backend_pid()", []) do
      {:ok, %{rows: [[pid | _] | _]}} when is_integer(pid) -> pid
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp fetch_backend_pid(:mysql, conn) do
    case run_query(:mysql, conn, "SELECT CONNECTION_ID()", []) do
      {:ok, %{rows: [[pid | _] | _]}} when is_integer(pid) -> pid
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp fetch_backend_pid(_driver, _conn), do: nil

  defp setup_network(%ConnectionProfile{ssh: ssh} = profile, driver) when is_map(ssh) do
    ssh_host = to_string(Map.get(ssh, :host) || "") |> String.trim()

    if ssh_host == "" do
      setup_network(%{profile | ssh: nil}, driver)
    else
      ssh_profile = %Strata.SSHProfile{
        id: "#{profile.id}_manual_ssh",
        name: "Manual SSH",
        host: ssh_host,
        port: Map.get(ssh, :port) || 22,
        username: blank_to_nil(Map.get(ssh, :username)),
        password: blank_to_nil(Map.get(ssh, :password)),
        identity_file: blank_to_nil(Map.get(ssh, :identity_file))
      }

      connect_via_ssh_profile(ssh_profile, profile, driver)
    end
  end

  defp setup_network(%ConnectionProfile{ssh_profile_id: ssh_id} = profile, driver)
       when is_binary(ssh_id) and ssh_id != "" do
    try do
      case SSHProfileStore.get_profile(ssh_id) do
        nil ->
          {:error, {:ssh_tunnel_failed, "SSH profile '#{ssh_id}' not found"}}

        ssh_profile ->
          connect_via_ssh_profile(ssh_profile, profile, driver)
      end
    rescue
      e -> {:error, {:ssh_tunnel_failed, Exception.message(e)}}
    catch
      _, reason -> {:error, {:ssh_tunnel_failed, reason}}
    end
  end

  defp setup_network(profile, _driver) do
    {:ok, profile.host, profile.port, nil}
  end

  defp connect_via_ssh_profile(ssh_profile, profile, driver) do
    target_host = profile.host || "localhost"
    target_port = profile.port || Strata.Adapter.default_port(driver)

    case SSHTunnel.connect(EnvResolver.resolve_ssh_profile(ssh_profile), target_host, target_port) do
      {:ok, local_port, tunnel_pid} ->
        {:ok, "127.0.0.1", local_port, tunnel_pid}

      {:error, reason} ->
        {:error, {:ssh_tunnel_failed, reason}}
    end
  rescue
    e -> {:error, {:ssh_tunnel_failed, Exception.message(e)}}
  catch
    _, reason -> {:error, {:ssh_tunnel_failed, reason}}
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp blank_to_nil(val), do: val

  defp cleanup_tunnel(nil), do: :ok
  defp cleanup_tunnel(pid) when is_pid(pid), do: SSHTunnel.stop(pid)

  defp run_query(driver, conn, sql, params) do
    adapter = Strata.Adapter.for_driver(driver)
    adapter.execute_query(conn, sql, params)
  end

  defp close_db(_driver, nil), do: :ok

  defp close_db(driver, conn) do
    adapter = Strata.Adapter.for_driver(driver)
    adapter.close(conn)
  rescue
    _ -> :ok
  end
end
