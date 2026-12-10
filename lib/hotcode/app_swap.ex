defmodule Hotcode.AppSwap do
  @moduledoc """
  Restarts ONE application inside the running VM (never the node) while keeping its
  workers' state and open sockets. It is the restart-free answer to the three things
  hot loading cannot do in place:

    * an `Application.start/2` that changed (it only runs when the app starts)
    * a module with `@on_load`
    * a module with a NIF

  All three need every process that uses the old code gone before the new code
  loads. So the application is stopped, the code is swapped, and it is started again.
  The sequence:
      stash:    for every static worker in the app's tree, hand state and sockets
                to the Hotcode.Holder (keyed by the worker's path in the tree)
      stop:     Application.stop(app); the tree dies, the held sockets do not
      (code is replaced)
      start:    Application.ensure_all_started(app), running the NEW start/2
      restore:  each worker found at the same path gets its state (migrated) and
                sockets back

  Connections therefore survive for workers that are statically supervised and whose
  state is safe to move (`Hotcode.Handoff.unsafe/2`). A worker that owns a LISTENING
  socket is deliberately not handed off: the new `start/2` must bind that port itself,
  and replacing the fresh worker's state with the old one would leave it holding a
  closed listener.

  Stashed workers are killed (their supervisors are frozen first so nothing restarts
  them) before the application stops. Otherwise a worker that traps exits would run its
  `terminate/2` and could close the very socket that was just handed away. So the
  `terminate/2` of a stashed worker does not run at all, and `Hotcode.Swap.swapping?/0` is never
  `true` here: the workers that were not stashed stop normally and close what they own. Dynamic children
  (`DynamicSupervisor`) cannot be recreated from outside: their state and sockets are
  stashed too and offered to `c:Hotcode.Hook.after_app_restart/1`, which can start
  replacements and `Hotcode.Handoff.restore/3` into them. Anything unclaimed expires
  (30 s) and its sockets are closed.

  ## Who decides

  Restarting an application interrupts it, so it needs BOTH:

    * the signers: the signed statement lists the app in `restart_apps`
    * the node's operator: `config :hotcode, allow_app_restart: [:my_app]`

  Core apps, `:telemetry` and Hotcode itself are never restartable. Neither is an app another
  running application depends on, nor one that has or is an included application.
  """

  require Logger
  alias Hotcode.{Audit, Handoff, Holder, Hook}
  alias Hotcode.Handoff.Socket

  @never ~w(kernel stdlib elixir compiler crypto erts sasl public_key ssl inets asn1 logger mix iex hotcode telemetry)a
  # Entries are held for as long as the restart can plausibly take; the clock for
  # dynamic keys only starts once the application is back (`@claim_ttl`).
  @safety_ttl 300_000
  @claim_ttl 30_000

  @doc "May this app be restarted in place at all (operator config, not a core app)?"
  def permitted?(app),
    do: app not in @never and app in Application.get_env(:hotcode, :allow_app_restart, [])

  @doc "The running application that lists `module` among its modules."
  def owner(module) do
    Enum.find_value(Application.loaded_applications(), fn {app, _, _} ->
      if module in (Application.spec(app, :modules) || []), do: app
    end)
  end

  @doc "`:ok`, or why this app cannot be restarted right now."
  def check(app) do
    cond do
      not permitted?(app) ->
        {:error, :not_permitted}

      not List.keymember?(Application.started_applications(), app, 0) ->
        {:error, :not_running}

      (included = Application.spec(app, :included_applications) || []) != [] ->
        {:error, {:has_included_applications, included}}

      (deps = dependents(app)) != [] ->
        {:error, {:has_dependents, deps}}

      true ->
        :ok
    end
  end

  # running apps that need `app`, or that start it as an included application
  defp dependents(app) do
    for {other, _, _} <- Application.started_applications(),
        other != app,
        app in (Application.spec(other, :applications) || []) or
          app in (Application.spec(other, :included_applications) || []),
        do: other
  end

  @doc """
  Hands the app's workers to the holder and stops the app. Returns a stash to give to
  `start_and_restore/2`. If anything fails the app is left running.
  """
  def stash_and_stop(app) do
    with :ok <- check(app),
         {:ok, nodes} <- tree(app) do
      workers = for %{kind: k} = n <- nodes, k != :supervisor, do: n
      sups = for %{kind: :supervisor, pid: pid} <- nodes, do: pid

      stash =
        Enum.reduce(
          workers,
          %{app: app, type: app_type(app), kept: [], dynamic: [], lost: [], held: []},
          &stash_one(app, &1, &2)
        )

      # freeze the supervisors so killing a worker does not make them restart it
      Enum.each(sups, &suspend_quietly/1)
      Enum.each(stash.held, &Process.exit(&1, :kill))

      app |> Application.stop() |> app_stopped(sups, stash)
    end
  end

  defp app_stopped(:ok, _sups, stash), do: {:ok, stash}

  defp app_stopped(result, _sups, stash)
       when elem(result, 0) == :error and elem(elem(result, 1), 0) == :not_started,
       do: {:ok, stash}

  defp app_stopped({:error, reason}, sups, stash) do
    # still running: unfreeze, and give everything back to the processes that
    # the supervisors restarted in place of the killed workers
    Enum.each(sups, &resume/1)
    restore_in_place(stash)
    {:error, {:stop_failed, reason}}
  end

  @doc """
  Starts the app (its NEW `start/2`, with the restart type it had) and gives each
  stashed worker its state and sockets back. `targets` are `Hotcode.StructMigrator`
  targets for the state. Never raises.
  """
  def start_and_restore(stash, targets) do
    case ensure_started(stash) do
      {:ok, _} -> {:ok, restore(stash, targets)}
      {:error, reason} -> {:error, {:start_failed, reason}}
    end
  rescue
    e -> {:error, {:crashed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:crashed, {kind, reason}}}
  end

  @doc "Starts the app only (its NEW `start/2`, same restart type). State is restored separately."
  def start(stash) do
    case ensure_started(stash) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, {:start_failed, reason}}
    end
  rescue
    e -> {:error, {:crashed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:crashed, {kind, reason}}}
  end

  # A UDP server that does not use `Hotcode.UDP.open/2` cannot bind a port whose socket is in
  # the holder, so neither this version of the app nor the previous one would start. Those
  # sockets are given up (their workers are then reported as dropped) and the start retried.
  defp ensure_started(%{app: app, type: type} = stash) do
    case Application.ensure_all_started(app, type) do
      {:ok, _} = ok -> ok
      {:error, reason} = error -> retry_without_udp(Socket.address_in_use?(reason), stash, error)
    end
  end

  defp retry_without_udp(false = _address_in_use?, _stash, error), do: error

  defp retry_without_udp(true = _address_in_use?, stash, error) do
    case udp_keys(stash) do
      [] ->
        error

      keys ->
        Logger.error(
          "hotcode: #{stash.app} could not bind an address that a held UDP socket still has; " <>
            "giving up #{length(keys)} handed-over worker(s) and starting it again. " <>
            "Open the socket with Hotcode.UDP.open/2 to keep it."
        )

        Enum.each(keys, &Holder.drop/1)
        Application.ensure_all_started(stash.app, stash.type)
    end
  end

  defp udp_keys(stash) do
    keys = Enum.map(stash.kept, & &1.key) ++ stash.dynamic
    Enum.filter(keys, fn key -> key |> Holder.sockets() |> Enum.any?(&Socket.udp?/1) end)
  end

  @doc "Gives a started app's stashed workers their state and sockets back. Never raises."
  def restore_stash(stash, targets) do
    {:ok, restore(stash, targets)}
  rescue
    e -> {:error, {:crashed, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:crashed, {kind, reason}}}
  end

  # permanent | transient | temporary, so a release's permanent app stays permanent
  defp app_type(app) do
    case List.keyfind(:application.info()[:started] || [], app, 0) do
      {_, type} -> type
      nil -> :temporary
    end
  end

  # -- tree -----------------------------------------------------------------

  # [%{path:, pid:, kind: :supervisor | :static | {:dynamic, index}}]
  defp tree(app) do
    with master when is_pid(master) <- :application_controller.get_master(app),
         {top, _mod} when is_pid(top) <- :application_master.get_child(master) do
      {:ok, [%{path: [], pid: top, kind: :supervisor} | walk(top, [])]}
    else
      _ -> {:error, :no_supervision_tree}
    end
  end

  defp walk(sup, path) do
    children =
      try do
        :supervisor.which_children(sup)
      catch
        :exit, _ -> []
      end

    children
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{:undefined, pid, :supervisor, _}, i} when is_pid(pid) ->
        sub = path ++ [{:dynamic, i}]
        [%{path: sub, pid: pid, kind: :supervisor} | walk(pid, sub)]

      {{id, pid, :supervisor, _}, _} when is_pid(pid) ->
        sub = path ++ [id]
        [%{path: sub, pid: pid, kind: :supervisor} | walk(pid, sub)]

      {{:undefined, pid, :worker, _}, i} when is_pid(pid) ->
        [%{path: path, pid: pid, kind: {:dynamic, i}}]

      {{id, pid, :worker, _}, _} when is_pid(pid) ->
        [%{path: path ++ [id], pid: pid, kind: :static}]

      _ ->
        []
    end)
  end

  # -- stash ----------------------------------------------------------------

  defp stash_one(app, %{pid: pid, path: path, kind: kind}, stash) do
    key = {:app_swap, app, path, kind}

    with :ok <- suspend(pid),
         state = :sys.get_state(pid, 5_000),
         [] <- Handoff.unsafe(pid, state),
         :ok <- Handoff.extract(pid, key, @safety_ttl) do
      stashed(%{stash | held: [pid | stash.held]}, kind, path, key)
    else
      reasons ->
        resume(pid)
        %{stash | lost: [%{path: path, why: reasons} | stash.lost]}
    end
  catch
    :exit, reason -> %{stash | lost: [%{path: path, why: {:exit, reason}} | stash.lost]}
  end

  defp stashed(stash, :static, path, key),
    do: %{stash | kept: [%{path: path, key: key} | stash.kept]}

  defp stashed(stash, {:dynamic, _}, _path, key), do: %{stash | dynamic: [key | stash.dynamic]}

  # the app is still running: put held state back into the (restarted) workers
  defp restore_in_place(stash) do
    for %{path: path, key: key} <- stash.kept do
      with {:ok, nodes} <- tree(stash.app),
           %{pid: pid} <- Enum.find(nodes, &(&1.path == path and &1.kind == :static)) do
        suspend_quietly(pid)
        Handoff.restore(pid, key)
        resume(pid)
      else
        _ -> Holder.drop(key)
      end
    end

    for key <- stash.dynamic, do: Holder.drop(key)
    :ok
  end

  # -- restore --------------------------------------------------------------

  defp restore(stash, targets) do
    workers = static_workers(stash.app)

    {restored, dropped} =
      Enum.reduce(stash.kept, {[], []}, &restore_kept(&1, &2, workers, targets))

    # dynamic children: the application decides how to re-create them. The clock for
    # claiming them starts now, not when they were stashed.
    for key <- stash.dynamic, do: Holder.touch(key, @claim_ttl)

    if stash.dynamic != [],
      do: Hook.notify(:after_app_restart, %{app: stash.app, keys: stash.dynamic})

    # losing a held socket is not undoable here, but it must never be silent
    if dropped != [],
      do:
        Audit.record(:app_restore_degraded, %{app: stash.app, dropped: inspect(dropped, limit: 8)})

    %{
      app: stash.app,
      restored: Enum.reverse(restored),
      dropped: dropped,
      lost: stash.lost,
      dynamic_offered: length(stash.dynamic)
    }
  end

  # the static workers of the restarted tree, by their path
  defp static_workers(app) do
    case tree(app) do
      {:ok, nodes} -> Map.new(for %{path: p, pid: pid, kind: :static} <- nodes, do: {p, pid})
      _ -> %{}
    end
  end

  defp restore_kept(%{path: path, key: key}, {ok, bad}, workers, targets) do
    case workers do
      %{^path => pid} ->
        pid |> restore_one(key, targets) |> restored(path, ok, bad)

      _ ->
        Holder.drop(key)
        {ok, [%{path: path, why: :no_longer_in_tree} | bad]}
    end
  end

  defp restored(:ok, path, ok, bad), do: {[path | ok], bad}
  defp restored({:error, why}, path, ok, bad), do: {ok, [%{path: path, why: why} | bad]}

  defp restore_one(pid, key, targets) do
    :sys.suspend(pid, 15_000)

    try do
      pid |> Handoff.restore(key, targets) |> handoff_result()
    after
      resume(pid)
    end
  catch
    kind, reason ->
      Holder.drop(key)
      {:error, {kind, reason}}
  end

  defp handoff_result(:ok), do: :ok
  defp handoff_result({:error, reason}), do: {:error, reason}
  defp handoff_result(other), do: {:error, {:unexpected, other}}

  defp suspend(pid) do
    :sys.suspend(pid, 5_000)
    :ok
  end

  defp suspend_quietly(pid) do
    :sys.suspend(pid, 5_000)
  catch
    :exit, _ -> :ok
  end

  defp resume(pid) do
    :sys.resume(pid)
  catch
    :exit, _ -> :ok
  end
end
