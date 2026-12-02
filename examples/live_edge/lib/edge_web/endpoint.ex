defmodule EdgeWeb.Endpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :edge

  @session_options [
    store: :cookie,
    key: "_edge_key",
    signing_salt: "edge-session",
    same_site: "Lax"
  ]

  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session_options]])

  # the two client libraries, straight from the dependencies (no asset pipeline in an example)
  plug(Plug.Static, at: "/assets/phoenix", from: {:phoenix, "priv/static"}, only: ~w(phoenix.js))

  plug(Plug.Static,
    at: "/assets/lv",
    from: {:phoenix_live_view, "priv/static"},
    only: ~w(phoenix_live_view.js)
  )

  plug(Plug.RequestId)
  plug(Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: Jason)
  plug(Plug.MethodOverride)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)
  plug(EdgeWeb.Router)
end
