defmodule Strata.TaskRunner do
  @moduledoc """
  Supervised async task helpers backed by `Strata.TaskSupervisor`.
  Falls back to `Task.start/1` when the supervisor is not running (e.g., isolated unit tests).
  """

  @doc """
  Starts an unsupervised-crash-isolated task under `Strata.TaskSupervisor`.
  """
  @spec start((-> term())) :: {:ok, pid()} | {:error, term()}
  def start(fun) when is_function(fun, 0) do
    if Process.whereis(Strata.TaskSupervisor) do
      Task.Supervisor.start_child(Strata.TaskSupervisor, fun)
    else
      Task.start(fun)
    end
  end

  @doc """
  Fans out `fun` across `enumerable` concurrently under `Strata.TaskSupervisor`.
  """
  @spec async_stream(Enumerable.t(), (term() -> term()), keyword()) :: Enumerable.t()
  def async_stream(enumerable, fun, opts \\ []) when is_function(fun, 1) do
    stream_opts =
      Keyword.merge([max_concurrency: 6, timeout: 15_000, on_timeout: :kill_task], opts)

    if Process.whereis(Strata.TaskSupervisor) do
      Task.Supervisor.async_stream_nolink(Strata.TaskSupervisor, enumerable, fun, stream_opts)
    else
      Task.async_stream(enumerable, fun, stream_opts)
    end
  end
end
