defmodule DemoWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :demo

  @session [store: :cookie, key: "_demo", signing_salt: "demo-salt", same_site: "Lax"]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]])
  socket("/socket", DemoWeb.UserSocket, websocket: true, longpoll: false)

  # the JS ships inside the deps: no node, no esbuild
  plug(Plug.Static, at: "/js/phoenix", from: {:phoenix, "priv/static"}, only: ~w(phoenix.min.js))

  plug(Plug.Static,
    at: "/js/lv",
    from: {:phoenix_live_view, "priv/static"},
    only: ~w(phoenix_live_view.min.js)
  )

  # /healthz (liveness: touches no process a deploy suspends) and /readyz (Hotcode.ready?/0:
  # a new pod takes no traffic until it has caught up with its peers' patches)
  plug(Hotcode.Probes)
  plug(DemoWeb.Hit)
  plug(Plug.Parsers, parsers: [:urlencoded, :json], json_decoder: Jason)
  plug(Plug.Session, @session)
  plug(DemoWeb.Router)
end
