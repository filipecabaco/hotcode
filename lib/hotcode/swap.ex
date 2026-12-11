defmodule Hotcode.Swap do
  @moduledoc """
  Replaces one supervised child with a fresh process from the CURRENT code, carrying
  its state and sockets across through the `Hotcode.Holder`. This is the
  restart-free answer to changes `code_change/3` cannot express, such as a new
  `init/1` or a changed child spec.

      suspend old  ->  extract state + sockets  ->  mark old as swapping
        ->  terminate_child (old terminate/2 runs)  ->  restart_child (new code, fresh init)
        ->  install state  ->  attach sockets  ->  re-send old mailbox

  The supervisor sees an ordinary terminate and restart, so restart intensity is
  not consumed and `:one_for_all`/`:rest_for_one` siblings are untouched.

  Only static children are swappable (`Supervisor.restart_child/2` needs the spec).
  `DynamicSupervisor` and `:temporary` children are not: they cannot be recreated
  from the outside, so they must be upgraded in place.

  ## `terminate/2` during a swap: check `swapping?/0`

  The old process is stopped with the supervisor's own `:shutdown`, so a worker that traps
  exits runs its `terminate/2` as usual. By then its sockets already belong to the holder, but
  any process that knows a port can close it (`:gen_tcp.close/1` does not check the owner), so
  a `terminate/2` that closes its socket closes the connection the new process was about to
  receive. `swapping?/0` is `true` inside the old process from the moment it is marked until it
  is gone: skip what was handed over, keep the rest of the cleanup.

      def terminate(_reason, state) do
        # the socket moved to the replacement: closing it would drop the client
        unless Hotcode.Swap.swapping?(), do: :gen_tcp.close(state.socket)
        flush_metrics(state)
      end

  The reason stays the supervisor's `:shutdown`: a custom reason such as
  `{:shutdown, :hotcode_swap}` would reach the supervisor as an unexpected exit, and it would
  restart a `:permanent` child by itself and count it against restart intensity.

  A `terminate/2` that ignores the signal and closes a handed-over socket is detected: the
  swap returns `{:error, {:closed_in_terminate, ports}}` and logs it, naming `swapping?/0`. The
  new process is then running with the fresh state its `init/1` built (the client connection
  is gone already; its old state would point at a closed socket).

  ## Messages during the swap

  Messages waiting in the old process's mailbox when it is terminated (casts, calls, timer
  ticks) are re-sent to the new one.

  A **call** waiting there is run by the new process, but its caller does not get the reply.
  `GenServer.call/3` (and `:gen_statem.call/3`) monitors the pid it sent the request to, which
  is the old process: that process exits with the supervisor's `:shutdown` before the new one
  exists, so the caller always exits with `{:shutdown, {GenServer, :call, _}}`, and the reply
  the new process sends later is dropped. The request has nevertheless been run. A caller that
  retries on that exit runs it twice, so retry only requests that are idempotent (a read, a
  write that sets rather than adds, a request carrying an id the server deduplicates).

  Not covered, for a *registered* process:

    * from the moment the old mailbox is read until the new process registers the name (which
      `GenServer.start_link/3` does before `init/1`), a `GenServer.cast/2` by name is dropped,
      `send/2` to the name raises `ArgumentError`, and `GenServer.call/3` exits (`:noproc`, or
      `:shutdown` when it reached the old process after its mailbox was read; such a call is
      not re-sent and not run). Typically sub-millisecond, plus the old `terminate/2`;
    * between that registration and the moment the swap suspends the new process, it can
      handle a message with the fresh state from its `init/1`, ahead of the re-sent ones.

  There is no buffer for that window, by design. The child's start function registers the
  name itself, so anything holding the name meanwhile (a proxy) would make that start fail
  with `{:already_started, proxy}` and would have to release it first, leaving the same gap.
  A forwarding proxy would also break `GenServer.call/3` (the caller monitors the proxy, which
  would have to outlive every forwarded call) and per-sender ordering (a forwarded message can
  be overtaken by one sent straight to the new pid). Callers of a process that may be swapped
  should tolerate the gap with a short bounded retry of idempotent requests (see the
  restart-free guide).

  ## UDP servers

  A UDP server on a fixed port opens it with `Hotcode.UDP.open/2`: the old socket is still bound
  while the new `init/1` runs. Without it that `init/1` fails with `:eaddrinuse`; the child is
  then started once more, with a new socket and a fresh state, and the result is
  `{:error, {:restarted_fresh, _}}`.

  Result: `{:ok, new_pid}` or `{:error, reason}`. On `{:error, {:unsafe_state, _}}`
  nothing was touched, and `terminate_child` has not run.
  """

  require Logger
  alias Hotcode.{Handoff, Holder}
  alias Hotcode.Handoff.Socket

  # Set in the old process's dictionary, so it dies with it: no table to clean up, no lookup,
  # and nothing a crashed swap can leave behind for another process.
  @signal :"$hotcode_swapping"

  @doc """
  `true` when the calling process is being stopped by `child/3` to be replaced (call it from
  `terminate/2`, or `terminate/3` of a `:gen_statem`). Its sockets have already been handed to
  the replacement: do not close them. `false` in any other process and on any other shutdown,
  including an in-place application restart (`Hotcode.AppSwap` kills the workers it hands over,
  so their `terminate/2` does not run, and the others stop normally).
  """
  @spec swapping?() :: boolean()
  def swapping?, do: Process.get(@signal, false) == true

  def child(sup, id, opts \\ []) do
    targets = Keyword.get(opts, :targets, %{})

    with {:ok, old} <- find(sup, id),
         :ok <- :sys.suspend(old, 5_000) |> then(fn _ -> :ok end),
         state = :sys.get_state(old),
         :ok <- safe?(old, state, opts) do
      key = {:swap, sup, id, System.unique_integer([:positive])}
      old |> Handoff.extract(key) |> extracted(sup, id, old, key, targets)
    else
      {:error, _} = e ->
        e
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp extracted(:ok, sup, id, old, key, targets), do: swap_out(sup, id, old, key, targets)

  defp extracted({:error, reason}, _sup, _id, old, key, _targets) do
    # extraction failed before anything was terminated: put the old one back to work
    safe_resume(old)
    Hotcode.Holder.drop(key)
    {:error, reason}
  end

  # Marks the old process (suspended, so this runs inside it) so its terminate/2 can tell.
  defp signal(pid, on?) do
    :sys.replace_state(
      pid,
      fn state ->
        if on?, do: Process.put(@signal, true), else: Process.delete(@signal)
        state
      end,
      5_000
    )

    :ok
  catch
    :exit, reason -> {:error, {:signal_failed, reason}}
  end

  defp terminate(sup, id, old) do
    case Supervisor.terminate_child(sup, id) do
      :ok ->
        :ok

      {:error, _} = e ->
        # still alive and about to be resumed: it is not being swapped any more
        signal(old, false)
        e
    end
  end

  # The old process has been emptied (state, sockets are in the holder) and is suspended.
  defp swap_out(sup, id, old, key, targets) do
    # casts and other messages waiting in the old mailbox are for the NEW process
    pending = pending_messages(old)

    with :ok <- signal(old, true),
         :ok <- terminate(sup, id, old),
         {:ok, new} <- start(sup, id) do
      finish(sup, id, new, key, targets, pending)
    else
      {:error, {:restart_failed, reason} = why} ->
        not_started(sup, id, key, pending, Socket.address_in_use?(reason), why)

      {:error, reason} ->
        give_back(Process.alive?(old), old, key, targets)
        {:error, reason}
    end
  end

  # The socket in the holder has the address the new init/1 wants to bind (a UDP server on a
  # fixed port). A server with a new socket and a fresh state is better than none.
  defp not_started(sup, id, key, pending, true = _address_in_use?, why) do
    Holder.drop(key)

    case start(sup, id) do
      {:ok, new} ->
        Logger.error(
          "hotcode: swap of #{inspect(id)} under #{inspect(sup)}: the new process could not bind an address " <>
            "the old one's socket still held, so it was started again with a fresh state and a new socket. " <>
            "Open it with Hotcode.UDP.open/2 to keep both."
        )

        Enum.each(pending, &send(new, &1))
        {:error, {:restarted_fresh, why}}

      error ->
        error
    end
  end

  # terminated, and the new one did not start: nothing can take the state any more
  defp not_started(_sup, _id, key, _pending, false = _address_in_use?, why) do
    Holder.drop(key)
    {:error, why}
  end

  # the old process is still there (it was not terminated, or was not restarted): it gets
  # back what was taken from it, instead of being resumed with sockets the holder closes
  defp give_back(true = _alive?, old, key, targets) do
    _ = signal(old, false)
    _ = Handoff.restore(old, key, targets)
    safe_resume(old)
  end

  # terminated, and the new one did not start: nothing can take the state any more
  defp give_back(false = _alive?, _old, key, _targets), do: Holder.drop(key)

  defp finish(sup, id, new, key, targets, pending) do
    :sys.suspend(new, 5_000)

    try do
      restore_unless_closed(sup, id, new, key, targets, pending)
    after
      safe_resume(new)
    end
  end

  defp restore_unless_closed(sup, id, new, key, targets, pending) do
    case closed_in_terminate(key) do
      [] -> restore(sup, id, new, key, targets, pending)
      closed -> closed_error(sup, id, key, closed)
    end
  end

  # Held sockets that are gone: closed while the old process terminated, by its terminate/2.
  defp closed_in_terminate(key),
    do: key |> Holder.sockets() |> Enum.reject(&Socket.open?/1)

  defp closed_error(sup, id, key, closed) do
    Logger.error(
      "hotcode: swap of #{inspect(id)} under #{inspect(sup)}: the old process's terminate/2 closed " <>
        "#{length(closed)} socket(s) that had been handed over to its replacement " <>
        "(#{inspect(closed)}); the client connection is lost and the new process runs with fresh state. " <>
        "Skip closing handed-over sockets when Hotcode.Swap.swapping?/0 is true."
    )

    Holder.drop(key)
    {:error, {:closed_in_terminate, closed}}
  end

  defp restore(sup, id, new, key, targets, pending) do
    case Handoff.restore(new, key, targets) do
      :ok ->
        # in the order they arrived; anything that reached the new process before it was
        # suspended (sent by name once it registered) is already ahead of them
        Enum.each(pending, &send(new, &1))
        {:ok, new}

      {:error, reason} ->
        Logger.error(
          "hotcode: swap of #{inspect(id)} under #{inspect(sup)} could not restore the sockets (#{inspect(reason)}); the state moved, the connections did not"
        )

        Holder.drop(key)
        {:error, {:restore_failed, reason}}
    end
  end

  # What the old process had not handled yet and the new one should: casts, calls, plain
  # messages such as timer ticks. A call is run, but its caller monitors the old process and has
  # exited by then, so the reply goes nowhere (see the moduledoc). Not socket data (the holder
  # keeps that), system messages, or the old process's own links and monitors.
  defp pending_messages(old) do
    case Process.info(old, :messages) do
      {:messages, messages} -> Enum.filter(messages, &replayable?/1)
      _ -> []
    end
  end

  defp replayable?({:system, _, _}), do: false
  defp replayable?({:EXIT, _, _}), do: false
  defp replayable?({:DOWN, _, _, _, _}), do: false
  defp replayable?({tag, _, _}) when tag in [:tcp, :udp, :ssl], do: false

  defp replayable?({tag, _}) when tag in [:tcp_closed, :tcp_error, :ssl_closed, :ssl_error],
    do: false

  defp replayable?({tag, _, _, _, _}) when tag in [:udp], do: false
  defp replayable?(_), do: true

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
    case unsafe_reasons(pid, state, Keyword.get(opts, :force, false)) do
      [] ->
        :ok

      reasons ->
        safe_resume(pid)
        {:error, {:unsafe_state, reasons}}
    end
  end

  defp unsafe_reasons(pid, state, force) when force in [nil, false],
    do: Handoff.unsafe(pid, state)

  defp unsafe_reasons(_pid, _state, _force), do: []

  defp safe_resume(pid) do
    :sys.resume(pid)
  catch
    :exit, _ -> :ok
  end
end
