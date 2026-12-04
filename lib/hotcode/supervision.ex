defmodule Hotcode.Supervision do
  @moduledoc """
  Applies a supervisor's changed child list WITHOUT restarting the supervisor or the
  node. `:sys.change_code` on a supervisor refreshes its child specs from the new
  `init/1`, but starts and stops nothing. This does the rest:

    * **added** child: started
    * **removed** child: terminated and deleted
    * **changed** spec: restarted so the new spec takes effect. State is lost
      unless the child is listed in `config :hotcode, retain_state: [child_id]`,
      in which case it is swapped through the `Hotcode.Holder` (state and sockets
      kept; see `Hotcode.Swap`)

  Controlled by `config :hotcode, supervision: :auto | :report` (default `:auto`).
  With `:report` nothing is started or stopped and the plan is only reported.

  Removal needs the supervisor's init arguments, which are read from its state
  (`module` and `args` are its last two fields). If that layout is not what we
  expect, removals are skipped and reported instead of guessed.
  """

  require Logger
  alias Hotcode.Swap

  @keys [:start, :restart, :shutdown, :type, :modules]

  @doc "`%{id => normalized spec}` of the static children, taken BEFORE the code change."
  def snapshot(sup) do
    for {id, _pid, _type, _mods} <- :supervisor.which_children(sup),
        id != :undefined,
        into: %{} do
      {id, spec(sup, id)}
    end
  catch
    :exit, _ -> %{}
  end

  @doc "Brings the running children in line with the supervisor's current specs."
  def reconcile(sup, before, opts \\ []) do
    mode = Application.get_env(:hotcode, :supervision, :auto)
    retain = Application.get_env(:hotcode, :retain_state, [])

    children =
      for {id, pid, _, _} <- :supervisor.which_children(sup), id != :undefined, do: {id, pid}

    current = Map.new(children, fn {id, _} -> {id, spec(sup, id)} end)

    added = for {id, :undefined} <- children, not Map.has_key?(before, id), do: id
    changed = for {id, s} <- current, Map.has_key?(before, id), before[id] != s, do: id

    {removed, note} = removed(desired_ids(sup), children)
    plan = %{added: added, changed: changed, removed: removed}

    if mode == :report or empty?(plan) do
      Map.merge(plan, %{applied: false, errors: [], note: note})
    else
      errors = apply_plan(plan, sup, retain, opts)
      Map.merge(plan, %{applied: true, errors: errors, note: note})
    end
  end

  defp removed({:ok, ids}, children), do: {for({id, _} <- children, id not in ids, do: id), nil}
  defp removed(:unknown, _children), do: {[], :removal_skipped_unknown_init_args}

  defp empty?(%{added: [], changed: [], removed: []}), do: true
  defp empty?(_plan), do: false

  defp apply_plan(%{added: added, changed: changed, removed: removed}, sup, retain, opts) do
    Enum.flat_map(added, &step(:start, sup, &1)) ++
      Enum.flat_map(removed, &step(:remove, sup, &1)) ++
      Enum.flat_map(changed, &step({:change, &1 in retain, opts}, sup, &1))
  end

  defp step(:start, sup, id) do
    case Supervisor.restart_child(sup, id) do
      {:ok, _} -> []
      {:ok, _, _} -> []
      {:error, reason} -> [{id, :start, reason}]
    end
  end

  defp step(:remove, sup, id) do
    with :ok <- Supervisor.terminate_child(sup, id),
         :ok <- Supervisor.delete_child(sup, id) do
      []
    else
      {:error, reason} -> [{id, :remove, reason}]
    end
  end

  defp step({:change, true, opts}, sup, id) do
    case Swap.child(sup, id, opts) do
      {:ok, _} ->
        []

      {:error, {:unsafe_state, _} = why} ->
        Logger.warning(
          "hotcode: #{inspect(id)} cannot keep its state (#{inspect(why)}); restarting it fresh"
        )

        step({:change, false, opts}, sup, id) ++ [{id, :state_lost, why}]

      {:error, reason} ->
        [{id, :swap, reason}]
    end
  end

  defp step({:change, false, _}, sup, id) do
    with :ok <- Supervisor.terminate_child(sup, id),
         {:ok, _} <- ok(Supervisor.restart_child(sup, id)) do
      []
    else
      {:error, reason} -> [{id, :restart, reason}]
    end
  end

  defp ok({:ok, pid, _}), do: {:ok, pid}
  defp ok(other), do: other

  defp spec(sup, id) do
    case :supervisor.get_childspec(sup, id) do
      {:ok, spec} when is_map(spec) -> Map.take(spec, @keys)
      _ -> nil
    end
  end

  # The supervisor state is a record whose last two fields are the callback module
  # and its init argument; call init again to learn the ids it wants now.
  defp desired_ids(sup) do
    state = :sys.get_state(sup)

    with true <- is_tuple(state) and elem(state, 0) == :state and tuple_size(state) > 3,
         mod = elem(state, tuple_size(state) - 2),
         args = elem(state, tuple_size(state) - 1),
         true <- is_atom(mod) and function_exported?(mod, :init, 1),
         {:ok, {_flags, specs}} <- isolated(fn -> mod.init(args) end) do
      {:ok, Enum.map(specs, &spec_id/1)}
    else
      _ -> :unknown
    end
  catch
    _, _ -> :unknown
  end

  # `init/1` is the application's code and may have side effects (ETS tables, ...):
  # run it in a throwaway process so they are not owned by the loader, and so that a
  # crash or a hang cannot take it down.
  defp isolated(fun, timeout \\ 5_000) do
    parent = self()
    ref = make_ref()
    {pid, mon} = spawn_monitor(fn -> send(parent, {ref, fun.()}) end)

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^pid, _} ->
        :error
    after
      timeout ->
        Process.exit(pid, :kill)
        :error
    end
  end

  defp spec_id(%{id: id}), do: id
  defp spec_id({id, _, _, _, _, _}), do: id
end
