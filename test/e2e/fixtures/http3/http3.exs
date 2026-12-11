# HTTP/3 through hot deploys: a real QUIC client and server (the `quic` package), in one VM.
# Run by test/e2e/http3_e2e_test.exs, or by hand: elixir test/e2e/fixtures/http3/http3.exs
# Prints "ok: ..." per step, and exits 1 on the first that fails.

Mix.install(
  [
    {:quic, "~> 3.3"},
    # what Hotcode needs on Elixir 1.17, which has no JSON module
    {:jason, "~> 1.4"},
    {:hotcode, path: Path.expand("../../../..", __DIR__)}
  ],
  config: [hotcode: [unsafe_allow_unsigned: true, allowed_prefixes: ["Web"], audience: "http3"]]
)

# the QUIC library logs every packet
Logger.configure(level: :warning)

defmodule Check do
  def that(true, what), do: IO.puts("ok: #{what}")

  def that(false, what) do
    IO.puts("FAILED: #{what}")
    System.halt(1)
  end

  def same(got, expected, what), do: that(got == expected, what <> " (#{inspect(got)})")

  def cert do
    opts = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: opts, intermediates: [], peer: opts}
    data = :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})
    {type, der} = data.server_config[:key]
    %{cert: data.server_config[:cert], key: :public_key.der_decode(type, der)}
  end

  def get(conn) do
    {:ok, id} =
      :quic_h3.request(conn, [
        {":method", "GET"},
        {":scheme", "https"},
        {":path", "/"},
        {":authority", "localhost"}
      ])

    body(conn, id, "")
  end

  defp body(conn, id, acc) do
    receive do
      {:quic_h3, ^conn, {:data, ^id, data, true}} -> acc <> data
      {:quic_h3, ^conn, {:data, ^id, data, false}} -> body(conn, id, acc <> data)
      {:quic_h3, ^conn, {:closed, why}} -> {:closed, why}
    after
      5_000 -> :timeout
    end
  end
end

defmodule ConnOwner do
  # owns a QUIC connection: the shape Hotcode.Swap must refuse
  use GenServer
  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)
  def init(nil), do: {:ok, %{conn: nil}}

  def handle_call({:adopt, conn}, _, st),
    do: {:reply, :quic.set_owner_sync(conn, self()), %{st | conn: conn}}

  def handle_info(_, st), do: {:noreply, st}
end

web = fn version ->
  """
  defmodule Web do
    def handle_request(conn, id, _method, _path, _headers) do
      :ok = :quic_h3.send_response(conn, id, 200, [])
      :ok = :quic_h3.send_data(conn, id, "v#{version} \#{Web.Counter.hit()}", true)
    end
  end

  defmodule Web.Counter do
    use Hotcode.Versioned, vsn: #{version}
    def start_link(_), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)
    def hit, do: GenServer.call(__MODULE__, :hit)
    def init(n), do: {:ok, n}
    def handle_call(:hit, _, n), do: {:reply, n + 1, n + 1}
    def upgrade(_, n), do: n + 100
    def downgrade(_, n), do: n - 100
  end
  """
end

build = fn version ->
  Hotcode.Test.build(%{"web.ex" => web.(version)}, version: "#{version}")
end

[v1, v2, v3] = Enum.map(1..3, build)
Hotcode.Test.deploy!(v1)
{:ok, _} = apply(Web.Counter, :start_link, [nil])

# a module (or an external capture), never a closure: a closure is badfun after two deploys
{:ok, _} = :quic_h3.start_server(:web, 0, Map.merge(Check.cert(), %{handler: Web}))
{:ok, port} = :quic.get_server_port(:web)

connect = fn ->
  {:ok, conn} = :quic_h3.connect("127.0.0.1", port, %{verify: :verify_none, sync: true})
  conn
end

conn = connect.()
Check.same(Check.get(conn), "v1 1", "an HTTP/3 request is answered by v1")

Hotcode.Test.deploy!(v2)
Check.same(Check.get(conn), "v2 102", "the same connection is answered by v2, state migrated")

Hotcode.Test.deploy!(v3)
Check.same(Check.get(conn), "v3 203", "the same connection is answered by v3")

Hotcode.Test.rollback!()
Check.same(Check.get(conn), "v2 104", "the same connection is answered by v2 after a rollback")

Check.same(Check.get(connect.()), "v2 105", "a new connection is accepted on the same UDP port")

{:ok, quic} = :quic.connect("127.0.0.1", port, %{verify: :verify_none, alpn: ["h3"]}, self())

receive do
  {:quic, ^quic, {:connected, _}} -> :ok
after
  5_000 -> Check.that(false, "a QUIC connection opens")
end

{:ok, sup} =
  Supervisor.start_link([%{id: :owner, start: {ConnOwner, :start_link, [nil]}}],
    strategy: :one_for_one
  )

[{:owner, owner, _, _}] = Supervisor.which_children(sup)
:ok = GenServer.call(owner, {:adopt, quic})
refused = Hotcode.Swap.child(sup, :owner)

Check.that(
  refused == {:error, {:unsafe_state, [quic_connections: [quic]]}},
  "a process that owns a QUIC connection is not swapped (#{inspect(refused)})"
)

Process.sleep(200)
Check.that(Process.alive?(quic) and Process.alive?(owner), "and its connection stays open")
