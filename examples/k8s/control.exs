#!/usr/bin/env elixir
#
# The demo's control panel: pick a version, watch the real deploy output.
#
#   elixir control.exs [--port 4100]     then open http://localhost:4100
#
# Every action runs `elixir ctl.exs ...` (which runs the real `mix hotcode.*` tasks) and streams
# its output to every open panel. One action at a time. The versions, their descriptions and
# colours come from ctl.exs and the versions/ overlays, so there is one source of truth.

Mix.install([{:bandit, "~> 1.12"}, {:plug, "~> 1.20"}])

defmodule Control.Job do
  @moduledoc "Runs one ctl.exs command at a time and fans its output out to subscribers."
  use GenServer

  @root Path.expand(__DIR__)
  @keep 1_500

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def subscribe, do: GenServer.call(__MODULE__, :subscribe)
  def run(args), do: GenServer.call(__MODULE__, {:run, args})
  def state, do: GenServer.call(__MODULE__, :state)
  def clear, do: GenServer.call(__MODULE__, :clear)

  @impl true
  def init(nil),
    do: {:ok, %{port: nil, label: nil, log: [], subs: MapSet.new(), versions: versions()}}

  @impl true
  def handle_call(:subscribe, {pid, _}, st) do
    Process.monitor(pid)
    {:reply, {Enum.reverse(st.log), public(st)}, %{st | subs: MapSet.put(st.subs, pid)}}
  end

  def handle_call(:state, _from, st), do: {:reply, public(st), st}

  # empties the output window, for everyone watching (refused while a command runs)
  def handle_call(:clear, _from, %{port: p} = st) when p != nil, do: {:reply, {:error, :busy}, st}

  def handle_call(:clear, _from, st) do
    st = %{st | log: []}
    broadcast(st, {:clear, public(st)})
    {:reply, :ok, st}
  end

  def handle_call({:run, _}, _from, %{port: p} = st) when p != nil,
    do: {:reply, {:error, :busy}, st}

  def handle_call({:run, args}, _from, st) do
    elixir = System.find_executable("elixir")

    port =
      Port.open({:spawn_executable, elixir}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4096},
        args: ["ctl.exs" | args],
        cd: @root
      ])

    label = Enum.join(["ctl.exs" | args], " ")
    st = %{st | port: port, label: label} |> line("$ elixir #{label}")
    broadcast(st, {:state, public(st)})
    {:reply, :ok, st}
  end

  @impl true
  def handle_info({port, {:data, {_, text}}}, %{port: port} = st) do
    text = strip(text)

    # ctl.exs's compile warnings are noise in a demo
    if text == "" or String.match?(text, ~r/^\s*(warning|│|└)|^\s+\d+ │/),
      do: {:noreply, st},
      else: {:noreply, line(st, text)}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    st =
      %{st | port: nil, versions: versions()}
      |> line(if code == 0, do: "✓ done", else: "✗ exit #{code}")

    broadcast(st, {:state, public(st)})
    {:noreply, %{st | label: nil}}
  end

  def handle_info({:DOWN, _, :process, pid, _}, st),
    do: {:noreply, %{st | subs: MapSet.delete(st.subs, pid)}}

  def handle_info(_, st), do: {:noreply, st}

  defp line(st, text) do
    broadcast(st, {:line, text})
    %{st | log: Enum.take([text | st.log], @keep)}
  end

  defp broadcast(st, msg), do: Enum.each(st.subs, &send(&1, msg))

  defp public(st), do: %{running: st.port != nil, label: st.label, versions: st.versions}

  defp strip(text), do: String.replace(text, ~r/\e\[[0-9;]*m/, "")

  # `elixir ctl.exs versions` is the source of truth: "* v3   description (colour)"
  defp versions do
    {out, _} = System.cmd("elixir", ["ctl.exs", "versions"], cd: @root, stderr_to_stdout: true)

    for line <- String.split(out, "\n"),
        [_, mark, n, desc] <- [Regex.run(~r/^([* ]) v(\d+)\s+(.*)$/, line)] do
      n = String.to_integer(n)
      %{n: n, current: mark == "*", desc: desc, accent: accent(n)}
    end
  end

  defp accent(n) do
    file = if n == 1, do: "lib/demo.ex", else: "versions/v#{n}/lib/demo.ex"

    with {:ok, src} <- File.read(Path.join(@root, file)),
         [_, c] <- Regex.run(~r/def accent, do: "(#[0-9a-fA-F]{6})"/, src),
         do: c,
         else: (_ -> "#8f8f8f")
  end
end

defmodule Control.Router do
  use Plug.Router
  import Plug.Conn

  plug(:match)
  plug(:dispatch)

  get "/" do
    conn |> put_resp_content_type("text/html") |> send_resp(200, Control.Page.html())
  end

  get "/state" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, JSON.encode!(Control.Job.state()))
  end

  # Server-sent events: the backlog, then every line and state change as it happens
  get "/events" do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    {log, state} = Control.Job.subscribe()
    {:ok, conn} = chunk(conn, event(%{type: "reset", lines: log, state: state}))
    stream(conn)
  end

  post "/goto/:n" do
    act(conn, ["goto", n])
  end

  post "/scale/:n" do
    act(conn, ["scale", n])
  end

  post "/status" do
    act(conn, ["status"])
  end

  post "/bake" do
    act(conn, ["bake"])
  end

  post "/kill" do
    act(conn, ["kill"])
  end

  post "/reset-clients" do
    act(conn, ["reset-clients"])
  end

  # "Reset demo": a clean console, then the counters zeroed in place
  post "/reset" do
    case Control.Job.clear() do
      :ok -> act(conn, ["reset-metrics"])
      {:error, :busy} -> send_resp(conn, 409, "busy")
    end
  end

  match _ do
    send_resp(conn, 404, "not found")
  end

  defp act(conn, args) do
    if Enum.all?(tl(args), &(&1 =~ ~r/^\d+$/)) do
      case Control.Job.run(args) do
        :ok -> send_resp(conn, 202, "started")
        {:error, :busy} -> send_resp(conn, 409, "busy")
      end
    else
      send_resp(conn, 400, "bad argument")
    end
  end

  defp stream(conn) do
    msg =
      receive do
        {:line, text} -> event(%{type: "line", text: text})
        {:clear, state} -> event(%{type: "reset", lines: [], state: state})
        {:state, state} -> event(%{type: "state", state: state})
      after
        15_000 -> ": keepalive\n\n"
      end

    case chunk(conn, msg) do
      {:ok, conn} -> stream(conn)
      {:error, _} -> conn
    end
  end

  defp event(data), do: "data: #{JSON.encode!(data)}\n\n"
end

defmodule Control.Page do
  def html do
    """
    <!doctype html>
    <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Hotcode · versions</title>
    <style>
      :root { --bg:#121212; --alt:#171717; --surface:#1c1c1c; --s2:#232323; --border:#2e2e2e;
              --text:#ededed; --text2:#b4b4b4; --muted:#8f8f8f; --faint:#5c5c5c; --brand:#3ecf8e;
              --mono:"Source Code Pro",ui-monospace,SFMono-Regular,Menlo,monospace; }
      * { box-sizing:border-box } html,body { margin:0; height:100%; background:var(--bg); color:var(--text);
        font:13px/1.45 Inter,ui-sans-serif,system-ui,-apple-system,sans-serif; -webkit-font-smoothing:antialiased }
      body { display:flex; flex-direction:column }
      header { padding:14px 16px; border-bottom:1px solid var(--border); background:var(--alt);
               display:flex; align-items:center; gap:10px }
      header .t { font-weight:500 } header .crumb { color:var(--muted) }
      header a { margin-left:auto; color:var(--text2); text-decoration:none; font-size:12px;
                 border:1px solid var(--border); padding:3px 9px; border-radius:5px }
      header a:hover { border-color:var(--faint); color:var(--text) }
      .now { padding:12px 16px; display:flex; align-items:center; gap:10px; border-bottom:1px solid var(--border) }
      .pill { display:inline-flex; align-items:center; gap:7px; padding:2px 10px 2px 8px; border-radius:999px;
              font-size:12px; border:1px solid color-mix(in srgb,var(--c) 40%,var(--border));
              background:color-mix(in srgb,var(--c) 12%,transparent) }
      .pill i { width:7px; height:7px; border-radius:50%; background:var(--c) }
      .busy { color:var(--muted); font-size:12px; font-family:var(--mono); white-space:nowrap; overflow:hidden; text-overflow:ellipsis }
      .busy:before { content:""; display:inline-block; width:8px; height:8px; margin-right:7px; border-radius:50%;
                     border:1.5px solid var(--muted); border-top-color:transparent; animation:spin .8s linear infinite; vertical-align:-1px }
      @keyframes spin { to { transform:rotate(360deg) } }
      .section { padding:10px 16px 4px; color:var(--muted); font-size:11px; text-transform:uppercase; letter-spacing:.08em }
      .versions { padding:0 8px }
      .v { width:100%; display:grid; grid-template-columns:10px 36px 1fr auto; gap:10px; align-items:start;
           text-align:left; padding:8px; margin:0; border:1px solid transparent; border-radius:6px;
           background:none; color:inherit; font:inherit; cursor:pointer }
      .v:hover:not(:disabled) { background:var(--surface); border-color:var(--border) }
      .v:disabled { cursor:default }
      .v.current { background:color-mix(in srgb,var(--c) 9%,var(--surface)); border-color:color-mix(in srgb,var(--c) 40%,var(--border)) }
      .v .dot { width:9px; height:9px; border-radius:50%; background:var(--c); margin-top:4px }
      .v .n { font-family:var(--mono); color:var(--c); font-weight:600 }
      .v .d { color:var(--text2) } .v.current .d { color:var(--text) }
      .v .tag { font-size:10px; font-family:var(--mono); padding:1px 6px; border-radius:4px; margin-top:2px;
                border:1px solid var(--border); color:var(--muted); white-space:nowrap }
      .v.current .tag { color:var(--c); border-color:color-mix(in srgb,var(--c) 40%,transparent) }
      .actions { display:flex; flex-wrap:wrap; gap:6px; padding:4px 16px 12px }
      .actions button { background:var(--surface); border:1px solid var(--border); color:var(--text2); font:inherit;
                        font-size:12px; padding:4px 10px; border-radius:5px; cursor:pointer }
      .actions button:hover:not(:disabled) { color:var(--text); border-color:var(--faint) }
      button:disabled { opacity:.45 }
      .v.current:disabled { opacity:1 }
      .out { flex:1; min-height:180px; display:flex; flex-direction:column; border-top:1px solid var(--border) }
      .out .bar { display:flex; justify-content:space-between; padding:8px 16px; color:var(--muted); font-size:11px;
                  text-transform:uppercase; letter-spacing:.08em; background:var(--alt); border-bottom:1px solid var(--border) }
      .out .bar button { background:none; border:0; color:var(--muted); cursor:pointer; font:inherit; text-transform:none; letter-spacing:0 }
      pre { flex:1; margin:0; padding:10px 16px 16px; overflow:auto; font:12px/1.55 var(--mono); color:var(--text2);
            background:#0e0e0e; white-space:pre-wrap; word-break:break-word }
      pre .cmd { color:var(--text) } pre .ok { color:var(--brand) } pre .bad { color:#f87171 }
      pre .dim { color:var(--faint) } pre .node { color:#9fb4ff }
    </style></head>
    <body>
      <header><span class="crumb">hotcode /</span><span class="t">versions</span>
        <a href="http://localhost:4000" target="_blank" rel="noopener">Open dashboard ↗</a></header>
      <div class="now" id="now"></div>
      <div class="section">Deploy a version</div>
      <div class="versions" id="versions"></div>
      <div class="section">Cluster</div>
      <div class="actions">
        <button data-act="status">Status</button>
        <button data-act="reset">Reset demo</button>
        <button data-act="scale/6">Scale to 6</button>
        <button data-act="scale/12">Scale to 12</button>
        <button data-act="scale/20">Scale to 20</button>
        <button data-act="bake">Bake current into image</button>
      </div>
      <div class="out"><div class="bar"><span>Output</span><button id="clear">clear</button></div><pre id="log"></pre></div>
    <script>
      const log = document.getElementById("log"), list = document.getElementById("versions"), now = document.getElementById("now");
      let state = {running:false, versions:[]};

      function cls(t) {
        if (t.startsWith("$ ")) return "cmd";
        if (/✓|^cluster now|^\\s*ok\\s|consistent|as intended/.test(t)) return "ok";
        if (/✗|FAILED|\\*\\* \\(|deploy refused|^\\s*refused\\s|"reason"|REFUSED \\(|^\\s*error:/.test(t)) return "bad";
        if (/^\\s+(~|demo@)|^\\s+[a-z_]+@/.test(t)) return "node";
        if (/^\\s*(Compiling|Generated)/.test(t)) return "dim";
        return "";
      }
      function add(t) {
        const stick = log.scrollTop + log.clientHeight >= log.scrollHeight - 30;
        const s = document.createElement("span"); s.className = cls(t); s.textContent = t + "\\n"; log.appendChild(s);
        if (stick) log.scrollTop = log.scrollHeight;
      }
      function tag(v) { return v.n === 9 ? "refused" : v.n === 10 ? "caught" : v.n === 11 ? "the fix" : v.n === 12 ? "udp" : v.n === 13 ? "new dep" : v.current ? "running" : ""; }
      function render() {
        const cur = state.versions.find(v => v.current);
        now.innerHTML = "";
        if (cur) { const p = document.createElement("span"); p.className = "pill"; p.style.setProperty("--c", cur.accent);
          p.innerHTML = "<i></i>"; p.append("v" + cur.n + " running"); now.appendChild(p); }
        if (state.running) { const b = document.createElement("span"); b.className = "busy"; b.textContent = state.label; now.appendChild(b); }
        list.innerHTML = "";
        for (const v of state.versions) {
          const b = document.createElement("button");
          b.className = "v" + (v.current ? " current" : ""); b.style.setProperty("--c", v.accent);
          b.disabled = state.running || v.current;
          b.innerHTML = '<span class="dot"></span><span class="n"></span><span class="d"></span><span></span>';
          b.querySelector(".n").textContent = "v" + v.n;
          b.querySelector(".d").textContent = v.desc.replace(/\\s*\\([a-z]+\\)$/, "");
          const t = tag(v); if (t) { const s = document.createElement("span"); s.className = "tag"; s.textContent = t; b.lastChild.appendChild(s); }
          b.onclick = () => post("goto/" + v.n);
          list.appendChild(b);
        }
        document.querySelectorAll(".actions button").forEach(b => b.disabled = state.running);
      }
      async function post(path) { const r = await fetch("/" + path, {method:"POST"}); if (r.status === 409) add("(busy: wait for the current action)"); }
      document.querySelectorAll(".actions button").forEach(b => b.onclick = () => post(b.dataset.act));
      document.getElementById("clear").onclick = () => log.textContent = "";

      const es = new EventSource("/events");
      es.onmessage = e => {
        const m = JSON.parse(e.data);
        if (m.type === "reset") { log.textContent = ""; m.lines.forEach(add); state = m.state; render(); log.scrollTop = log.scrollHeight; }
        else if (m.type === "line") add(m.text);
        else if (m.type === "state") { state = m.state; render(); }
      };
    </script>
    </body></html>
    """
  end
end

defmodule Control do
  def main(argv) do
    {opts, _} = OptionParser.parse!(argv, strict: [port: :integer])
    port = Keyword.get(opts, :port, 4100)

    {:ok, _} =
      Supervisor.start_link(
        [Control.Job, {Bandit, plug: Control.Router, port: port, ip: {127, 0, 0, 1}}],
        strategy: :one_for_one
      )

    IO.puts("control panel: http://localhost:#{port}")
    Process.sleep(:infinity)
  end
end

Control.main(System.argv())
