defmodule Demo.Tables do
  @moduledoc """
  Owns this node's ETS tables. An ETS table lives as long as the process that created it, and a
  hot upgrade replaces code, not processes: this owner, its tables and every row in them carry
  on through every deploy and rollback. The dashboard shows the owner pid, when the tables were
  created and how many writes they took, all unchanged by a deploy.

    * `:demo_readings`: the latest reading of every client on this node, written by its channel
    * `:demo_links`: one row per peer node, written by `Demo.Mesh`
    * `:demo_edge`: one row per HTTP/1.1, HTTP/2 and HTTP/3 connection and UDP device, written by
      `DemoWeb.Hit`, `Demo.H3` and `Demo.Udp`
    * `:demo_stats`: counters (`update_counter`, no process in the way)
  """
  use GenServer

  @readings :demo_readings
  @links :demo_links
  @edge :demo_edge
  @edge_stale_ms 5_000
  @stats :demo_stats

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    opts = [:named_table, :public, read_concurrency: true, write_concurrency: true]
    :ets.new(@readings, [:set | opts])
    :ets.new(@links, [:set | opts])
    :ets.new(@edge, [:set | opts])
    :ets.new(@stats, [:set | opts])
    :ets.insert(@stats, {:created_at, System.system_time(:millisecond)})
    {:ok, nil}
  end

  @doc "Called by the channel for every reading: one row per client, overwritten in place."
  def reading(id, n, value) do
    :ets.insert(@readings, {id, n, value, Demo.version(), System.system_time(:millisecond)})
    :ets.update_counter(@stats, :writes, 1, {:writes, 0})
  end

  @doc "Drops a client's row when its channel goes away."
  def forget(id), do: :ets.delete(@readings, id)

  @doc """
  Called for every request of an HTTP client (`protocol`: `:h1`, `:h2` or `:h3`); returns how
  many this connection has made. It starts again at one on a new connection, which is how the client knows that the server saw the same one.
  """
  def hit(protocol, id, conn, client) do
    n =
      case :ets.lookup(@edge, {protocol, id}) do
        [{_, %{conn: ^conn, n: n}}] -> n + 1
        _ -> 1
      end

    edge({protocol, id}, %{
      conn: conn,
      n: n,
      drops: int(client["x-drops"]),
      errors: int(client["x-errors"])
    })

    n
  end

  @doc "Called for every datagram. `server`: the process that owns the socket, and since when it is open."
  def udp(id, n, device, server) do
    :ets.insert(@stats, {:udp, server})

    edge({:udp, id}, %{
      n: n,
      drops: int(device["drops"]),
      errors: int(device["errors"]),
      lost: int(device["lost"])
    })
  end

  defp edge(key, row) do
    now = System.system_time(:millisecond)
    row = Map.merge(row, %{v: Demo.version(), accent: Demo.accent(), at: now})
    :ets.insert(@edge, {key, row})
    :ets.update_counter(@stats, :writes, 1, {:writes, 0})
  end

  defp int(n) when is_integer(n), do: n
  defp int(text) when is_binary(text), do: String.to_integer(text)
  defp int(_), do: 0

  @doc "The HTTP connections and UDP devices heard from lately, for the dashboard."
  def edge do
    now = System.system_time(:millisecond)

    {live, gone} =
      Enum.split_with(:ets.tab2list(@edge), fn {_, row} -> now - row.at < @edge_stale_ms end)

    for {key, _} <- gone, do: :ets.delete(@edge, key)

    rows = fn proto ->
      for {{^proto, id}, row} <- Enum.sort(live), do: Map.put(row, :id, id)
    end

    {owner, opened_at} =
      case :ets.lookup(@stats, :udp) do
        [{_, server}] -> server
        [] -> {nil, nil}
      end

    %{
      h1: rows.(:h1),
      h2: rows.(:h2),
      h3: rows.(:h3),
      udp: rows.(:udp),
      udp_owner: owner,
      udp_opened_at: opened_at
    }
  end

  @doc "What the dashboard shows about this node's tables."
  def info do
    %{
      owner: inspect(Process.whereis(__MODULE__)),
      created_at: lookup(:created_at),
      writes: lookup(:writes) + lookup(:mesh_writes),
      tables:
        for t <- [@readings, @links, @edge, @stats] do
          %{name: t, size: :ets.info(t, :size), kb: div(:ets.info(t, :memory) * 8, 1024)}
        end
    }
  end

  @doc """
  Resets the demo's counters on every node, without restarting or disconnecting anything:
  a new reset epoch (each client zeroes its own errors and reconnects when a reply carries
  it), the mesh's lost pings, and the health check's baseline. The tables, their owner and
  their write counts are untouched: they are what a deploy must keep.
  """
  def reset_cluster do
    epoch = System.system_time(:millisecond)

    {results, bad} =
      :rpc.multicall([node() | Node.list()], __MODULE__, :reset_local, [epoch], 10_000)

    %{reset: length(results), unreachable: bad}
  end

  def reset_local(epoch) do
    :ets.insert(@stats, {:epoch, epoch})

    for {peer, _, _, _, _, _, _, _, _} <- :ets.tab2list(@links),
        do: :ets.update_element(@links, peer, [{4, 0}, {9, 0}])

    Demo.Health.mark()
    node()
  end

  @doc "The last reset's epoch (0: never reset), sent to clients with every reply."
  def epoch, do: lookup(:epoch)

  def links, do: :ets.tab2list(@links)
  def links_table, do: @links
  def stats_table, do: @stats

  defp lookup(key) do
    case :ets.lookup(@stats, key) do
      [{_, v}] -> v
      [] -> 0
    end
  end
end
