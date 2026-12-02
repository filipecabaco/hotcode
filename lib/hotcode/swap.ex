defmodule Hotcode.Swap do
  @moduledoc """
  Replaces one supervised child with a fresh process from the CURRENT code, carrying
  its state and sockets across through the `Hotcode.Holder`. This is the
  restart-free answer to changes `code_change/3` cannot express, such as a new
  `init/1` or a changed child spec.

      suspend old  ->  extract state + sockets  ->  terminate_child
        ->  restart_child (new code, fresh init)  ->  install state  ->  attach sockets

  The supervisor sees an ordinary terminate and restart, so restart intensity is
  not consumed and `:one_for_all`/`:rest_for_one` siblings are untouched.

  Only static children are swappable (`Supervisor.restart_child/2` needs the spec).
  `DynamicSupervisor` and `:temporary` children are not: they cannot be recreated
  from the outside, so they must be upgraded in place.

  Result: `{:ok, new_pid}` or `{:error, reason}`. On `{:error, {:unsafe_state, _}}`
  nothing was touched, and `terminate_child` has not run.
  """

  require Logger
  alias Hotcode.Handoff

  def child(sup, id, opts \\ []) do
    targets = Keyword.get(opts, :targets, %{})

    with {:ok, old} <- find(sup, id),
         :ok <- :sys.suspend(old, 5_000) |> then(fn _ -> :ok end),
         state = :sys.get_state(old),
         :ok <- safe?(old, state, opts) do
      key = {:swap, sup, id, System.unique_integer([:positive])}

      with :ok <- Handoff.extract(old, key),
           :ok <- Supervisor.terminate_child(sup, id),
           {:ok, new} <- start(sup, id) do
        finish(sup, id, new, key, targets)
      else
        {:error, reason} ->
          # extraction failed before anything was terminated: put the old one back to work
          safe_resume(old)
          Hotcode.Holder.drop(key)
          {:error, reason}
      end
    else
      {:error, _} = e ->
        e
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp finish(sup, id, new, key, targets) do
    :sys.suspend(new, 5_000)

    try do
      case Handoff.restore(new, key, targets) do
        :ok ->
          {:ok, new}

        {:error, reason} ->
          Logger.error(
            "hotcode: swap of #{inspect(id)} under #{inspect(sup)} could not restore state (#{inspect(reason)}); the new process runs with fresh state"
          )

          Hotcode.Holder.drop(key)
          {:error, {:restore_failed, reason}}
      end
    after
      safe_resume(new)
    end
  end

  defp find(sup, id) do
    case List.keyfind(:supervisor.which_children(sup), id, 0) do
      {^id, pid, :worker, _} when is_pid(pid) -> {:ok, pid}
      {^id, :undefined, _, _} -> {:error, :not_running}
      {^id, _, :supervisor, _} -> {:error, :is_a_supervisor}
      nil -> {:error, :no_such_child}
    end
  end

  defp start(sup, id) do
    case Supervisor.restart_child(sup, id) do
      {:ok, pid} -> {:ok, pid}
      {:ok, pid, _info} -> {:ok, pid}
      {:error, reason} -> {:error, {:restart_failed, reason}}
    end
  end

  defp safe?(pid, state, opts) do
    case if(Keyword.get(opts, :force, false), do: [], else: Handoff.unsafe(pid, state)) do
      [] ->
        :ok

      reasons ->
        safe_resume(pid)
        {:error, {:unsafe_state, reasons}}
    end
  end

  defp safe_resume(pid) do
    :sys.resume(pid)
  catch
    :exit, _ -> :ok
  end
end
