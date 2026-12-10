defmodule DemoWeb.Hit do
  @moduledoc """
  `GET /hit`, for the clients that check plain HTTP/1.1 and HTTP/2: Bandit serves both on the
  dashboard's port. A connection is a process of its own, which no deploy touches: it stays open,
  and its next request is answered by the new release.
  """
  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{path_info: ["hit"]} = conn, _) do
    protocol = if get_http_protocol(conn) == :"HTTP/2", do: :h2, else: :h1
    # the client's port tells its connections apart
    peer = get_peer_data(conn)
    client = Map.new(conn.req_headers)
    n = Demo.Tables.hit(protocol, client["x-id"], {peer.address, peer.port}, client)

    body = JSON.encode!(%{n: n, v: Demo.version(), node: node(), epoch: Demo.Tables.epoch()})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
    |> halt()
  end

  def call(conn, _), do: conn
end
