defmodule Strata.ConnectionSupervisor do
  @moduledoc """
  DynamicSupervisor managing persistent database ConnectionWorker processes,
  indexed via Strata.ConnectionRegistry (mirroring Caudata.ServerSupervisor).
  """
  use DynamicSupervisor
  require Logger

  alias Strata.ConnectionProfile
  alias Strata.ConnectionWorker

  def start_link(init_arg \\ []) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @type channel :: :query | :control | :tunnel

  @doc """
  Starts a supervised ConnectionWorker for `profile` and optional `channel` (`:query` | `:control`).
  """
  @spec start_worker(ConnectionProfile.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_worker(%ConnectionProfile{} = profile, opts \\ []) do
    channel = Keyword.get(opts, :channel, :query)
    opts = Keyword.put_new(opts, :name, via_tuple(profile.id, channel))
    spec = {ConnectionWorker, {profile, opts}}

    res =
      try do
        DynamicSupervisor.start_child(__MODULE__, spec)
      catch
        :exit, reason -> {:error, reason}
      end

    case res do
      {:ok, pid} ->
        {:ok, pid}

      {:ok, pid, _info} ->
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, reason} ->
        Logger.error(
          "Failed to start ConnectionWorker (#{channel}) for #{profile.id}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  @doc """
  Returns an existing ConnectionWorker pid for `{profile.id, channel}`, or starts a new one.
  """
  @spec get_or_start_worker(ConnectionProfile.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def get_or_start_worker(%ConnectionProfile{} = profile, opts \\ []) do
    channel = Keyword.get(opts, :channel, :query)

    case lookup_worker(profile.id, channel) do
      {:ok, pid} ->
        if Process.alive?(pid) do
          {:ok, pid}
        else
          start_worker(profile, opts)
        end

      {:error, :not_found} ->
        start_worker(profile, opts)
    end
  end

  @doc """
  Returns an existing supervised shared `SSHTunnel` `{:ok, local_port, tunnel_pid}`
  for `profile_id`, or starts one under `Strata.TunnelSupervisor` (separate from
  `ConnectionSupervisor` so workers can safely open tunnels during `init/1` without
  deadlocking) so `:query`, `:control`, and `Watch` share a single SSH handshake.
  """
  @spec get_or_start_tunnel(String.t(), Strata.SSHProfile.t(), String.t(), pos_integer()) ::
          {:ok, pos_integer(), pid()} | {:error, term()}
  def get_or_start_tunnel(
        profile_id,
        %Strata.SSHProfile{} = ssh_profile,
        target_host,
        target_port
      )
      when is_binary(profile_id) do
    case lookup_worker(profile_id, :tunnel) do
      {:ok, pid} ->
        case Strata.SSHTunnel.get_port(pid) do
          {:ok, port} ->
            Strata.DataStore.put_tunnel_endpoint(profile_id, "127.0.0.1", port, pid)
            {:ok, port, pid}

          {:error, _} ->
            start_shared_tunnel(profile_id, ssh_profile, target_host, target_port)
        end

      {:error, :not_found} ->
        start_shared_tunnel(profile_id, ssh_profile, target_host, target_port)
    end
  end

  defp start_shared_tunnel(profile_id, ssh_profile, target_host, target_port) do
    spec = {
      Strata.SSHTunnel,
      [
        ssh_profile: ssh_profile,
        target_host: target_host,
        target_port: target_port,
        name: via_tuple(profile_id, :tunnel)
      ]
    }

    res =
      try do
        DynamicSupervisor.start_child(Strata.TunnelSupervisor, spec)
      catch
        :exit, reason -> {:error, reason}
      end

    pid_res =
      case res do
        {:ok, pid} -> {:ok, pid}
        {:ok, pid, _info} -> {:ok, pid}
        {:error, {:already_started, pid}} -> {:ok, pid}
        {:error, reason} -> {:error, reason}
      end

    with {:ok, pid} <- pid_res,
         {:ok, port} <- Strata.SSHTunnel.get_port(pid) do
      Strata.DataStore.put_tunnel_endpoint(profile_id, "127.0.0.1", port, pid)
      {:ok, port, pid}
    else
      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Stops the ConnectionWorker process(es) (`:query`, `:control`) and shared `:tunnel`
  for the given profile ID.
  """
  @spec stop_worker(String.t()) :: :ok | {:error, :not_found}
  def stop_worker(profile_id) when is_binary(profile_id) do
    control_res = stop_channel_worker(profile_id, :control)
    query_res = stop_channel_worker(profile_id, :query)
    tunnel_res = stop_channel_worker(profile_id, :tunnel)
    Strata.DataStore.delete_tunnel_endpoint(profile_id)
    Strata.DataStore.delete_backend_pid(profile_id)

    if query_res == :ok or control_res == :ok or tunnel_res == :ok do
      :ok
    else
      {:error, :not_found}
    end
  end

  defp stop_channel_worker(profile_id, channel) do
    sup = if channel == :tunnel, do: Strata.TunnelSupervisor, else: __MODULE__

    case lookup_worker(profile_id, channel) do
      {:ok, pid} ->
        _ = terminate_child(sup, channel, pid)
        :ok

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  defp terminate_child(sup, :tunnel, pid) do
    if Process.whereis(sup) do
      DynamicSupervisor.terminate_child(sup, pid)
    else
      Strata.SSHTunnel.stop(pid)
    end
  end

  defp terminate_child(sup, _channel, pid) do
    DynamicSupervisor.terminate_child(sup, pid)
  end

  @doc """
  Looks up the active ConnectionWorker pid by profile ID and `channel` (default `:query`).
  """
  @spec lookup_worker(String.t(), channel()) :: {:ok, pid()} | {:error, :not_found}
  def lookup_worker(profile_id, channel \\ :query) when is_binary(profile_id) do
    key = registry_key(profile_id, channel)

    if Process.whereis(Strata.ConnectionRegistry) do
      case Registry.lookup(Strata.ConnectionRegistry, key) do
        [{pid, _value}] ->
          if Process.alive?(pid), do: {:ok, pid}, else: {:error, :not_found}

        [] ->
          {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  @doc """
  Returns `{:via, Registry, ...}` tuple for naming a ConnectionWorker channel.
  """
  def via_tuple(profile_id, channel \\ :query) when is_binary(profile_id) do
    {:via, Registry, {Strata.ConnectionRegistry, registry_key(profile_id, channel)}}
  end

  defp registry_key(profile_id, :query), do: profile_id
  defp registry_key(profile_id, channel), do: {profile_id, channel}

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end
end
