defmodule PulseWeb.Endpoint do
  @moduledoc "Only a websocket: `ws://127.0.0.1:4043/socket/websocket?vsn=2.0.0`."
  use Phoenix.Endpoint, otp_app: :pulse

  socket("/socket", PulseWeb.UserSocket, websocket: true, longpoll: false)
end
