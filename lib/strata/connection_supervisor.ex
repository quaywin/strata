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

  @type channel :: :query | :control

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
  Stops the ConnectionWorker process(es) (`:query` and `:control`) for the given profile ID.
  """
  @spec stop_worker(String.t()) :: :ok | {:error, :not_found}
  def stop_worker(profile_id) when is_binary(profile_id) do
    control_res = stop_channel_worker(profile_id, :control)
    query_res = stop_channel_worker(profile_id, :query)

    if query_res == :ok or control_res == :ok do
      :ok
    else
      {:error, :not_found}
    end
  end

  defp stop_channel_worker(profile_id, channel) do
    case lookup_worker(profile_id, channel) do
      {:ok, pid} ->
        _ = DynamicSupervisor.terminate_child(__MODULE__, pid)
        :ok

      {:error, :not_found} ->
        {:error, :not_found}
    end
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
