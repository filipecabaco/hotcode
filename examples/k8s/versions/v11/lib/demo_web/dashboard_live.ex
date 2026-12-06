defmodule DemoWeb.DashboardLive do
  @moduledoc """
  The dashboard. It is itself a long-lived process on a websocket, so a deploy upgrades it in
  place: the colours, the release number and the layout change under your eyes, and "connected
  since" does not move, because the page never reconnected.
  """
  use Phoenix.LiveView, layout: false

  @stale_ms 4_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Demo.PubSub, "demo:nodes")
      Phoenix.PubSub.subscribe(Demo.PubSub, "demo:deploys")
      DemoWeb.Fabric.subscribe()
    end

    {:ok,
     socket
     |> assign(
       fabric: %{},
       nodes: %{},
       events: [],
       since: System.system_time(:millisecond),
       lv_node: node()
     )
     |> theme()}
  end

  @impl true
  def handle_info({:report, r}, socket) do
    now = System.system_time(:millisecond)

    nodes =
      socket.assigns.nodes
      |> Map.put(r.node, r)
      |> Map.reject(fn {_, n} -> now - n.at > @stale_ms end)

    {:noreply, socket |> assign(nodes: nodes) |> theme()}
  end

  def handle_info({:fabric, f}, socket),
    do: {:noreply, assign(socket, fabric: DemoWeb.Fabric.put(socket.assigns.fabric, f))}

  def handle_info({:deploy, e}, socket),
    do: {:noreply, assign(socket, events: Enum.take([e | socket.assigns.events], 14))}

  # read on every message: after a deploy the NEW code assigns the new release's look
  defp theme(socket), do: assign(socket, version: Demo.version(), accent: Demo.accent())

  @impl true
  def render(assigns) do
    nodes = assigns.nodes |> Map.values() |> Enum.sort_by(& &1.pod)
    streams = Enum.flat_map(nodes, & &1.streams)

    assigns =
      assign(assigns,
        list: nodes,
        clients: length(streams),
        rate: nodes |> Enum.map(& &1.rate) |> Enum.sum(),
        db: nodes |> Enum.map(&length(&1.db)) |> Enum.sum(),
        reconnects: streams |> Enum.map(& &1.reconnects) |> Enum.sum(),
        errors: streams |> Enum.map(& &1.errors) |> Enum.sum(),
        # v2: summaries from a node still on v1 (mid-rollout) have no :peak
        peak: streams |> Enum.map(&Map.get(&1, :peak, 0.0)) |> Enum.max(fn -> 0.0 end),
        # v4: a new module
        insights: Demo.Insights.summarize(streams),
        # v7: how many nodes run each version right now (watch it move during a rollout)
        versions:
          nodes
          |> Enum.frequencies_by(&{&1.version, &1.accent})
          |> Enum.sort_by(fn {{v, _}, _} -> -v end)
      )

    ~H"""
    <style>
      /* v8: a light theme. The root layout is never re-rendered, so it lives here */
      :root { --bg: #fbfbfa; --bg-alt: #f3f3f1; --surface: #ffffff; --surface-2: #f1f1ef;
              --border: #e4e4e0; --border-strong: #d0d0cb; --text: #1c1c1c; --text-2: #3f3f3f;
              --muted: #6f6f6f; --faint: #9a9a9a; }
    </style>
    <div style={"--accent: #{@accent}"}>
      <nav class="bar">
        <div class="crumbs">
          <span>hotcode</span><span class="sep">/</span><span>kubernetes</span><span class="sep">/</span><b>cluster</b>
        </div>
        <div class="right">
          <span class="mono">{@lv_node}</span>
          <span class="live"><span class="pulse"></span>v{@version} running</span>
        </div>
      </nav>

      <main class="page">
        <div class="head">
          <div>
            <h1>Cluster</h1>
            <div class="sub">Every pod, every client socket and every database connection, live.</div>
          </div>
          <div class="since mono">connected since <b>{clock(@since)}</b><br />never reloaded</div>
        </div>

        <div style="display: flex; gap: 8px; align-items: center; margin: -6px 0 16px; flex-wrap: wrap">
          <span style="color: var(--muted); font-size: 12px">Nodes per version</span>
          <span :for={{{v, accent}, count} <- @versions} class="badge" style={"--c: #{accent}"}>
            v{v} × {count}
          </span>
        </div>

        <DemoWeb.Fabric.health fabric={@fabric} nodes={@list} />
        <section class="metrics" style="grid-template-columns: repeat(7, 1fr)">
          <.metric k="Nodes" v={length(@list)} />
          <.metric k="Live clients" v={@clients} />
          <.metric k="Readings / s" v={@rate} />
          <.metric k="DB connections" v={@db} />
          <.metric k="Reconnects" v={@reconnects} tone={if @reconnects == 0, do: "good", else: "bad"} />
          <%!-- v11: errors per second now, not the clients' running total (it keeps v10's) --%>
          <.metric
            k="Errors / s"
            v={DemoWeb.Fabric.error_rate(@fabric)}
            tone={if DemoWeb.Fabric.error_rate(@fabric) == 0, do: "good", else: "bad"}
          />
          <.metric k="Highest peak" v={@peak} tone="good" />
        </section>

        <div class="layout">
          <section class="nodes">
            <article :for={n <- @list} class="panel" style={"--c: #{n.accent}"}>
              <header class="panel-head">
                <div>
                  <div class="pod">{n.pod}</div>
                  <div class="nodename mono">{n.node}</div>
                </div>
                <span class="badge" style={"--c: #{n.accent}"}>v{n.version}</span>
              </header>
              <div class="panel-body">
                <div class="label">Readings per second <span>last 60 s · per second</span></div>
                <.chart history={n.history} />
                <div class="label">Memory (MB) <span>new in v6 · since the deploy</span></div>
                <.memline points={Map.get(n, :mem_history, [])} />
                <div class="kv">
                  <div>Uptime<b>{uptime(n.uptime_s)}</b></div>
                  <div>Rows/s<b>{n.rate}</b></div>
                  <div>Processes<b>{n.processes}</b></div>
                  <div>Memory<b>{n.memory_mb} MB</b></div>
                </div>
                <div class="label">Client sockets <span>last 12 readings each · colour = release</span></div>
                <div class="dots" style="gap: 6px; grid-template-columns: repeat(auto-fill, 38px)">
                  <svg
                    :for={s <- Enum.sort_by(n.streams, & &1.id)}
                    viewBox="0 0 38 18"
                    width="38"
                    height="18"
                    style="background: var(--surface-2); border-radius: 3px"
                  >
                    <title>{"#{s.id} · n=#{s.n} · avg #{s.avg} · peak #{Map.get(s, :peak, "-")} · v#{s.v} · reconnects #{s.reconnects} · errors so far #{s.errors}"}</title>
                    <rect
                      :for={{v, i} <- Enum.with_index(Map.get(s, :recent, [s.last]))}
                      x={1 + i * 3}
                      y={17 - v * 16 / 100}
                      width="2.2"
                      height={max(v * 16 / 100, 0.5)}
                      fill={s.accent}
                    />
                  </svg>
                </div>
                <div class="label">Postgres backends <span>pid</span></div>
                <div class="chips">
                  <code :for={b <- n.db} title={"since #{b.since}"}>{b.pid}</code>
                  <span :if={n.db == []} class="empty">none</span>
                </div>
                <DemoWeb.Fabric.node_panel f={@fabric[n.node]} />
              </div>
            </article>
            <div :if={@list == []} class="panel empty">Waiting for the first node report…</div>
          </section>

          <aside style="display: flex; flex-direction: column; gap: 16px; align-self: start">
          <DemoWeb.Fabric.mesh fabric={@fabric} nodes={@list} />
          <section :if={@insights} class="panel">
            <header class="panel-head" style="font-size: 12px; color: var(--text-2)">
              Cluster insights <span class="badge" style={"--c: #{@accent}"}>new in v4</span>
            </header>
            <div class="kv" style="grid-template-columns: repeat(2, 1fr); margin: 0; border-bottom: 0">
              <div>Mean reading<b>{@insights.mean}</b></div>
              <div>Range<b>{@insights.min} – {@insights.max}</b></div>
              <div>Above 50<b>{@insights.above_50} / {@insights.clients}</b></div>
              <div>Clients<b>{@insights.clients}</b></div>
            </div>
          </section>
          <section class="panel activity">
            <header class="panel-head">Deploy activity</header>
            <div :for={e <- @events} class="ev" style={"--e: #{event_colour(e)}"}>
              <i></i>
              <div>
                <div class="what"><b>{e.pod}</b> {event_text(e)}</div>
                <div class="t">{clock(e.at)}</div>
              </div>
            </div>
            <div :if={@events == []} class="empty">No deploys since this page connected.</div>
          </section>
          </aside>
        </div>
      </main>
    </div>
    """
  end

  attr(:k, :string)
  attr(:v, :any)
  attr(:tone, :string, default: nil)

  defp metric(assigns) do
    ~H"""
    <div class={["metric", @tone]}><div class="k">{@k}</div><div class="v">{@v}</div></div>
    """
  end

  attr(:history, :list)

  # v3: the throughput history is drawn as bars
  defp chart(assigns) do
    pts = assigns.history
    max = Enum.max([1 | pts])
    w = 300 / 60

    bars =
      pts
      |> Enum.with_index(60 - length(pts))
      |> Enum.map(fn {v, i} -> {Float.round(i * w, 1), Float.round(v * 52 / max, 1)} end)

    assigns = assign(assigns, bars: bars, w: Float.round(w * 0.65, 1))

    ~H"""
    <svg class="chart" viewBox="0 0 300 56" preserveAspectRatio="none">
      <line class="grid" x1="0" y1="28" x2="300" y2="28" />
      <rect :for={{x, h} <- @bars} class="bar" x={x} y={56 - h} width={@w} height={h} rx="1" />
    </svg>
    """
  end

  attr(:points, :list)

  # v6: memory over time, from the Reporter's new state
  defp memline(assigns) do
    pts = assigns.points
    {lo, hi} = if pts == [], do: {0, 1}, else: {Enum.min(pts) - 1, Enum.max(pts) + 1}
    n = max(length(pts) - 1, 1)

    line =
      pts
      |> Enum.with_index()
      |> Enum.map_join(" ", fn {v, i} ->
        "#{Float.round(i * 300 / n, 1)},#{Float.round(22 - (v - lo) * 20 / (hi - lo), 1)}"
      end)

    assigns = assign(assigns, line: line, last: List.last(pts))

    ~H"""
    <svg class="chart" viewBox="0 0 300 24" preserveAspectRatio="none" style="height: 24px">
      <polyline points={@line} style="stroke-dasharray: 3 2" />
    </svg>
    """
  end

  defp event_text(%{kind: kind, ms: nil, version: v, detail: detail}),
    do: "#{kind} → v#{v} · #{detail}"

  defp event_text(%{kind: kind, result: result, ms: ms, version: v}),
    do: "#{kind} → v#{v} · #{result} · #{ms} ms"

  defp event_text(%{kind: kind, detail: detail}), do: "#{kind}: #{detail}"

  defp event_colour(%{result: :ok, accent: a}), do: a
  defp event_colour(_), do: "#f87171"

  defp clock(ms),
    do:
      ms
      |> DateTime.from_unix!(:millisecond)
      |> DateTime.to_time()
      |> Time.truncate(:second)
      |> to_string()

  defp uptime(s) when s < 60, do: "#{s}s"
  defp uptime(s) when s < 3600, do: "#{div(s, 60)}m #{rem(s, 60)}s"
  defp uptime(s), do: "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"
end
