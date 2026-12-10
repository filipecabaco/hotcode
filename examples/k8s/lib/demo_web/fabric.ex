defmodule DemoWeb.Fabric do
  @moduledoc """
  The dashboard's view of `Demo.Mesh` (node-to-node traffic), `Demo.Tables` (ETS) and
  `Demo.Edge` (HTTP/1.1, HTTP/2, HTTP/3 and UDP clients). Every
  release's `DemoWeb.DashboardLive` subscribes with `subscribe/0`, folds reports in with
  `put/2` and renders `mesh/1` (the sidebar) and `node_panel/1` (inside each node's card).
  """
  use Phoenix.Component

  @stale_ms 4_000
  @protocols [h1: "HTTP/1.1", h2: "HTTP/2", h3: "HTTP/3", udp: "UDP"]
  @red_for_ms 10_000
  @window_ms 10_000

  def subscribe, do: Phoenix.PubSub.subscribe(Demo.PubSub, "demo:fabric")

  def put(fabric, r) do
    now = System.system_time(:millisecond)
    {history, nodes} = Map.pop(fabric, :errors, [])

    nodes =
      nodes
      |> Map.put(r.node, r)
      |> Map.reject(fn {_, f} -> now - f.at > @stale_ms end)

    # the cluster's client error total, sampled on every report, kept for @window_ms
    total = nodes |> Map.values() |> Enum.map(&Map.get(&1, :errors, 0)) |> Enum.sum()
    history = Enum.take_while([{now, total} | history], fn {at, _} -> now - at <= @window_ms end)
    Map.put(nodes, :errors, history)
  end

  @doc "Client errors per second across the cluster, over the last 10 s (0 for a running total that stopped)."
  def error_rate(fabric) do
    history = Map.get(fabric, :errors, [])

    case {history, List.last(history)} do
      {[{t1, newest} | _], {t0, oldest}} when t1 - t0 >= 2_000 ->
        rate = Float.round(max(newest - oldest, 0) * 1000 / (t1 - t0), 1)
        if rate == 0, do: 0, else: rate

      _ ->
        0
    end
  end

  attr(:fabric, :map, required: true)
  attr(:nodes, :list, required: true)

  @doc """
  The verdict on the release that runs: client errors per second over the last 10 s (not the
  running total, so a fix reads as healthy again within seconds), and the rollout's progress.
  """
  def health(assigns) do
    versions = assigns.nodes |> Enum.frequencies_by(& &1.version) |> Enum.sort()
    rate = error_rate(assigns.fabric)

    state =
      cond do
        assigns.nodes == [] -> :waiting
        rate >= 0.5 -> :bad
        length(versions) > 1 -> :rolling
        true -> :good
      end

    assigns = assign(assigns, state: state, rate: rate, versions: versions)

    ~H"""
    <div class={["health", @state]}>
      <span class="health-dot"></span>
      <b :if={@state == :good}>Healthy</b>
      <b :if={@state == :bad}>Regression</b>
      <b :if={@state == :rolling}>Rolling out</b>
      <b :if={@state == :waiting}>Waiting for nodes</b>
      <span :if={@state == :good}>no client errors in the last 10 s · every node runs v{elem(hd(@versions), 0)}</span>
      <span :if={@state == :bad}>clients see {@rate} errors/s (sequence numbers skipping) · roll it back, or deploy the fix</span>
      <span :if={@state == :rolling}>
        <%= for {v, n} <- @versions do %><code>v{v} × {n}</code> <% end %>
      </span>
    </div>
    """
  end

  attr(:fabric, :map, required: true)
  attr(:nodes, :list, required: true, doc: "the node reports, in display order")

  def mesh(assigns) do
    now = System.system_time(:millisecond)
    names = Enum.map(assigns.nodes, & &1.node)
    reports = Enum.map(names, &assigns.fabric[&1]) |> Enum.reject(&is_nil/1)
    links = Enum.flat_map(reports, & &1.links)
    rtts = links |> Enum.map(& &1.rtt_us) |> Enum.filter(&(&1 > 0)) |> Enum.sort()

    rows =
      for a <- names do
        by_peer = Map.new((assigns.fabric[a] || %{links: []}).links, &{&1.peer, &1})

        for b <- names do
          l = by_peer[b]

          cond do
            a == b -> {"self", nil}
            l == nil or l.received == 0 -> {"none", "#{short(a)} → #{short(b)}: no answer yet"}
            now - l.lost_at < @red_for_ms -> {"lost", "#{short(a)} → #{short(b)}: lost #{l.lost}"}
            true -> {l.accent, "#{short(a)} → #{short(b)} (v#{l.version}): #{ms(l.rtt_us)}"}
          end
        end
      end

    assigns =
      assign(assigns,
        rows: rows,
        size: max(length(names), 1),
        links: length(links),
        reports: reports,
        rate: reports |> Enum.map(& &1.rate) |> Enum.sum(),
        lost: reports |> Enum.map(& &1.lost) |> Enum.sum(),
        p50: if(rtts == [], do: nil, else: Enum.at(rtts, div(length(rtts), 2)))
      )

    ~H"""
    <section class="panel mesh">
      <header class="panel-head">
        Node-to-node traffic <span class="faint mono">Erlang distribution</span>
      </header>
      <div class="mesh-kv">
        <div>Links<b>{@links}</b></div>
        <div>Messages/s<b>{@rate}</b></div>
        <div>p50 RTT<b>{if @p50, do: ms(@p50), else: "–"}</b></div>
        <div class={if @lost == 0, do: "good", else: "bad"}>Lost<b>{@lost}</b></div>
      </div>
      <div class="matrix" style={"grid-template-columns: repeat(#{@size}, 1fr)"}>
        <%= for row <- @rows, {c, title} <- row do %>
          <span class={["cell", c in ~w(self none lost) && c]} style={if c not in ~w(self none lost), do: "--m: #{c}"} title={title}></span>
        <% end %>
      </div>
      <div class="mesh-foot">row pings column · colour = release that answered · red = a lost ping</div>
    </section>
    <.edge reports={@reports} />
    """
  end

  attr(:reports, :list, required: true)

  defp edge(assigns) do
    protocols =
      for {key, name} <- @protocols do
        rows = Enum.flat_map(assigns.reports, & &1.edge[key])
        bad = total(rows, :drops) + total(rows, :errors) + total(rows, :lost)
        {name, length(rows), bad}
      end

    assigns = assign(assigns, protocols: protocols)

    ~H"""
    <section class="panel mesh">
      <header class="panel-head">
        Protocols <span class="faint mono">clients held open</span>
      </header>
      <div class="mesh-kv">
        <div :for={{name, count, _} <- @protocols}>{name}<b>{count}</b></div>
      </div>
      <div class="mesh-kv" style="border-bottom: 0">
        <div :for={{_, _, bad} <- @protocols} class={if bad == 0, do: "good", else: "bad"}>Dropped<b>{bad}</b></div>
      </div>
      <div class="mesh-foot">one connection per client, held across releases · a UDP datagram is never resent: one without an answer is dropped</div>
    </section>
    """
  end

  defp protocols, do: @protocols

  defp total(rows, key), do: rows |> Enum.map(&Map.get(&1, key, 0)) |> Enum.sum()

  attr(:f, :map, default: nil)

  def node_panel(assigns) do
    ~H"""
    <div :if={@f}>
      <div class="label">Mesh <span>{length(@f.links)} peers · {@f.rate} msg/s</span></div>
      <div class="peers">
        <span
          :for={l <- Enum.sort_by(@f.links, & &1.peer)}
          class={["peer", l.lost > 0 && "err"]}
          style={"--d: #{l.accent || "var(--faint)"}"}
          title={"#{l.peer} · v#{l.version} · #{ms(l.rtt_us)} · sent #{l.sent} · lost #{l.lost}"}
        >{ms(l.rtt_us)}</span>
      </div>
      <%= for {key, name} <- protocols(), key != :udp do %>
        <div class="label">{name} <span>{length(@f.edge[key])} connections · colour = release</span></div>
        <.edge_dots rows={@f.edge[key]} />
      <% end %>
      <div class="label">UDP <span>process {@f.edge.udp_owner || "–"} · socket since {clock(@f.edge.udp_opened_at)}</span></div>
      <.edge_dots rows={@f.edge.udp} />
      <div class="label">ETS <span>owner {@f.ets.owner} · since {clock(@f.ets.created_at)}</span></div>
      <table class="ets">
        <tr :for={t <- @f.ets.tables}><td><code>:{t.name}</code></td><td>{t.size} rows</td><td>{t.kb} KB</td></tr>
        <tr class="writes"><td>writes since boot</td><td colspan="2">{@f.ets.writes}</td></tr>
      </table>
    </div>
    """
  end

  attr(:rows, :list, required: true)

  defp edge_dots(assigns) do
    ~H"""
    <div class="dots">
      <span
        :for={r <- @rows}
        class={["dot", r.drops + r.errors + Map.get(r, :lost, 0) > 0 && "err"]}
        style={"--d: #{r.accent}; border-radius: 50%"}
        title={"#{r.id} · n=#{r.n} · v#{r.v} · drops #{r.drops} · errors #{r.errors} · lost #{Map.get(r, :lost, 0)}"}
      ></span>
    </div>
    """
  end

  defp short(node), do: node |> Atom.to_string() |> String.split("@") |> List.last()

  defp ms(0), do: "–"
  defp ms(nil), do: "–"
  defp ms(us) when us < 10_000, do: "#{Float.round(us / 1000, 1)}ms"
  defp ms(us), do: "#{div(us, 1000)}ms"

  defp clock(nil), do: "–"

  defp clock(ms),
    do:
      ms
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.to_time()
      |> Time.truncate(:second)
      |> to_string()
end
