defmodule Demo.Mesh do
  @moduledoc """
  Constant traffic between every pair of nodes, over Erlang distribution.

  Twice a second this node pings the `Demo.Mesh` of every peer and times the answer. A ping
  with no answer after 2 s while the peer is still connected counts as lost: a deploy that
  stalled a node, dropped a connection or crashed this process would show up as red cells in
  the dashboard's matrix. The answer carries the release the peer runs, so during a rollout
  the matrix shows old and new code talking to each other.

  Per-peer counters live in ETS (`Demo.Tables`), so they survive this process too. Once a
  second the node's mesh and table figures go to every dashboard.
  """
  use GenServer

  @every 500
  @lost_after_us 2_000_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :net_kernel.monitor_nodes(true)
    schedule()
    {:ok, %{seq: 0, pending: %{}, last: {0, 0}}}
  end

  @impl true
  def handle_info(:tick, st) do
    now = mono()
    peers = Node.list()

    pending =
      Enum.reduce(peers, st.pending, fn peer, acc ->
        id = {peer, st.seq}
        # :noconnect: never block on a node that is going away
        :erlang.send({__MODULE__, peer}, {:ping, self(), id}, [:noconnect])
        bump(peer, 2)
        Map.put(acc, id, {peer, now})
      end)

    {lost, pending} =
      Map.split_with(pending, fn {_, {_, t0}} -> now - t0 > @lost_after_us end)

    # a peer that never answered is still booting (connected before its Mesh started)
    for {_, {peer, _}} <- lost, peer in peers, answered?(peer) do
      bump(peer, 4)
      :ets.update_element(Demo.Tables.links_table(), peer, {9, wall()})
    end

    st = %{st | seq: st.seq + 1, pending: pending}
    st = if rem(st.seq, 2) == 0, do: report(st), else: st
    schedule()
    {:noreply, st}
  end

  # a peer asks: answer with what this node runs
  def handle_info({:ping, from, id}, st) do
    :erlang.send(from, {:pong, id, node(), Demo.version(), Demo.accent()}, [:noconnect])
    :ets.update_counter(Demo.Tables.stats_table(), :served, 1, {:served, 0})
    {:noreply, st}
  end

  def handle_info({:pong, id, peer, version, accent}, st) do
    case Map.pop(st.pending, id) do
      {{^peer, t0}, pending} ->
        bump(peer, 3)

        :ets.update_element(Demo.Tables.links_table(), peer, [
          {5, mono() - t0},
          {6, version},
          {7, accent},
          {8, wall()}
        ])

        {:noreply, %{st | pending: pending}}

      # late (already counted as lost) or from a peer that left
      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:nodeup, _}, st), do: {:noreply, st}

  # a peer that leaves takes its row and its pending pings with it: leaving is not losing
  def handle_info({:nodedown, peer}, st) do
    :ets.delete(Demo.Tables.links_table(), peer)
    {:noreply, %{st | pending: Map.reject(st.pending, fn {_, {p, _}} -> p == peer end)}}
  end

  def handle_info(_, st), do: {:noreply, st}

  # row: {peer, sent, received, lost, rtt_us, version, accent, last_at, lost_at}
  defp bump(peer, pos) do
    :ets.update_counter(
      Demo.Tables.links_table(),
      peer,
      {pos, 1},
      {peer, 0, 0, 0, 0, nil, nil, 0, 0}
    )

    :ets.update_counter(Demo.Tables.stats_table(), :mesh_writes, 1, {:mesh_writes, 0})
  end

  defp report(st) do
    links =
      for {peer, sent, received, lost, rtt, version, accent, _, lost_at} <- Demo.Tables.links() do
        %{
          peer: peer,
          sent: sent,
          received: received,
          lost: lost,
          rtt_us: rtt,
          version: version,
          accent: accent,
          lost_at: lost_at
        }
      end

    served =
      case :ets.lookup(Demo.Tables.stats_table(), :served) do
        [{_, n}] -> n
        [] -> 0
      end

    received = links |> Enum.map(& &1.received) |> Enum.sum()
    {last_received, last_served} = st.last

    Phoenix.PubSub.broadcast(
      Demo.PubSub,
      "demo:fabric",
      {:fabric,
       %{
         node: node(),
         links: links,
         # messages this node handled in the last second: answers it got + pings it answered
         rate: max(received - last_received + served - last_served, 0),
         lost: links |> Enum.map(& &1.lost) |> Enum.sum(),
         # what this node's clients report: the dashboard's health banner turns it into a rate
         errors: Demo.Health.client_errors(),
         ets: Demo.Tables.info(),
         edge: Demo.Tables.edge(),
         at: System.system_time(:millisecond)
       }}
    )

    %{st | last: {received, served}}
  end

  defp answered?(peer), do: :ets.lookup_element(Demo.Tables.links_table(), peer, 3, 0) > 0

  defp schedule, do: Process.send_after(self(), :tick, @every)
  defp mono, do: System.monotonic_time(:microsecond)
  defp wall, do: System.system_time(:millisecond)
end
