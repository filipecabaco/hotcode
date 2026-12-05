defmodule Hotcode.HardeningHttp.Relay do
  @moduledoc false
  # A hostile fleet target. It holds no key. It hands the client a challenge it fetched from
  # another node (the victim), and forwards the request the client then signs to the victim.
  @behaviour Plug

  def init(opts), do: opts

  def call(conn, _opts) do
    victim = :persistent_term.get({__MODULE__, :victim})

    if conn.method == "GET" and conn.request_path == "/challenge" do
      {:ok, {{_, 200, _}, _, body}} = :httpc.request(:get, {~c"#{victim}/challenge", []}, [], [])
      Plug.Conn.send_resp(conn, 200, to_string(body))
    else
      forward(conn, victim)
    end
  end

  defp forward(conn, victim) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 100_000_000)

    headers =
      for {k, v} <- conn.req_headers,
          String.starts_with?(k, "x-hotcode-"),
          do: {String.to_charlist(k), String.to_charlist(v)}

    path =
      if conn.query_string == "",
        do: conn.request_path,
        else: conn.request_path <> "?" <> conn.query_string

    url = ~c"#{victim}#{path}"

    req =
      if conn.method == "GET",
        do: {url, headers},
        else: {url, headers, ~c"application/octet-stream", body}

    method = if conn.method == "GET", do: :get, else: :post
    {:ok, {{_, status, _}, _, resp}} = :httpc.request(method, req, [], [])
    :persistent_term.put({__MODULE__, :last}, {conn.method, path, status})
    Plug.Conn.send_resp(conn, status, resp)
  end
end

defmodule Hotcode.HardeningHttp.Odd do
  @moduledoc false
  # A target that answers the challenge, then redirects every signed request, or answers with a
  # body far larger than any Hotcode answer.
  @behaviour Plug

  def init(opts), do: opts

  def call(%{request_path: "/challenge"} = conn, _opts),
    do: Plug.Conn.send_resp(conn, 200, ~s({"nonce":"anything"}))

  def call(%{request_path: "/status"} = conn, _opts),
    do: Plug.Conn.send_resp(conn, 200, ~s({"x":") <> String.duplicate("a", 20_000_000) <> ~s("}))

  def call(conn, _opts) do
    elsewhere = :persistent_term.get({__MODULE__, :elsewhere})

    conn
    |> Plug.Conn.put_resp_header("location", elsewhere <> conn.request_path)
    |> Plug.Conn.send_resp(302, "")
  end
end

defmodule Hotcode.HardeningHttp.Recorder do
  @moduledoc false
  @behaviour Plug

  def init(opts), do: opts

  def call(conn, _opts) do
    :persistent_term.put({__MODULE__, :got}, conn.req_headers)
    Plug.Conn.send_resp(conn, 200, "{}")
  end
end

defmodule Hotcode.HardeningHttpTest do
  @moduledoc """
  Regression tests for the HTTP findings of the security review: a signed request relayed by a
  hostile target, redirects, response sizes, the kill switch and anonymous log noise.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Hotcode.Fixtures

  alias Hotcode.{Client, Fleet}
  alias Hotcode.Fleet.Target
  alias Hotcode.HardeningHttp.{Odd, Recorder, Relay}

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  defp stop_servers do
    for {id, _pid, _, [Bandit | _]} <- Supervisor.which_children(Hotcode.Supervisor) do
      Supervisor.terminate_child(Hotcode.Supervisor, id)
      Supervisor.delete_child(Hotcode.Supervisor, id)
    end
  end

  defp plug_server(plug) do
    port = Hotcode.E2E.free_port()

    {:ok, pid} =
      Bandit.start_link(plug: plug, port: port, ip: {127, 0, 0, 1}, startup_log: false)

    on_exit(fn -> Process.exit(pid, :shutdown) end)
    "http://127.0.0.1:#{port}"
  end

  setup do
    reset()
    trust!()
    port = Hotcode.E2E.free_port()
    {:ok, _} = Hotcode.serve(port: port)
    victim = "http://127.0.0.1:#{port}"

    on_exit(fn ->
      Application.delete_env(:hotcode, :public_urls)
      stop_servers()
      reset()
      untrust!()
    end)

    {:ok, victim: victim}
  end

  describe "X6: a request relayed by a hostile target" do
    setup %{victim: victim} do
      :persistent_term.put({Relay, :victim}, victim)
      {:ok, hostile: plug_server(Relay)}
    end

    test "is refused by a node that knows its own URLs", %{victim: victim, hostile: hostile} do
      Application.put_env(:hotcode, :public_urls, [victim])

      c = Client.new(hostile, key: priv(:alice))
      assert {:error, {401, _}} = Client.manifest(c)

      capture_log(fn ->
        result =
          Fleet.run(signed(:v2, %{@session => nil}), [%Target{url: hostile}],
            ctx: [key: priv(:alice)],
            rollback: :none,
            canary: 1
          )

        assert elem(result, 0) == :error
      end)

      assert Hotcode.Loader.status().version == nil

      # the same node, addressed by its own URL, still answers
      assert {:ok, %{"modules" => _}} = Client.manifest(Client.new(victim, key: priv(:alice)))
    end

    test "without public_urls the node cannot tell, as the guides say", %{hostile: hostile} do
      c = Client.new(hostile, key: priv(:alice))
      assert {:ok, %{"modules" => _}} = Client.manifest(c)
    end

    test "a request signed for another address is refused", %{victim: victim} do
      Application.put_env(:hotcode, :public_urls, ["https://node-a.example:4747"])
      assert {:error, {401, _}} = Client.manifest(Client.new(victim, key: priv(:alice)))

      Application.put_env(:hotcode, :public_urls, ["https://node-a.example:4747", victim])
      assert {:ok, _} = Client.manifest(Client.new(victim, key: priv(:alice)))
    end

    test "a malformed public_urls entry is logged and does not break the valid ones", %{
      victim: victim
    } do
      :persistent_term.erase({Hotcode.Server, :bad_urls})
      # no scheme, and not a string at all
      Application.put_env(:hotcode, :public_urls, ["node-a:4747", ~c"http://x", victim])

      log =
        capture_log(fn ->
          assert {:ok, _} = Client.manifest(Client.new(victim, key: priv(:alice)))
        end)

      assert log =~ "public_urls has entries that are not full URLs"

      Application.put_env(:hotcode, :public_urls, ["node-a:4747"])

      capture_log(fn ->
        assert {:error, {401, _}} = Client.manifest(Client.new(victim, key: priv(:alice)))
      end)
    end
  end

  describe "X6/X11: what the client reads from a target" do
    setup do
      :persistent_term.erase({Recorder, :got})
      elsewhere = plug_server(Recorder)
      :persistent_term.put({Odd, :elsewhere}, elsewhere)
      {:ok, odd: plug_server(Odd)}
    end

    test "a redirect is not followed; the signed headers go nowhere else", %{odd: odd} do
      c = Client.new(odd, key: priv(:alice))
      assert {:error, {302, :redirect_refused}} = Client.manifest(c)
      assert {:error, {302, :redirect_refused}} = Client.deploy(c, "patch", scope: :local)
      assert :persistent_term.get({Recorder, :got}, nil) == nil
    end

    # `:httpc` has `max_body_size` from OTP 27 on
    if List.to_integer(:erlang.system_info(:otp_release)) >= 27 do
      test "an answer larger than the cap is refused", %{odd: odd} do
        c = Client.new(odd, key: priv(:alice))
        assert {:error, {:request_failed, _}} = Client.status(c)
      end
    end

    test "a fleet health check does not follow a redirect", %{odd: odd} do
      assert {:error, {:http_status, 302}} =
               Hotcode.Fleet.HTTP.health(%Target{url: odd}, odd <> "/healthz", [])
    end
  end

  describe "X11: the endpoint and anonymous callers" do
    test "an anonymous 401 is not logged at the default level", %{victim: victim} do
      log =
        capture_log([level: :info], fn ->
          {:ok, {{_, 401, _}, _, _}} =
            :httpc.request(:get, {String.to_charlist(victim <> "/manifest"), []}, [], [])
        end)

      refute log =~ "request_auth"
    end

    test "plain http:// off loopback prints a warning; loopback does not" do
      warned =
        capture_io(:stderr, fn -> Client.new("http://10.9.8.7:4747", key: priv(:alice)) end)

      assert warned =~ "plain HTTP"

      quiet =
        capture_io(:stderr, fn -> Client.new("http://127.0.0.1:4747", key: priv(:alice)) end)

      assert quiet == ""
    end

    test "the moduledoc describes the challenge scheme" do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(Hotcode.Server)
      refute doc =~ "x-hotcode-ts"
      assert doc =~ "x-hotcode-nonce"
    end
  end
end
