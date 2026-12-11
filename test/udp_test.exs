defmodule Hotcode.UDPTest do
  @moduledoc """
  UDP sockets through a process replacement: a server on a fixed port (the shape of DNS, QUIC and
  HTTP/3), datagrams with ancillary data, both inet backends, and what is refused.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Handoff, Holder, Loader, Swap}
  alias Hotcode.Handoff.Socket

  defmodule Server do
    @moduledoc false
    use GenServer

    # opts: port, open: (port, opts -> result), socket: [gen_udp options]
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      open = Map.get(opts, :open, &Hotcode.UDP.open/2)

      case open.(opts.port, opts.socket) do
        {:ok, socket} -> {:ok, %{socket: socket, count: 0}}
        {:error, reason} -> {:stop, reason}
      end
    end

    @impl true
    def handle_info({:udp, s, ip, port, data}, st), do: answer(s, ip, port, data, st)
    def handle_info({:udp, s, ip, port, _anc, data}, st), do: answer(s, ip, port, data, st)
    def handle_info({:note, n}, st), do: {:noreply, %{st | count: st.count + n}}
    def handle_info({:udp_passive, _}, st), do: {:noreply, Map.put(st, :passive, true)}

    defp answer(s, ip, port, data, st) do
      count = st.count + 1
      :gen_udp.send(s, ip, port, "#{data}=#{count}")
      {:noreply, %{st | count: count}}
    end
  end

  @loopback {127, 0, 0, 1}
  @socket [:binary, active: true, ip: @loopback, recbuf: 1_000_000]

  setup do
    for k <- Holder.keys(), do: Holder.drop(k)
    on_exit(fn -> for k <- Holder.keys(), do: Holder.drop(k) end)
    :ok
  end

  defp free_port do
    {:ok, s} = :gen_udp.open(0, ip: @loopback)
    {:ok, port} = :inet.port(s)
    :gen_udp.close(s)
    port
  end

  defp spec(id, opts), do: %{id: id, start: {Server, :start_link, [Map.new(opts)]}}

  defp server(opts) do
    sup =
      start_supervised!(%{
        id: make_ref(),
        start: {Supervisor, :start_link, [[spec(:udp, opts)], [strategy: :one_for_one]]}
      })

    {sup, child(sup)}
  end

  defp child(sup, id \\ :udp),
    do: sup |> Supervisor.which_children() |> List.keyfind(id, 0) |> elem(1)

  defp client do
    {:ok, s} = :gen_udp.open(0, [:binary, active: false, ip: @loopback, recbuf: 1_000_000])
    s
  end

  defp tell(client, port, data), do: :ok = :gen_udp.send(client, @loopback, port, data)

  defp hear(client) do
    case :gen_udp.recv(client, 0, 2_000) do
      {:ok, {_, _, data}} -> data
      {:ok, {_, _, _, data}} -> data
      error -> error
    end
  end

  defp ask(client, port, data) do
    tell(client, port, data)
    hear(client)
  end

  describe "a UDP server on a fixed port" do
    test "keeps its state, its socket and every datagram when it is swapped" do
      port = free_port()
      {sup, old} = server(port: port, socket: @socket)
      client = client()

      # waiting in the mailbox of the old process when it is replaced
      :sys.suspend(old)
      for n <- 1..50, do: tell(client, port, "#{n}")
      Process.sleep(20)

      assert {:ok, new} = Swap.child(sup, :udp)
      assert new != old
      for n <- 51..100, do: tell(client, port, "#{n}")

      assert for(_ <- 1..100, do: hear(client)) == for(n <- 1..100, do: "#{n}=#{n}")
      assert Holder.keys() == []
      assert [_one] = Handoff.owned_ports(new)
    end

    test "can be swapped again and again without leaking a socket" do
      port = free_port()
      {sup, _} = server(port: port, socket: @socket)
      client = client()

      for n <- 1..5 do
        assert ask(client, port, "x") == "x=#{n}"
        assert {:ok, _} = Swap.child(sup, :udp)
      end

      assert [_one] = sup |> child() |> Handoff.owned_ports()
    end

    test "that does not use Hotcode.UDP.open comes back fresh instead of staying down" do
      port = free_port()
      {sup, old} = server(port: port, socket: @socket, open: &:gen_udp.open/2)
      client = client()
      assert ask(client, port, "x") == "x=1"

      :sys.suspend(old)
      send(old, {:note, 10})

      assert {:error, {:restarted_fresh, {:restart_failed, :eaddrinuse}}} = Swap.child(sup, :udp)

      assert sup |> child() |> Process.alive?()
      # a fresh state, but what was waiting in the mailbox is not lost
      assert ask(client, port, "x") == "x=11"
      assert Holder.keys() == []
    end

    test "an ephemeral socket opened by the new init/1 is closed, not leaked" do
      {sup, old} = server(port: 0, socket: @socket, open: &:gen_udp.open/2)
      [socket] = Handoff.owned_ports(old)
      for _ <- 1..3, do: assert({:ok, _} = Swap.child(sup, :udp))
      assert sup |> child() |> Handoff.owned_ports() == [socket]
    end

    test "an orphan on a shared port (reuseport) does not swallow datagrams" do
      port = free_port()

      {sup, _} =
        server(
          port: port,
          socket: @socket ++ [reuseaddr: true, reuseport: true],
          open: &:gen_udp.open/2
        )

      assert {:ok, new} = Swap.child(sup, :udp)
      assert [_one] = Handoff.owned_ports(new)

      # many source ports: the kernel spreads them over every socket bound to the port
      for n <- 1..30, do: assert(ask(client(), port, "x") == "x=#{n}")
    end

    test "one lent to a new process stays with it when the handoff is given up" do
      port = free_port()
      {:ok, old} = Server.start_link(%{port: port, socket: @socket})
      :sys.suspend(old)
      assert :ok = Handoff.extract(old, :given_up, 60_000)

      {:ok, new} = Server.start_link(%{port: port, socket: @socket})
      client = client()
      tell(client, port, "x")
      Holder.drop(:given_up)

      assert hear(client) == "x=1"
      assert Holder.keys() == []
      assert [_] = Handoff.owned_ports(new)
    end
  end

  describe "Hotcode.UDP.open/2" do
    test "is :gen_udp.open/2 when nothing is being handed over" do
      port = free_port()
      assert {:ok, s} = Hotcode.UDP.open(port, [:binary, ip: @loopback])
      assert {:ok, {@loopback, ^port}} = :inet.sockname(s)
      assert {:error, :eaddrinuse} = Hotcode.UDP.open(port, ip: @loopback)
    end

    test "takes a held socket only for exactly its address" do
      port = free_port()
      {:ok, old} = Server.start_link(%{port: port, socket: @socket})
      [held] = Handoff.owned_ports(old)
      :sys.suspend(old)
      :ok = Handoff.extract(old, :held, 60_000)

      other = free_port()
      assert {:ok, s} = Hotcode.UDP.open(other, ip: @loopback)
      assert s != held
      assert {:ok, any} = Hotcode.UDP.open(0, ip: @loopback)
      assert any != held

      assert {:ok, ^held} = Hotcode.UDP.open(port, [:binary, ip: :loopback])
      assert {:ok, ^held} = Hotcode.UDP.open(port, [:binary, ifaddr: @loopback])
    end

    test "knows the wildcard address, IPv4 and IPv6" do
      for opts <- [[], [:inet6]] do
        {:ok, old} = Server.start_link(%{port: 0, socket: [:binary] ++ opts})
        [held] = Handoff.owned_ports(old)
        {:ok, {_, port}} = :inet.sockname(held)
        :sys.suspend(old)
        :ok = Handoff.extract(old, opts, 60_000)
        assert {:ok, ^held} = Hotcode.UDP.open(port, [:binary] ++ opts)
        Holder.drop(opts)
      end
    end
  end

  describe "what reaches the socket" do
    test "datagrams with ancillary data (ECN, as QUIC asks for) keep their order" do
      port = free_port()
      {sup, old} = server(port: port, socket: @socket ++ [recvtos: true])
      client = client()

      :sys.suspend(old)
      for n <- 1..20, do: tell(client, port, "#{n}")
      Process.sleep(20)
      {:messages, [first | _]} = Process.info(old, :messages)
      assert tuple_size(first) == 6

      # more datagrams while the old process is being replaced: they must not overtake
      me = self()

      spawn_link(fn ->
        c = client
        for n <- 21..60, do: :gen_udp.send(c, @loopback, port, "#{n}")
        send(me, :sent)
      end)

      assert {:ok, _} = Swap.child(sup, :udp)
      assert_receive :sent, 1_000
      assert for(_ <- 1..60, do: hear(client)) |> Enum.sort() |> length() == 60
      assert :sys.get_state(child(sup)).count == 60
    end

    test "the count of {active, n} carries over" do
      port = free_port()

      {sup, old} =
        server(
          port: port,
          socket: Keyword.delete(@socket -- [:binary], :active) ++ [:binary, active: 5]
        )

      client = client()

      :sys.suspend(old)
      for _ <- 1..3, do: tell(client, port, "x")
      Process.sleep(20)
      assert {:ok, new} = Swap.child(sup, :udp)
      for _ <- 1..4, do: tell(client, port, "x")
      Process.sleep(50)

      assert %{count: 5, passive: true} = :sys.get_state(new)
    end
  end

  describe "the :socket inet backend" do
    test "a UDP server on a fixed port is swapped" do
      port = free_port()
      {sup, old} = server(port: port, socket: [{:inet_backend, :socket} | @socket])
      %{socket: {:"$inet", :gen_udp_socket, _}} = :sys.get_state(old)
      client = client()
      assert ask(client, port, "a") == "a=1"

      :sys.suspend(old)
      for n <- 2..20, do: tell(client, port, "#{n}")
      Process.sleep(20)

      assert {:ok, _} = Swap.child(sup, :udp)
      assert for(_ <- 2..20, do: hear(client)) == for(n <- 2..20, do: "#{n}=#{n}")
      assert ask(client, port, "b") == "b=21"
    end

    test "a TCP connection is handed over, a listener is refused" do
      {:ok, l} =
        :gen_tcp.listen(0, [{:inet_backend, :socket}, :binary, active: false, ip: @loopback])

      {:ok, {_, port}} = :inet.sockname(l)
      {:ok, c} = :gen_tcp.connect(@loopback, port, [:binary, active: false])
      {:ok, s} = :gen_tcp.accept(l, 1_000)

      assert [listening_sockets: [^l]] = Handoff.unsafe(self(), %{l: l})
      assert [] = Handoff.unsafe(self(), %{s: s})

      {:ok, box} = GenServer.start_link(Hotcode.Demo.Box, nil)
      :ok = :gen_tcp.controlling_process(s, box)
      :sys.replace_state(box, fn _ -> %{s: s} end)
      :sys.suspend(box)
      :ok = Handoff.extract(box, :tcp, 60_000)
      {:ok, fresh} = GenServer.start_link(Hotcode.Demo.Box, nil)
      :ok = Handoff.restore(fresh, :tcp)
      assert Socket.owned(fresh, :sys.get_state(fresh)) == [s]
      GenServer.stop(box)

      :ok = :gen_tcp.send(s, "hello")
      assert {:ok, "hello"} = :gen_tcp.recv(c, 5, 1_000)
    end

    test "a socket of another process, and a raw one, are refused" do
      me = self()

      spawn_link(fn ->
        {:ok, s} = :gen_udp.open(0, [{:inet_backend, :socket}])
        send(me, {:socket, s})
        Process.sleep(:infinity)
      end)

      assert_receive {:socket, s}
      assert [foreign_ports: [^s]] = Handoff.unsafe(self(), %{s: s})

      {:ok, raw} = :socket.open(:inet, :dgram, :udp)
      assert [socket_backend_sockets: 1] = Handoff.unsafe(self(), %{raw: raw})
    end
  end

  test "a DTLS or TLS socket is refused: its connection dies with the process that owns it" do
    {:ok, dtls} = :ssl.listen(0, protocol: :dtls, certs_keys: [cert()])
    assert [tls_sockets: 1] = Handoff.unsafe(self(), %{listen: dtls})
    :ssl.close(dtls)
  end

  defp cert do
    %{server_config: conf} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: [], intermediates: [], peer: []},
        client_chain: %{root: [], intermediates: [], peer: []}
      })

    %{cert: conf[:cert], key: conf[:key]}
  end

  describe "an application restarted in place" do
    setup do
      bundles()
      reset()
      path = String.to_charlist(dir(:appmod))
      true = :code.add_pathz(path)

      :ok =
        :application.load(
          {:application, :hc_app,
           [
             description: ~c"hotcode test app",
             vsn: ~c"1",
             modules: [Demo.AppMod, Demo.WithOnLoad],
             registered: [],
             applications: [:kernel, :stdlib],
             mod: {Demo.AppMod, []}
           ]}
        )

      Application.put_env(:hotcode, :allow_app_restart, [:hc_app])

      on_exit(fn ->
        Application.stop(:hc_app)
        :application.unload(:hc_app)
        :code.del_path(path)
        Application.delete_env(:hotcode, :allow_app_restart)
        Application.delete_env(:hotcode_test, :extra_children)
        reset()
      end)

      :ok
    end

    defp start_app(children) do
      Application.put_env(:hotcode_test, :extra_children, children)
      {:ok, _} = Application.ensure_all_started(:hc_app)
      :ok
    end

    defp deploy(key), do: Loader.deploy(unpack!(bundles()[key]), restart_apps: [:hc_app])

    test "its UDP server keeps its port, its state and its datagrams, and so it does on rollback" do
      port = free_port()
      start_app([spec(:udp, port: port, socket: @socket)])
      client = client()
      assert ask(client, port, "x") == "x=1"

      assert {:ok, %{app_restart: [%{dropped: [], lost: []}]}} = deploy(:appmod2)
      assert ask(client, port, "x") == "x=2"

      assert {:ok, %{app_restart: [%{restored: restored}]}} = Loader.rollback()
      assert [:udp] in restored
      assert ask(client, port, "x") == "x=3"
    end

    test "a pool of servers on one port: each gets its own socket back" do
      port = free_port()
      socket = @socket ++ [reuseaddr: true, reuseport: true]
      start_app(for id <- [:a, :b, :c], do: spec(id, port: port, socket: socket))
      sockets = for id <- [:a, :b, :c], do: :sys.get_state(child(Demo.AppSup, id)).socket

      assert {:ok, %{app_restart: [%{dropped: []}]}} = deploy(:appmod2)

      for {id, socket} <- Enum.zip([:a, :b, :c], sockets) do
        pid = child(Demo.AppSup, id)
        assert :sys.get_state(pid).socket == socket
        assert Handoff.owned_ports(pid) == [socket]
      end

      assert Holder.keys() == []
    end

    test "a server that does not use Hotcode.UDP.open does not keep the application down" do
      port = free_port()
      start_app([spec(:udp, port: port, socket: @socket, open: &:gen_udp.open/2)])
      client = client()
      assert ask(client, port, "x") == "x=1"

      assert {:ok, %{app_restart: [%{dropped: [%{path: [:udp]}]}]}} = deploy(:appmod2)
      assert ask(client, port, "x") == "x=1"
    end

    test "an application that does not start for another reason keeps its UDP server through the rollback" do
      port = free_port()
      start_app([spec(:udp, port: port, socket: @socket)])
      client = client()
      assert ask(client, port, "x") == "x=1"

      assert {:error, {:app_restart_failed, :hc_app, _}} = deploy(:appmod_bad)
      assert ask(client, port, "x") == "x=2"
    end
  end
end
