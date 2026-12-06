defmodule DemoWeb.Layouts do
  @moduledoc """
  The root layout is rendered once, on the first HTTP request, and never again for that page:
  everything that changes between releases lives in `DemoWeb.DashboardLive.render/1`.
  """
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>Cluster · hot code upgrades</title>
        <style>
          :root {
            --bg: #121212; --bg-alt: #171717; --surface: #1c1c1c; --surface-2: #232323;
            --border: #2e2e2e; --border-strong: #3e3e3e;
            --text: #ededed; --text-2: #b4b4b4; --muted: #8f8f8f; --faint: #5c5c5c;
            --accent: #3ecf8e; --bad: #f87171;
            --mono: "Source Code Pro", "JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, monospace;
          }
          * { box-sizing: border-box; }
          html, body { margin: 0; background: var(--bg); color: var(--text);
                       font: 13px/1.5 Inter, ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif;
                       -webkit-font-smoothing: antialiased; }
          .mono, code { font-family: var(--mono); }

          /* top bar */
          .bar { height: 48px; display: flex; align-items: center; gap: 10px; padding: 0 20px;
                 border-bottom: 1px solid var(--border); background: var(--bg-alt); }
          .crumbs { display: flex; align-items: center; gap: 8px; color: var(--muted); }
          .crumbs b { color: var(--text); font-weight: 500; }
          .crumbs .sep { color: var(--faint); }
          .bar .right { margin-left: auto; display: flex; align-items: center; gap: 14px; color: var(--muted); font-size: 12px; }
          .live { display: inline-flex; align-items: center; gap: 7px; padding: 2px 10px 2px 8px; border-radius: 999px;
                  border: 1px solid color-mix(in srgb, var(--accent) 35%, var(--border));
                  background: color-mix(in srgb, var(--accent) 10%, transparent); color: var(--text); font-size: 12px; }
          .pulse { width: 7px; height: 7px; border-radius: 50%; background: var(--accent); position: relative; }
          .pulse::after { content: ""; position: absolute; inset: -3px; border-radius: 50%; border: 1px solid var(--accent);
                          opacity: 0; animation: ping 2s ease-out infinite; }
          @keyframes ping { 0% { transform: scale(.6); opacity: .8 } 100% { transform: scale(1.8); opacity: 0 } }

          /* page */
          .page { max-width: 1360px; margin: 0 auto; padding: 28px 24px 64px; }
          .head { display: flex; align-items: flex-end; justify-content: space-between; gap: 16px; margin-bottom: 20px; }
          h1 { margin: 0; font-size: 22px; font-weight: 500; letter-spacing: -.01em; }
          .sub { color: var(--muted); margin-top: 4px; }
          .since { color: var(--muted); font-size: 12px; text-align: right; }
          .since b { color: var(--text-2); font-weight: 500; }

          /* metric strip */
          .metrics { display: grid; grid-template-columns: repeat(6, 1fr); border: 1px solid var(--border);
                     border-radius: 6px; background: var(--surface); margin-bottom: 20px; overflow: hidden; }
          .metric { padding: 14px 16px; border-left: 1px solid var(--border); }
          .metric:first-child { border-left: 0; }
          .metric .k { color: var(--muted); font-size: 12px; }
          .metric .v { font-size: 24px; font-weight: 400; margin-top: 2px; font-variant-numeric: tabular-nums; letter-spacing: -.01em; }
          .metric.good .v { color: var(--accent); } .metric.bad .v { color: var(--bad); }

          .layout { display: grid; grid-template-columns: 1fr 300px; gap: 20px; }
          .nodes { display: grid; grid-template-columns: repeat(auto-fill, minmax(300px, 1fr)); gap: 16px; align-content: start; }

          /* node panel */
          .panel { background: var(--surface); border: 1px solid var(--border); border-radius: 6px; overflow: hidden; }
          .panel-head { display: flex; align-items: center; justify-content: space-between; gap: 8px;
                        padding: 12px 14px; border-bottom: 1px solid var(--border); background: var(--bg-alt); }
          .pod { font-weight: 500; font-size: 14px; }
          .nodename { color: var(--muted); font-size: 11px; }
          .badge { --c: var(--accent); display: inline-flex; align-items: center; gap: 6px; font-size: 11px;
                   font-family: var(--mono); padding: 1px 8px; border-radius: 4px; color: var(--c);
                   border: 1px solid color-mix(in srgb, var(--c) 40%, transparent);
                   background: color-mix(in srgb, var(--c) 12%, transparent); transition: all .6s; }
          .badge::before { content: ""; width: 6px; height: 6px; border-radius: 50%; background: var(--c); }
          .panel-body { padding: 12px 14px 14px; }
          .chart { width: 100%; height: 56px; display: block; margin: 2px 0 10px; }
          .chart .grid { stroke: var(--border); stroke-width: 1; }
          .chart polyline { fill: none; stroke: var(--c); stroke-width: 1.5; vector-effect: non-scaling-stroke; transition: stroke .6s; }
          .chart polygon { fill: color-mix(in srgb, var(--c) 10%, transparent); transition: fill .6s; }
          .chart rect.bar { fill: var(--c); opacity: .8; transition: fill .6s; }
          .kv { display: grid; grid-template-columns: repeat(4, 1fr); border-top: 1px solid var(--border); border-bottom: 1px solid var(--border); margin: 0 -14px; }
          .kv div { padding: 8px 14px; color: var(--muted); font-size: 11px; border-left: 1px solid var(--border); }
          .kv div:first-child { border-left: 0; }
          .kv b { display: block; color: var(--text); font-size: 13px; font-weight: 500; font-family: var(--mono); }
          .label { color: var(--muted); font-size: 11px; margin: 12px 0 7px; display: flex; justify-content: space-between; }
          .label span { color: var(--faint); }
          .dots { display: grid; grid-template-columns: repeat(auto-fill, 14px); gap: 5px; min-height: 14px; }
          .dot { --d: var(--accent); width: 14px; height: 14px; border-radius: 3px; background: var(--d); transition: background .6s, box-shadow .6s; }
          .dot.err { box-shadow: 0 0 0 2px var(--bg), 0 0 0 3px var(--bad); }
          .chips { display: flex; flex-wrap: wrap; gap: 5px; }
          .chips code { font-size: 11px; padding: 1px 7px; border-radius: 4px; background: var(--surface-2);
                        border: 1px solid var(--border); color: var(--text-2); }

          /* activity */
          .activity .panel-head { font-size: 12px; color: var(--text-2); }
          .ev { display: grid; grid-template-columns: 10px 1fr; gap: 10px; padding: 10px 14px; border-top: 1px solid var(--border); font-size: 12px; }
          .ev:first-of-type { border-top: 0; }
          .ev i { width: 7px; height: 7px; border-radius: 50%; margin-top: 5px; background: var(--e); }
          .ev .what { color: var(--text-2); } .ev .what b { color: var(--text); font-weight: 500; }
          .ev .t { color: var(--faint); font-size: 11px; font-family: var(--mono); }
          .empty { color: var(--faint); font-size: 12px; padding: 12px 14px; }

          /* the health banner (DemoWeb.Fabric.health) */
          .health { --h: var(--faint); display: flex; align-items: center; gap: 10px; margin-bottom: 14px;
                    padding: 10px 14px; border-radius: 6px; font-size: 13px; color: var(--text-2);
                    border: 1px solid color-mix(in srgb, var(--h) 40%, var(--border));
                    background: color-mix(in srgb, var(--h) 9%, var(--surface)); transition: all .4s; }
          .health b { color: var(--h); font-weight: 600; }
          .health code { font: 11px var(--mono); padding: 1px 6px; border-radius: 4px; background: var(--surface-2);
                         border: 1px solid var(--border); }
          .health-dot { width: 8px; height: 8px; border-radius: 50%; background: var(--h); flex: none; }
          .health.good { --h: #3ecf8e; } .health.rolling { --h: #7c9cff; }
          .health.bad { --h: #fff; background: #dc2626; border-color: #b91c1c; color: #fee2e2; font-size: 14px;
                        box-shadow: 0 0 0 4px color-mix(in srgb, #dc2626 25%, transparent); }
          .health.bad .health-dot { animation: blink 1s steps(2) infinite; }
          @keyframes blink { 50% { opacity: .2 } }

          /* node-to-node traffic and ETS (DemoWeb.Fabric) */
          .side { display: flex; flex-direction: column; gap: 16px; align-self: start; }
          .mesh .panel-head { font-size: 12px; color: var(--text-2); }
          .faint { color: var(--faint); font-size: 11px; }
          .mesh-kv { display: grid; grid-template-columns: repeat(4, 1fr); border-bottom: 1px solid var(--border); }
          .mesh-kv div { padding: 8px 10px; color: var(--muted); font-size: 11px; border-left: 1px solid var(--border); }
          .mesh-kv div:first-child { border-left: 0; }
          .mesh-kv b { display: block; color: var(--text); font-size: 15px; font-weight: 400; font-variant-numeric: tabular-nums; }
          .mesh-kv .good b { color: var(--accent); } .mesh-kv .bad b { color: var(--bad); }
          .matrix { display: grid; gap: 2px; padding: 12px 14px 6px; }
          .cell { aspect-ratio: 1; border-radius: 2px; background: var(--m); opacity: .85; transition: background .6s; }
          .cell.self { background: var(--surface-2); opacity: 1; }
          .cell.none { background: var(--border-strong); opacity: .5; }
          .cell.lost { background: var(--bad); opacity: 1; }
          .mesh-foot { color: var(--faint); font-size: 11px; padding: 4px 14px 12px; }
          .peers { display: flex; flex-wrap: wrap; gap: 4px; }
          .peer { --d: var(--accent); font: 10px/16px var(--mono); padding: 0 6px; border-radius: 3px; color: var(--text-2);
                  border: 1px solid color-mix(in srgb, var(--d) 45%, transparent);
                  background: color-mix(in srgb, var(--d) 12%, transparent); transition: all .6s; }
          .peer.err { border-color: var(--bad); color: var(--bad); }
          .ets { width: 100%; border-collapse: collapse; font: 11px/1.4 var(--mono); }
          .ets td { padding: 4px 8px; border: 1px solid var(--border); color: var(--text-2); text-align: right;
                    font-variant-numeric: tabular-nums; }
          .ets td:first-child { text-align: left; color: var(--muted); }
          .ets code { color: var(--text-2); }
          .ets .writes td { color: var(--text); font-weight: 500; background: var(--surface-2); }
          @media (max-width: 1080px) { .layout { grid-template-columns: 1fr; } .metrics { grid-template-columns: repeat(3, 1fr); } }
        </style>
        <script src="/js/phoenix/phoenix.min.js"></script>
        <script src="/js/lv/phoenix_live_view.min.js"></script>
        <script>
          window.addEventListener("DOMContentLoaded", () => {
            const csrf = document.querySelector("meta[name='csrf-token']").content;
            new LiveView.LiveSocket("/live", Phoenix.Socket, {params: {_csrf_token: csrf}}).connect();
          });
        </script>
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end
end
