defmodule Strata.SSHTunnel do
  @moduledoc """
  Manages SSH port forwarding using Erlang's `:ssh` application with TCP keepalive,
  disconnect notification, periodic liveness checks, and crash-safe shutdown.
  """
  use GenServer, restart: :temporary

  alias Strata.SSHProfile

  @keepalive_interval_ms 15_000

  @doc """
  Starts an SSH tunnel GenServer process.
  Options:
    - `:ssh_profile` - `Strata.SSHProfile` struct (required)
    - `:target_host` - String target host (default `"127.0.0.1"`)
    - `:target_port` - Integer target port (required)
    - `:name` - Optional registered name (e.g. `{:via, Registry, ...}`)
  """
  def start_link(opts) when is_list(opts) do
    {name_opt, worker_opts} = Keyword.pop(opts, :name)

    if name_opt do
      GenServer.start_link(__MODULE__, worker_opts, name: name_opt)
    else
      GenServer.start_link(__MODULE__, worker_opts)
    end
  end

  @doc """
  Helper to establish a tunnel and return `{:ok, local_port, tunnel_pid}` or `{:error, reason}`.
  """
  def connect(%SSHProfile{} = profile, target_host, target_port) do
    case GenServer.start(__MODULE__,
           ssh_profile: profile,
           target_host: target_host,
           target_port: target_port
         ) do
      {:ok, pid} ->
        case get_port(pid) do
          {:ok, port} ->
            {:ok, port, pid}

          {:error, reason} ->
            stop(pid)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Returns `{:ok, local_port}` or `{:error, reason}` if the tunnel exited or timed out."
  def get_port(pid) when is_pid(pid) do
    GenServer.call(pid, :get_port, 5_000)
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Stops a running SSH tunnel safely even if it has already exited."
  def stop(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      GenServer.stop(pid)
    else
      :ok
    end
  catch
    :exit, _ -> :ok
  end

  def stop(_), do: :ok

  # GenServer Callbacks

  @impl true
  def init(opts) do
    ssh_profile = Keyword.fetch!(opts, :ssh_profile)
    target_host = Keyword.get(opts, :target_host, "127.0.0.1")
    target_port = Keyword.fetch!(opts, :target_port)

    Application.ensure_all_started(:ssh)

    host_charlist = String.to_charlist(ssh_profile.host)
    port = ssh_profile.port || 22
    self_pid = self()

    ssh_opts = build_ssh_opts(ssh_profile, self_pid)

    case connect_with_agent_fallback(host_charlist, port, ssh_profile, ssh_opts) do
      {:ok, conn_ref} ->
        target_host_charlist = String.to_charlist(target_host)

        case :ssh.tcpip_tunnel_to_server(
               conn_ref,
               {127, 0, 0, 1},
               0,
               target_host_charlist,
               target_port
             ) do
          {:ok, local_port} ->
            conn_mon = if is_pid(conn_ref), do: Process.monitor(conn_ref), else: nil
            timer = Process.send_after(self(), :keepalive_tick, @keepalive_interval_ms)

            {:ok,
             %{
               conn_ref: conn_ref,
               conn_mon: conn_mon,
               keepalive_timer: timer,
               local_port: local_port,
               target_host: target_host,
               target_port: target_port
             }}

          {:error, reason} ->
            safe_ssh_close(conn_ref)
            {:stop, reason}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:get_port, _from, state) do
    {:reply, {:ok, state.local_port}, state}
  end

  @impl true
  def handle_info(:ssh_disconnected, state) do
    {:stop, :ssh_disconnected, %{state | conn_ref: nil}}
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, %{conn_mon: mon} = state)
      when is_reference(mon) do
    {:stop, {:ssh_disconnected, reason}, %{state | conn_ref: nil, conn_mon: nil}}
  end

  def handle_info(:keepalive_tick, %{conn_ref: conn_ref} = state) when not is_nil(conn_ref) do
    alive? =
      try do
        match?([_ | _], :ssh.connection_info(conn_ref, [:client_version]))
      catch
        _, _ -> false
      end

    if alive? do
      timer = Process.send_after(self(), :keepalive_tick, @keepalive_interval_ms)
      {:noreply, %{state | keepalive_timer: timer}}
    else
      {:stop, :ssh_keepalive_failed, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if is_reference(Map.get(state, :keepalive_timer)) do
      Process.cancel_timer(state.keepalive_timer)
    end

    if Map.get(state, :conn_ref) != nil do
      safe_ssh_close(state.conn_ref)
    end

    :ok
  end

  defp safe_ssh_close(conn_ref) do
    :ssh.close(conn_ref)
  catch
    _, _ -> :ok
  end

  @doc false
  def build_ssh_opts(%SSHProfile{} = profile, self_pid \\ self()) do
    strict_host_key? = Map.get(profile, :strict_host_key, false) == true

    opts = [
      # Defaults to false for backward compatibility; set strict_host_key: true to enforce ~/.ssh/known_hosts.
      silently_accept_hosts: not strict_host_key?,
      user_interaction: false,
      connect_timeout: 5000,
      keepalive: true,
      disconnectfun: fn _reason -> send(self_pid, :ssh_disconnected) end
    ]

    opts =
      if profile.username && profile.username != "" do
        [{:user, String.to_charlist(profile.username)} | opts]
      else
        opts
      end

    opts =
      if profile.password && profile.password != "" do
        [{:password, String.to_charlist(profile.password)} | opts]
      else
        opts
      end

    expanded_id =
      if is_binary(profile.identity_file) and profile.identity_file != "" do
        Path.expand(profile.identity_file)
      else
        nil
      end

    default_ssh_dir = Path.expand("~/.ssh")

    user_dir =
      cond do
        expanded_id && File.exists?(expanded_id) -> Path.dirname(expanded_id)
        File.dir?(default_ssh_dir) -> default_ssh_dir
        true -> nil
      end

    opts =
      if user_dir do
        [{:user_dir, String.to_charlist(user_dir)} | opts]
      else
        opts
      end

    opts =
      if profile.passphrase && profile.passphrase != "" do
        pass_cl = String.to_charlist(profile.passphrase)

        [
          {:rsa_pass_phrase, pass_cl},
          {:dsa_pass_phrase, pass_cl},
          {:ecdsa_pass_phrase, pass_cl}
          | opts
        ]
      else
        opts
      end

    opts =
      if expanded_id && File.exists?(expanded_id) do
        [
          {:key_cb,
           {Strata.SSHKeyCallback, [identity_file: expanded_id, passphrase: profile.passphrase]}}
          | opts
        ]
      else
        opts
      end

    opts
  end

  defp connect_with_agent_fallback(host_charlist, port, %SSHProfile{} = profile, ssh_opts) do
    has_explicit_key? =
      is_binary(profile.identity_file) and profile.identity_file != "" and
        File.exists?(Path.expand(profile.identity_file))

    has_password? = is_binary(profile.password) and profile.password != ""

    if not has_explicit_key? and not has_password? and ssh_agent_available?() do
      agent_opts = [{:key_cb, {:ssh_agent, []}} | Keyword.delete(ssh_opts, :key_cb)]

      case :ssh.connect(host_charlist, port, agent_opts, 5000) do
        {:ok, _} = ok -> ok
        {:error, _agent_reason} -> :ssh.connect(host_charlist, port, ssh_opts, 5000)
      end
    else
      :ssh.connect(host_charlist, port, ssh_opts, 5000)
    end
  end

  @doc false
  def ssh_agent_available? do
    case System.get_env("SSH_AUTH_SOCK") do
      sock when is_binary(sock) and sock != "" -> File.exists?(sock)
      _ -> false
    end
  end
end
