defmodule Hotcode.Handoff do
  @moduledoc """
  Moves a live `gen_*` process's state and sockets into the `Hotcode.Holder`, and
  later into its replacement. Works on ANY GenServer/gen_statem: it needs no
  callbacks, because it reads and writes state through `:sys` and moves sockets
  from inside the owner process (only the owner may give a socket away).

  ## What can be handed off

    * the process state, any term
    * sockets the process owns: TCP connections (`:gen_tcp`) and UDP sockets, bound or connected
      (`:gen_udp`), on the default or the `:socket` inet backend. A UDP server on a fixed port
      opens it with `Hotcode.UDP.open/2`, so that its replacement can

  ## What cannot, and is refused (`unsafe/2`)

  State that points at things which die with the old process, or that the new one
  would not recognise:

    * pids **linked** to the old process (helpers that exit with it)
    * listening TCP sockets, other ports (files, external programs, SCTP) and sockets of the
      `:socket` module
    * TLS and DTLS sockets (`:ssl`) and QUIC or HTTP/3 connections (`:quic`): these are
      processes that close the connection when their owner goes. Upgrade their owner in place

  The check is a safety net, not a proof: a state can still reference an ETS table
  or a monitor owned by the old process, and a connection of a NIF (msquic through `:quicer`)
  is an opaque reference nobody can recognise. Handoff is opt-in for that reason (see
  `Hotcode.Swap`).
  """

  alias Hotcode.Handoff.Socket
  alias Hotcode.{Holder, StructMigrator}

  @doc "Why this process should NOT be handed off. `[]` means nothing found."
  def unsafe(pid, state) do
    links = pid |> Process.info(:links) |> elem(1) |> Enum.filter(&is_pid/1) |> MapSet.new()
    ports = Socket.ports(pid)
    owned = Socket.owned(pid, state)
    found = Socket.mentioned(state)

    reasons = [
      linked_pids: Enum.filter(found.pids, &MapSet.member?(links, &1)),
      foreign_ports:
        Enum.reject(found.ports, &(&1 in ports)) ++ Enum.reject(found.backend, &(&1 in owned)),
      unsupported_ports: ports -- owned,
      # A listening socket is never handed off: the replacement's own init must bind the
      # port, and giving it the old state would leave it holding a closed listener.
      listening_sockets: Enum.filter(owned, &Socket.listening?/1),
      # sockets of the `:socket` module itself may have a read in progress that belongs to the
      # old process, which the new one would never hear of
      socket_backend_sockets: length(found.raw),
      # these are processes that close the connection when their owner goes
      tls_sockets: length(found.tls),
      quic_connections: quic_connections(pid, found.pids)
    ]

    for {reason, what} <- reasons,
        what not in [[], 0],
        do: {reason, if(is_list(what), do: Enum.uniq(what), else: what)}
  end

  # The pure Erlang QUIC and HTTP/3 library (`:quic`): a connection is a process that monitors
  # its owner, and stops with it.
  defp quic_connections(owner, pids) do
    watching =
      case Process.info(owner, :monitored_by) do
        {:monitored_by, list} -> list
        nil -> []
      end

    for pid <- pids, pid in watching, node(pid) == node(), quic?(pid), do: pid
  end

  defp quic?(pid) do
    case :proc_lib.translate_initial_call(pid) do
      {mod, _, _} -> mod in [:quic_connection, :quic_h3_connection]
      _ -> false
    end
  end

  @doc """
  Runs inside `pid` (through `:sys.replace_state`): hands every owned inet socket to
  the holder and deposits the state under `key`. The process should be suspended.
  """
  def extract(pid, key, ttl \\ 30_000) do
    holder = Process.whereis(Holder)

    :sys.replace_state(
      pid,
      fn state ->
        sockets =
          for socket <- Socket.owned(self(), state) do
            {:ok, [active: active]} = :inet.getopts(socket, [:active])
            :ok = :inet.setopts(socket, active: false)
            # before the transfer: nothing can arrive any more, so the order is kept
            Socket.flush(socket, &send(holder, &1))
            :ok = Socket.transfer(socket, holder)
            {socket, active}
          end

        :ok = Holder.deposit(key, state, sockets, ttl)
        state
      end,
      10_000
    )

    :ok
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  Installs the held state into `pid` (a fresh process), migrating changed structs
  on the way, then gives it the sockets. `targets` is for `Hotcode.StructMigrator`.
  """
  def restore(pid, key, targets \\ %{}) do
    with {:ok, held} <- Holder.state(key) |> ok_or(:no_such_handoff) do
      :sys.replace_state(
        pid,
        fn fresh ->
          restored = StructMigrator.migrate(held, targets)
          close_orphans(fresh, restored)
          restored
        end,
        10_000
      )

      Holder.attach(key, pid)
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp ok_or({:ok, _} = ok, _), do: ok
  defp ok_or(_, reason), do: {:error, reason}

  # Runs inside the new process. A socket its init/1 opened is named only in the state that is
  # being replaced. Left open, a UDP socket on a shared port (`reuseport`) would take a share of the
  # datagrams and answer none, and a client's second TCP connection would stay open unused. A TCP
  # listener is left alone: the old state never has one (see `unsafe/2`), so the new code added it.
  defp close_orphans(fresh, restored) do
    opened = Socket.mentioned(fresh)
    kept = Socket.mentioned(restored)

    for socket <- Socket.owned(self(), fresh),
        not Socket.listening?(socket),
        socket in opened.ports or socket in opened.backend,
        socket not in kept.ports and socket not in kept.backend do
      Socket.close(socket)
      Socket.flush(socket, fn _ -> :ok end)
    end
  end

  def owned_ports(pid), do: Socket.ports(pid)
end
