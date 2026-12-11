defmodule Demo.H3 do
  @moduledoc """
  An HTTP/3 server (QUIC, the pure Erlang `quic` package) on UDP port 4433.

  The library runs a process per connection, in its own application, and a deploy does not touch
  them: a client's connection stays, and its next request is answered by the new release.

  The handler is a MODULE. A closure would be kept by every open connection, and fail with
  `badfun` after the second deploy.
  """
  use GenServer

  @port 4433

  def port, do: @port
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    case :quic_h3.start_server(__MODULE__, @port, Map.put(certificate(), :handler, __MODULE__)) do
      {:ok, _} -> {:ok, nil}
      # this process was restarted; the listener belongs to the :quic application and is still up
      {:error, {:already_started, _}} -> {:ok, nil}
      {:error, reason} -> {:stop, reason}
    end
  end

  @doc "Called by the library for every request, in a process of its own."
  def handle_request(conn, stream, _method, _path, headers) do
    client = Map.new(headers, fn h -> {elem(h, 0), elem(h, 1)} end)
    n = Demo.Tables.hit(:h3, client["x-id"], inspect(conn), client)

    body =
      JSON.encode!(%{n: n, v: Demo.version(), node: node(), epoch: Demo.Tables.epoch()})

    with :ok <- :quic_h3.send_response(conn, stream, 200, [{"content-type", "application/json"}]),
         do: :quic_h3.send_data(conn, stream, body, true)
  end

  # Self-signed, made at boot: the demo's clients do not verify it. Use a real one.
  defp certificate do
    opts = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: opts, intermediates: [], peer: opts}
    made = :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})
    {type, der} = made.server_config[:key]
    %{cert: made.server_config[:cert], key: :public_key.der_decode(type, der)}
  end
end
