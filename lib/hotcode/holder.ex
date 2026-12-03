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

  @default_ttl 30_000
  @data_tags [:tcp, :tcp_closed, :tcp_error, :tcp_passive, :udp, :udp_passive]

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc false
  def deposit(key, state, sockets, ttl \\ @default_ttl),
    do: GenServer.call(__MODULE__, {:deposit, key, state, sockets, ttl})

  @doc "The stored state, without releasing the sockets."
  def state(key), do: GenServer.call(__MODULE__, {:state, key})

  @doc "The sockets held under `key` (ports), without releasing them. `[]` for an unknown key."
  def sockets(key), do: GenServer.call(__MODULE__, {:sockets, key})

  @doc "Gives the sockets to `pid`, replays buffered messages, restores their `active` mode, forgets the entry."
  def attach(key, pid), do: GenServer.call(__MODULE__, {:attach, key, pid})

  @doc "Re-arms an entry's expiry: it now lives `ttl` ms from this call."
  def touch(key, ttl), do: GenServer.call(__MODULE__, {:touch, key, ttl})

  @doc false
  def remaining(key), do: GenServer.call(__MODULE__, {:remaining, key})

  @doc "Forgets an entry and closes its sockets."
  def drop(key), do: GenServer.call(__MODULE__, {:drop, key})

  def keys, do: GenServer.call(__MODULE__, :keys)

  @impl true
  def init(:ok), do: {:ok, %{entries: %{}, inbox: %{}}}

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
        {:reply, result, %{st | entries: entries, inbox: inbox}}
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
        close(entry.sockets)
        {:reply, :ok, %{st | entries: entries, inbox: forget(st.inbox, entry.sockets)}}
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

        close(entry.sockets)
        {:noreply, %{st | entries: entries, inbox: forget(st.inbox, entry.sockets)}}
    end
  end

  # Data that reaches a held socket (messages forwarded by controlling_process, or
  # arriving in the gap before the entry is deposited) is buffered per socket.
  def handle_info(msg, st)
      when is_tuple(msg) and tuple_size(msg) >= 2 and elem(msg, 0) in @data_tags do
    port = elem(msg, 1)
    {:noreply, update_in(st.inbox[port], &((&1 || []) ++ [msg]))}
  end

  def handle_info(_other, st), do: {:noreply, st}

  # buffered messages of sockets that are gone must not accumulate
  defp forget(inbox, sockets), do: Map.drop(inbox, Enum.map(sockets, &elem(&1, 0)))

  defp hand_over([], _pid, inbox), do: {:ok, inbox}

  defp hand_over([{port, active} | rest] = pending, pid, inbox) do
    case control(port, pid) do
      :ok ->
        {msgs, inbox} = Map.pop(inbox, port, [])
        Enum.each(msgs, &send(pid, &1))
        :inet.setopts(port, active: active)
        hand_over(rest, pid, inbox)

      {:error, reason} ->
        # the sockets not yet given away must not outlive the failed handoff
        close(pending)
        {{:error, {:socket, port, reason}}, forget(inbox, pending)}
    end
  end

  defp control(port, pid) do
    case Port.info(port, :name) do
      {:name, ~c"udp_inet"} -> :gen_udp.controlling_process(port, pid)
      _ -> :gen_tcp.controlling_process(port, pid)
    end
  end

  defp close(sockets), do: Enum.each(sockets, fn {port, _} -> catch_close(port) end)

  defp catch_close(port) do
    case Port.info(port, :name) do
      {:name, ~c"udp_inet"} -> :gen_udp.close(port)
      _ -> :gen_tcp.close(port)
    end
  catch
    _, _ -> :ok
  end
end
