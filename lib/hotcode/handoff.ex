defmodule Hotcode.Handoff do
  @moduledoc """
  Moves a live `gen_*` process's state and sockets into the `Hotcode.Holder`, and
  later into its replacement. Works on ANY GenServer/gen_statem: it needs no
  callbacks, because it reads and writes state through `:sys` and moves sockets
  from inside the owner process (only the owner may give a socket away).

  ## What can be handed off

    * the process state, any term
    * inet sockets the process owns (`:gen_tcp` / `:gen_udp`, listening or connected)

  ## What cannot, and is refused (`unsafe/2`)

  State that points at things which die with the old process, or that the new one
  would not recognise:

    * pids **linked** to the old process (helpers that exit with it)
    * other ports (files, external programs) and non-inet sockets (`:ssl` sockets
      are processes, not ports: keep those in place)

  The check is a safety net, not a proof: a state can still reference an ETS table
  or a monitor owned by the old process. Handoff is opt-in for that reason (see
  `Hotcode.Swap`).
  """

  alias Hotcode.{Holder, StructMigrator}

  @doc "Why this process should NOT be handed off. `[]` means nothing found."
  def unsafe(pid, state) do
    links = pid |> Process.info(:links) |> elem(1) |> Enum.filter(&is_pid/1) |> MapSet.new()
    owned = pid |> owned_ports() |> MapSet.new()
    {pids, ports} = collect(state)

    linked = pids |> Enum.filter(&MapSet.member?(links, &1)) |> Enum.uniq()
    foreign = ports |> Enum.reject(&MapSet.member?(owned, &1)) |> Enum.uniq()

    other =
      Enum.filter(
        owned,
        &(Port.info(&1, :name) not in [{:name, ~c"tcp_inet"}, {:name, ~c"udp_inet"}])
      )

    # A listening socket is never handed off: the replacement's own init must bind the
    # port, and giving it the old state would leave it holding a closed listener.
    listening = Enum.filter(owned, &listening?/1)

    # sockets of the `:socket` inet backend are not ports: they cannot be handed over
    # and would silently close with the old process
    backend = backend_sockets(state)

    if(linked == [], do: [], else: [{:linked_pids, linked}]) ++
      if(foreign == [], do: [], else: [{:foreign_ports, foreign}]) ++
      if(other == [], do: [], else: [{:unsupported_ports, other}]) ++
      if(listening == [], do: [], else: [{:listening_sockets, listening}]) ++
      if backend == 0, do: [], else: [{:socket_backend_sockets, backend}]
  end

  defp backend_sockets(term), do: count_backend(term, 0)

  defp count_backend({:"$inet", _mod, _}, n), do: n + 1
  defp count_backend({:"$socket", _}, n), do: n + 1
  defp count_backend(%{__struct__: _} = s, n), do: s |> Map.from_struct() |> count_backend(n)

  defp count_backend(map, n) when is_map(map),
    do: Enum.reduce(map, n, fn {k, v}, a -> count_backend(v, count_backend(k, a)) end)

  defp count_backend([h | t], n), do: count_backend(t, count_backend(h, n))

  defp count_backend(t, n) when is_tuple(t),
    do: t |> Tuple.to_list() |> Enum.reduce(n, &count_backend/2)

  defp count_backend(_, n), do: n

  defp listening?(port) do
    case :prim_inet.getstatus(port) do
      {:ok, status} -> :listen in status
      _ -> false
    end
  catch
    _, _ -> false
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
          for port <- owned_ports(self()),
              Port.info(port, :name) in [{:name, ~c"tcp_inet"}, {:name, ~c"udp_inet"}] do
            {:ok, [active: active]} = :inet.getopts(port, [:active])
            :ok = :inet.setopts(port, active: false)
            :ok = transfer(port, holder)
            {port, active}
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
      :sys.replace_state(pid, fn _fresh -> StructMigrator.migrate(held, targets) end, 10_000)
      Holder.attach(key, pid)
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp ok_or({:ok, _} = ok, _), do: ok
  defp ok_or(_, reason), do: {:error, reason}

  def owned_ports(pid),
    do: for(p <- Port.list(), Port.info(p, :connected) == {:connected, pid}, do: p)

  defp transfer(port, holder) do
    case Port.info(port, :name) do
      {:name, ~c"udp_inet"} -> :gen_udp.controlling_process(port, holder)
      _ -> :gen_tcp.controlling_process(port, holder)
    end
  end

  # pids and ports mentioned anywhere in a term
  defp collect(term), do: collect(term, {[], []})
  defp collect(pid, {p, o}) when is_pid(pid), do: {[pid | p], o}
  defp collect(port, {p, o}) when is_port(port), do: {p, [port | o]}
  defp collect(%{__struct__: _} = s, acc), do: s |> Map.from_struct() |> collect(acc)

  defp collect(map, acc) when is_map(map),
    do: Enum.reduce(map, acc, fn {k, v}, a -> collect(v, collect(k, a)) end)

  defp collect([h | t], acc), do: collect(t, collect(h, acc))
  defp collect(t, acc) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.reduce(acc, &collect/2)
  defp collect(_, acc), do: acc
end
