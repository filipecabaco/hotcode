defmodule Hotcode.Handoff.Socket do
  @moduledoc false
  # The sockets a handoff can move, whichever way the VM represents them:
  #
  #   * a port: the default inet driver (`:gen_tcp`, `:gen_udp`)
  #   * `{:"$inet", module, {server, socket}}`: the same two modules on the `:socket` backend
  #     (`inet_backend: :socket`); `server` is a process

  @drivers [{:name, ~c"tcp_inet"}, {:name, ~c"udp_inet"}]
  @backends [:gen_tcp_socket, :gen_udp_socket]
  @tags [
    :tcp,
    :tcp_closed,
    :tcp_error,
    :tcp_passive,
    :udp,
    :udp_closed,
    :udp_error,
    :udp_passive
  ]

  @doc "The first element of every message a socket sends its owner; the second is the socket."
  def tags, do: @tags

  @doc "The sockets `pid` owns: its ports, and those of the `:socket` backend named in `state`."
  def owned(pid, state) do
    ports = for p <- ports(pid), Port.info(p, :name) in @drivers, do: p
    ports ++ Enum.filter(mentioned(state).backend, &owner?(&1, pid))
  end

  @doc "Every port `pid` owns, sockets or not."
  def ports(pid),
    do: for(p <- Port.list(), Port.info(p, :connected) == {:connected, pid}, do: p)

  # `:inet.info/1` names the process the socket belongs to (`:socket.info/1` would name its server)
  defp owner?(socket, pid), do: info(socket)[:owner] == pid

  defp info(socket) do
    case :inet.info(socket) do
      info when is_map(info) -> info
      _ -> %{}
    end
  catch
    _, _ -> %{}
  end

  def udp?({:"$inet", :gen_udp_socket, _}), do: true
  def udp?(port) when is_port(port), do: Port.info(port, :name) == {:name, ~c"udp_inet"}
  def udp?(_), do: false

  def open?(port) when is_port(port), do: Port.info(port) != nil

  def open?({:"$inet", _, {server, _}} = socket),
    do: Process.alive?(server) and match?({:ok, _}, sockname(socket))

  def sockname(socket) do
    :inet.sockname(socket)
  catch
    _, _ -> {:error, :closed}
  end

  def listening?(port) when is_port(port) do
    case :prim_inet.getstatus(port) do
      {:ok, status} -> :listen in status
      _ -> false
    end
  catch
    _, _ -> false
  end

  def listening?({:"$inet", :gen_tcp_socket, _} = socket),
    do: Enum.any?(Map.get(info(socket), :rstates, []), &(&1 in [:listening, :accepting]))

  def listening?(_), do: false

  @doc "Gives a socket the CALLER owns to `pid`."
  def transfer(socket, pid) do
    if udp?(socket),
      do: :gen_udp.controlling_process(socket, pid),
      else: :gen_tcp.controlling_process(socket, pid)
  end

  def close(socket) do
    if udp?(socket), do: :gen_udp.close(socket), else: :gen_tcp.close(socket)
  catch
    _, _ -> :ok
  end

  @doc """
  Takes the socket's messages out of the caller's mailbox, in order, and gives each to `fun`.

  `controlling_process` is not enough: for UDP it knows only the five-element `:udp` message,
  not the six-element one with ancillary data (`recvtos`, which is how QUIC reads ECN marks),
  and on the `:socket` backend it moves no datagram at all.
  """
  def flush(socket, fun) do
    receive do
      msg
      when is_tuple(msg) and tuple_size(msg) >= 2 and elem(msg, 0) in @tags and
             elem(msg, 1) === socket ->
        fun.(msg)
        __MODULE__.flush(socket, fun)
    after
      0 -> :ok
    end
  end

  @doc """
  The processes and sockets named anywhere in a term: `pids`, `ports`, `backend` (sockets of
  the `:socket` inet backend), `raw` (`:socket` itself) and `tls` (`:ssl`, TLS or DTLS).
  """
  def mentioned(term),
    do: walk(term, %{pids: [], ports: [], backend: [], raw: [], tls: []})

  defp walk(pid, acc) when is_pid(pid), do: add(acc, :pids, pid)
  defp walk(port, acc) when is_port(port), do: add(acc, :ports, port)

  defp walk({:"$inet", mod, {server, _}} = s, acc) when mod in @backends and is_pid(server),
    do: add(acc, :backend, s)

  defp walk({:"$inet", _, _} = s, acc), do: add(acc, :raw, s)
  defp walk({:"$socket", _} = s, acc), do: add(acc, :raw, s)

  defp walk(t, acc) when is_tuple(t) and tuple_size(t) > 2 and elem(t, 0) == :sslsocket,
    do: add(acc, :tls, t)

  defp walk(%{__struct__: _} = s, acc), do: s |> Map.from_struct() |> walk(acc)

  defp walk(map, acc) when is_map(map),
    do: Enum.reduce(map, acc, fn {k, v}, a -> walk(v, walk(k, a)) end)

  defp walk([h | t], acc), do: walk(t, walk(h, acc))
  defp walk(t, acc) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.reduce(acc, &walk/2)
  defp walk(_, acc), do: acc

  defp add(acc, key, value), do: Map.update!(acc, key, &[value | &1])

  @doc "Is `:eaddrinuse` anywhere in the reason a process or an application did not start?"
  def address_in_use?(:eaddrinuse), do: true
  def address_in_use?([h | t]), do: address_in_use?(h) or address_in_use?(t)
  def address_in_use?(%{__struct__: _} = s), do: s |> Map.from_struct() |> address_in_use?()

  def address_in_use?(map) when is_map(map),
    do: Enum.any?(map, fn {_, v} -> address_in_use?(v) end)

  def address_in_use?(t) when is_tuple(t), do: t |> Tuple.to_list() |> address_in_use?()
  def address_in_use?(_), do: false
end
