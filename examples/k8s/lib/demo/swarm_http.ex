defmodule Demo.Swarm.Http do
  @moduledoc """
  A client that holds ONE HTTP/1.1 (keep-alive) or HTTP/2 connection open and sends two requests
  a second on it. The same checks as `Demo.Swarm.H3`: a connection that closes or stops answering
  is a drop, a count that is not one more than the last is an error.
  """

  @doc "`protocol`: `:http1` or `:http2`."
  def client(protocol, cfg, id) do
    Process.sleep(:rand.uniform(2_000))
    loop(protocol, cfg, %{id: id, drops: 0, errors: 0, epoch: nil})
  end

  defp loop(protocol, cfg, st) do
    # HTTP/2 without TLS: the client says so from the start ("prior knowledge")
    opts = [protocols: [protocol], mode: :passive, transport_opts: [timeout: 3_000]]

    case Mint.HTTP.connect(:http, cfg[:host], cfg[:port], opts) do
      {:ok, conn} ->
        st = requests(conn, st, 0)
        Process.sleep(500)
        loop(protocol, cfg, %{st | drops: st.drops + 1})

      # never got in (the server is not up yet): not a drop
      {:error, _} ->
        Process.sleep(1_000)
        loop(protocol, cfg, st)
    end
  end

  defp requests(conn, st, n) do
    Process.sleep(400 + :rand.uniform(200))

    headers = [{"x-id", st.id}, {"x-drops", "#{st.drops}"}, {"x-errors", "#{st.errors}"}]

    with {:ok, conn, ref} <- Mint.HTTP.request(conn, "GET", "/hit", headers, nil),
         {:ok, conn, body} <- await(conn, ref, ""),
         {:ok, %{"n" => got} = reply} <- JSON.decode(body) do
      st = if got == n + 1, do: st, else: %{st | errors: st.errors + 1}
      requests(conn, Demo.Swarm.Udp.epoch(st, reply["epoch"]), got)
    else
      failed ->
        with {:error, conn, _} <- failed, do: Mint.HTTP.close(conn)
        st
    end
  end

  defp await(conn, ref, body) do
    with {:ok, conn, responses} <- Mint.HTTP.recv(conn, 0, 3_000) do
      body = for {:data, ^ref, data} <- responses, into: body, do: data
      if {:done, ref} in responses, do: {:ok, conn, body}, else: await(conn, ref, body)
    else
      {:error, conn, reason, _} -> {:error, conn, reason}
    end
  end
end
