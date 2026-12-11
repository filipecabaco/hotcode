defmodule Hotcode.Holder do
  @moduledoc """
  An intermediate state holder: a small, stable process that keeps a process's
  state and its open sockets while that process is replaced.

  Why it exists. In-place upgrade (`code_change/3`) cannot do everything: a child
  spec that changed, a process that must be started or stopped, a process whose
  `init/1` changed. Those need a *new* process. Restarting normally loses state
  and closes every socket the old process owned. With the holder:

      old process --extract--> Holder <--attach-- new process
         (state + sockets)    (keeps both)     (fresh init, then gets them)

  A socket survives because it is only ever *owned* by a live process: ownership
  moves old process -> holder -> new process, and the kernel buffer keeps
  collecting bytes in between. Messages that had already reached the old process's
  mailbox travel with the socket and are replayed to the new owner in order, so no
  byte is lost or reordered.

  This process never runs deployed code, so it is never itself replaced. Entries
  expire (default 30 s) and their sockets are then closed, so a failed handoff
  cannot leak connections forever.
  """

  use GenServer
  require Logger
  alias Hotcode.Handoff.Socket

  @default_ttl 30_000
  @data_tags Socket.tags()

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc false
  # Lends the caller the held UDP socket bound to `address` (what `:inet.sockname/1` says), see
  # `Hotcode.UDP.open/2`. It stays the holder's until the handoff completes.
  def claim(address), do: GenServer.call(__MODULE__, {:claim, address})

  @doc false
  def deposit(key, state, sockets, ttl \\ @default_ttl),
    do: GenServer.call(__MODULE__, {:deposit, key, state, sockets, ttl})

  @doc "The stored state, without releasing the sockets."
  def state(key), do: GenServer.call(__MODULE__, {:state, key})

  @doc "The sockets held under `key`, without releasing them. `[]` for an unknown key."
  def sockets(key), do: GenServer.call(__MODULE__, {:sockets, key})

  @doc "Gives the sockets to `pid`, replays buffered messages, restores their `active` mode, forgets the entry."
  def attach(key, pid), do: GenServer.call(__MODULE__, {:attach, key, pid})

  @doc "Re-arms an entry's expiry: it now lives `ttl` ms from this call."
  def touch(key, ttl), do: GenServer.call(__MODULE__, {:touch, key, ttl})

  @doc false
  def remaining(key), do: GenServer.call(__MODULE__, {:remaining, key})

  @doc "Forgets an entry and closes its sockets (one lent by `Hotcode.UDP.open/2` stays with its borrower)."
  def drop(key), do: GenServer.call(__MODULE__, {:drop, key})

  def keys, do: GenServer.call(__MODULE__, :keys)

  @impl true
  def init(:ok), do: {:ok, %{entries: %{}, inbox: %{}, loans: %{}}}

  @impl true
  def handle_call({:deposit, key, state, sockets, ttl}, _, st) do
    timer = Process.send_after(self(), {:expire, key}, ttl)
    entry = %{state: state, sockets: sockets, timer: timer}
    {:reply, :ok, put_in(st.entries[key], entry)}
  end

  def handle_call({:state, key}, _, st) do
    case st.entries do
      %{^key => %{state: state}} -> {:reply, {:ok, state}, st}
      _ -> {:reply, :error, st}
    end
  end

  def handle_call({:sockets, key}, _, st) do
    case st.entries do
      %{^key => %{sockets: sockets}} -> {:reply, Enum.map(sockets, &elem(&1, 0)), st}
      _ -> {:reply, [], st}
    end
  end

  def handle_call({:attach, key, pid}, _, st) do
    case Map.pop(st.entries, key) do
      {nil, _} ->
        {:reply, :error, st}

      {entry, entries} ->
        Process.cancel_timer(entry.timer)
        {result, inbox} = hand_over(entry.sockets, pid, st.inbox)
        loans = settle(st.loans, entry.sockets, pid)
        {:reply, result, %{st | entries: entries, inbox: inbox, loans: loans}}
    end
  end

  def handle_call({:remaining, key}, _, st) do
    case st.entries do
      %{^key => %{timer: t}} -> {:reply, Process.read_timer(t), st}
      _ -> {:reply, nil, st}
    end
  end

  def handle_call({:touch, key, ttl}, _, st) do
    case st.entries do
      %{^key => entry} ->
        Process.cancel_timer(entry.timer)
        timer = Process.send_after(self(), {:expire, key}, ttl)
        {:reply, :ok, put_in(st.entries[key], %{entry | timer: timer})}

      _ ->
        {:reply, :error, st}
    end
  end

  def handle_call({:drop, key}, _, st) do
    case Map.pop(st.entries, key) do
      {nil, _} ->
        {:reply, :ok, st}

      {entry, entries} ->
        Process.cancel_timer(entry.timer)
        {:reply, :ok, release(entry.sockets, %{st | entries: entries})}
    end
  end

  def handle_call({:claim, address}, {pid, _}, st) do
    case bound_to(address, st) do
      nil -> {:reply, :error, st}
      socket -> {:reply, {:ok, socket}, put_in(st.loans[socket], pid)}
    end
  end

  def handle_call(:keys, _, st), do: {:reply, Map.keys(st.entries), st}

  @impl true
  def handle_info({:expire, key}, st) do
    case Map.pop(st.entries, key) do
      {nil, _} ->
        {:noreply, st}

      {entry, entries} ->
        Logger.warning(
          "hotcode: handoff #{inspect(key)} expired, closing #{length(entry.sockets)} socket(s)"
        )

        {:noreply, release(entry.sockets, %{st | entries: entries})}
    end
  end

  # Data that reaches a held socket (messages forwarded by controlling_process, or
  # arriving in the gap before the entry is deposited) is buffered per socket, newest first.
  def handle_info(msg, st)
      when is_tuple(msg) and tuple_size(msg) >= 2 and elem(msg, 0) in @data_tags do
    port = elem(msg, 1)
    {:noreply, update_in(st.inbox[port], &[msg | &1 || []])}
  end

  def handle_info(_other, st), do: {:noreply, st}

  # buffered messages of sockets that are gone must not accumulate
  defp forget(inbox, sockets), do: Map.drop(inbox, Enum.map(sockets, &elem(&1, 0)))

  defp hand_over([], _pid, inbox), do: {:ok, inbox}

  defp hand_over([{socket, active} | rest] = pending, pid, inbox) do
    case Socket.transfer(socket, pid) do
      :ok ->
        {msgs, inbox} = Map.pop(inbox, socket, [])
        msgs |> Enum.reverse() |> Enum.each(&send(pid, &1))
        :inet.setopts(socket, active: active)
        hand_over(rest, pid, inbox)

      {:error, reason} ->
        # the sockets not yet given away must not outlive the failed handoff
        Enum.each(pending, fn {s, _} -> Socket.close(s) end)
        {{:error, {:socket, socket, reason}}, forget(inbox, pending)}
    end
  end

  # The handoff will not be completed. A process that was lent one of the sockets has it in its
  # state: it is given the socket for good. The others are closed.
  defp release(sockets, st) do
    Enum.reduce(sockets, st, fn {socket, _} = held, st ->
      case st.loans do
        %{^socket => pid} ->
          {_, inbox} = hand_over([held], pid, st.inbox)
          %{st | inbox: inbox, loans: Map.delete(st.loans, socket)}

        _ ->
          Socket.close(socket)
          %{st | inbox: forget(st.inbox, [held])}
      end
    end)
  end

  # `pid` has the sockets it is due, and any it was lent in their place is no longer in its state
  defp settle(loans, sockets, pid) do
    loans = Map.drop(loans, Enum.map(sockets, &elem(&1, 0)))
    for {socket, borrower} <- loans, borrower != pid, into: %{}, do: {socket, borrower}
  end

  # A socket bound to `address`. Several may be (a `reuseport` pool): one nobody has yet, so
  # that each replacement of the pool gets its own.
  defp bound_to(address, st) do
    all =
      for {_key, entry} <- st.entries,
          {socket, _} <- entry.sockets,
          Socket.udp?(socket),
          Socket.sockname(socket) == {:ok, address},
          do: socket

    Enum.find(all, List.first(all), &(not Map.has_key?(st.loans, &1)))
  end
end
