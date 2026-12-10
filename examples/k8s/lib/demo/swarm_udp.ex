defmodule Demo.Swarm.H3 do
  @moduledoc """
  A client that holds ONE HTTP/3 connection open and sends two requests a second on it. The
  server counts the requests of each connection: a reply whose count is not one more than the last
  is an error, and a connection that closes or stops answering is a drop.
  """

  def client(cfg, id) do
    # a connection is linked to the process that opened it
    Process.flag(:trap_exit, true)
    Process.sleep(:rand.uniform(2_000))
    loop(cfg, %{id: id, drops: 0, errors: 0, epoch: nil})
  end

  defp loop(cfg, st) do
    case :quic_h3.connect(cfg[:host], Demo.H3.port(), %{verify: :verify_none, sync: true}) do
      {:ok, conn} ->
        st = requests(conn, st, 0)
        close(conn)
        Process.sleep(500)
        flush()
        loop(cfg, %{st | drops: st.drops + 1})

      # never got in (the server is not up yet): not a drop
      {:error, _} ->
        flush()
        Process.sleep(1_000)
        loop(cfg, st)
    end
  end

  defp requests(conn, st, n) do
    Process.sleep(400 + :rand.uniform(200))

    with {:ok, stream} <- request(conn, headers(st)),
         {:ok, body} <- await(conn, stream, ""),
         {:ok, %{"n" => got} = reply} <- JSON.decode(body) do
      st = if got == n + 1, do: st, else: %{st | errors: st.errors + 1}
      requests(conn, Demo.Swarm.Udp.epoch(st, reply["epoch"]), got)
    else
      _ -> st
    end
  end

  defp request(conn, headers) do
    :quic_h3.request(conn, headers)
  catch
    :exit, why -> {:error, why}
  end

  defp headers(st) do
    [
      {":method", "GET"},
      {":scheme", "https"},
      {":path", "/"},
      {":authority", "demo"},
      {"x-id", st.id},
      {"x-drops", "#{st.drops}"},
      {"x-errors", "#{st.errors}"}
    ]
  end

  defp await(conn, stream, acc) do
    receive do
      {:quic_h3, ^conn, {:data, ^stream, data, true}} -> {:ok, acc <> data}
      {:quic_h3, ^conn, {:data, ^stream, data, false}} -> await(conn, stream, acc <> data)
      {:quic_h3, ^conn, {:closed, why}} -> {:error, why}
      {:EXIT, ^conn, why} -> {:error, why}
      {:quic_h3, _, _} -> await(conn, stream, acc)
    after
      # QUIC retransmits: no answer in this long means the server is gone
      3_000 -> {:error, :timeout}
    end
  end

  # it may be dead already; a client that crashed here would start again with no drops to report
  defp close(conn) do
    :quic_h3.close(conn)
  catch
    :exit, _ -> :ok
  end

  defp flush do
    receive do
      {:quic_h3, _, _} -> flush()
      {:EXIT, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end

defmodule Demo.Swarm.Udp do
  @moduledoc """
  A device: one datagram twice a second, always from the same port. No retransmission: no answer
  within a second is a lost datagram. The server keeps each device's count in its process, so a
  count that goes back means a deploy lost the server's state.
  """

  def client(cfg, id) do
    Process.sleep(:rand.uniform(2_000))
    open(cfg, %{id: id, drops: 0, errors: 0, lost: 0, epoch: nil, seq: 0, n: 0, node: nil})
  end

  defp open(cfg, st) do
    with {:ok, ip} <- :inet.getaddr(String.to_charlist(cfg[:host]), :inet),
         {:ok, socket} <- :gen_udp.open(0, [:binary, active: false]) do
      st = send_loop(socket, ip, st, 0)
      :gen_udp.close(socket)
      open(cfg, st)
    else
      _ ->
        Process.sleep(1_000)
        open(cfg, st)
    end
  end

  # several in a row unanswered: look the server up again, from a new port
  defp send_loop(_socket, _ip, st, 5 = _unanswered), do: st

  defp send_loop(socket, ip, st, unanswered) do
    Process.sleep(400 + :rand.uniform(200))
    st = %{st | seq: st.seq + 1}

    datagram =
      st |> Map.take([:id, :seq, :drops, :errors, :lost]) |> JSON.encode!()

    :gen_udp.send(socket, ip, Demo.Udp.port(), datagram)

    case await(socket, st.seq) do
      {:ok, reply} -> send_loop(socket, ip, st |> heard(reply) |> epoch(reply["epoch"]), 0)
      # before the first answer ever, the server is not up yet
      :lost when st.node == nil -> send_loop(socket, ip, st, unanswered + 1)
      :lost -> send_loop(socket, ip, %{st | lost: st.lost + 1}, unanswered + 1)
    end
  end

  defp heard(st, %{"n" => n, "node" => node}) do
    cond do
      # another pod answers: this one's is gone, and so is its count
      st.node not in [nil, node] -> %{st | node: node, n: n, drops: st.drops + 1}
      n <= st.n -> %{st | n: n, errors: st.errors + 1}
      true -> %{st | node: node, n: n}
    end
  end

  # answers to earlier datagrams, already counted as lost, are skipped
  defp await(socket, seq) do
    with {:ok, {_, _, data}} <- :gen_udp.recv(socket, 0, 1_000),
         {:ok, reply} <- JSON.decode(data) do
      if reply["seq"] == seq, do: {:ok, reply}, else: await(socket, seq)
    else
      _ -> :lost
    end
  end

  @doc "Zeroes a client's counters when a reply carries a newer reset epoch (`Demo.Tables`)."
  def epoch(%{epoch: nil} = st, e), do: %{st | epoch: e}

  def epoch(%{epoch: old} = st, e) when is_integer(e) and e > old do
    st = %{st | epoch: e, drops: 0, errors: 0}
    if Map.has_key?(st, :lost), do: %{st | lost: 0}, else: st
  end

  def epoch(st, _), do: st
end
