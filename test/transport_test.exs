defmodule Hotcode.TransportTest do
  @moduledoc """
  `Hotcode.Client` against a real node over both transports: signed HTTP and Erlang
  distribution. The same envelope, the same outcomes, whichever way it travels.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Client, Envelope, Loader}

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  describe "over HTTP (in this VM)" do
    # a port of our own: a fixed one collides with a concurrent run on the same machine
    setup do
      reset()
      trust!()
      port = Hotcode.E2E.free_port()
      {:ok, pid} = Hotcode.serve(port: port)

      on_exit(fn ->
        for {id, ^pid, _, _} <- Supervisor.which_children(Hotcode.Supervisor) do
          Supervisor.terminate_child(Hotcode.Supervisor, id)
          Supervisor.delete_child(Hotcode.Supervisor, id)
        end

        reset()
        untrust!()
      end)

      {:ok, client: Client.new("http://127.0.0.1:#{port}", key: priv(:alice))}
    end

    defp v2, do: signed(:v2, %{@session => nil})

    test "manifest and status describe the node to a trusted key", %{client: c} do
      assert {:ok, %{"audience" => "test", "modules" => _}} = Client.manifest(c)
      assert {:ok, %{"nodes" => nodes}} = Client.status(c)
      assert [{_node, %{"accepting" => true}}] = Enum.to_list(nodes)
    end

    test "plan shows what a deploy would do and changes nothing", %{client: c} do
      assert {:ok, plan} = Client.plan(c, v2())
      assert plan["changed"] != []
      assert :code.is_loaded(Demo.Session) == false
    end

    test "a plan for garbage is a 422 with a reason, not a crash", %{client: c} do
      assert {:error, {422, %{"error" => reason}}} = Client.plan(c, "garbage")
      assert reason not in [nil, ""]
    end

    test "deploy, then a signed rollback, then the node is where it started", %{client: c} do
      assert {:ok, %{"ok" => true}} = Client.deploy(c, v2(), scope: :local)
      assert Loader.status().version == "2"

      rb =
        Envelope.build_rollback(audience: "test", target_version: "2")
        |> Envelope.sign(priv(:alice))

      assert {:ok, _} = Client.rollback(c, rb, scope: :local)
      assert :code.is_loaded(Demo.Session) == false
    end

    test "a canary deploy picks nodes by their metadata; canary_match travels in the signed query",
         %{client: c} do
      Application.put_env(:hotcode, :metadata, %{"tier" => "edge", "region" => "eu"})
      on_exit(fn -> Application.delete_env(:hotcode, :metadata) end)
      :ok = Hotcode.Cluster.Members.announce_now()

      env = signed(:v2, %{@session => nil}, rollout: [canary: 1, soak_ms: 60_000, success: 0.99])

      # no node is a canary: refused before anything is touched
      assert {:error, {409, body}} =
               Client.deploy(c, env, scope: :canary, canary_match: %{"tier" => ["canary"]})

      assert inspect(body) =~ "no_canary_found"

      # malformed (an empty value): refused, never the policy's own canaries instead
      assert {:error, {409, body}} =
               Client.deploy(c, env, scope: :canary, canary_match: %{"tier" => [""]})

      assert inspect(body) =~ "bad_canary_match"
      assert :code.is_loaded(Demo.Session) == false

      # every key matches one of its values: this node is the canary
      assert {:ok, %{"ok" => true}} =
               Client.deploy(c, env,
                 scope: :canary,
                 canary_match: %{"tier" => ["canary", "edge"], "region" => "eu"}
               )

      assert Loader.status().version == "2"
      assert Loader.status().metadata == %{"region" => "eu", "tier" => "edge"}
    end

    test "a refused deploy comes back as an error with the stage and the reason", %{client: c} do
      forged = signed(:v2, %{@session => nil}, signers: [:mallory])
      assert {:error, {409, body}} = Client.deploy(c, forged, scope: :local)
      assert inspect(body) =~ "insufficient_signatures"
    end

    test "an unknown route is a 404; a locked node answers 423 to an authenticated client only",
         %{client: c} do
      assert {:ok, {404, _}} = raw_get("/nope", c)

      Hotcode.lock()
      on_exit(&Hotcode.unlock/0)
      assert {:error, {423, _}} = Client.status(c)

      # anyone else learns nothing about the kill switch
      assert {:error, {401, _}} = Client.status(Client.new(c.target, key: priv(:mallory)))

      {:ok, {{_, 401, _}, _, _}} =
        :httpc.request(:get, {String.to_charlist(c.target <> "/status"), []}, [], [])
    end

    test "a client without a trusted key is refused", %{client: c} do
      stranger = Client.new(c.target, key: priv(:mallory))
      assert {:error, {401, _}} = Client.status(stranger)
    end

    # an authenticated GET of any path
    defp raw_get(path, c) do
      {:ok, _} = Application.ensure_all_started(:inets)

      {:ok, {{_, 200, _}, _, resp}} =
        :httpc.request(:get, {String.to_charlist(c.target <> "/challenge"), []}, [], [])

      nonce = Hotcode.JSON.decode!(to_string(resp))["nonce"]
      authority = Client.authority(c.target)

      {fp, sig, len, sha} =
        Hotcode.Trust.sign_request(priv(:alice), nonce, :get, path, "", authority)

      headers = [
        {~c"x-hotcode-key", String.to_charlist(fp)},
        {~c"x-hotcode-sig", String.to_charlist(sig)},
        {~c"x-hotcode-nonce", String.to_charlist(nonce)},
        {~c"x-hotcode-authority", String.to_charlist(authority)},
        {~c"x-hotcode-length", String.to_charlist(Integer.to_string(len))},
        {~c"x-hotcode-body-sha256", String.to_charlist(sha)}
      ]

      {:ok, {{_, status, _}, _, body}} =
        :httpc.request(:get, {String.to_charlist(c.target <> path), headers}, [], [])

      {:ok, {status, to_string(body)}}
    end
  end

  describe "over HTTP to an IPv6 address" do
    setup do
      reset()
      trust!()
      port = Hotcode.E2E.free_port()

      case Hotcode.serve(port: port, ip: {0, 0, 0, 0, 0, 0, 0, 1}) do
        {:ok, pid} ->
          on_exit(fn ->
            for {id, ^pid, _, _} <- Supervisor.which_children(Hotcode.Supervisor) do
              Supervisor.terminate_child(Hotcode.Supervisor, id)
              Supervisor.delete_child(Hotcode.Supervisor, id)
            end

            reset()
            untrust!()
          end)

          {:ok, url: "http://[::1]:#{port}"}

        other ->
          flunk("no IPv6 loopback listener: #{inspect(other)}")
      end
    end

    test "the client reaches an IPv6-only listener", %{url: url} do
      c = Client.new(url, key: priv(:alice))
      assert {:ok, %{"nodes" => _}} = Client.status(c)

      assert {:ok, %{"ok" => true}} =
               Client.deploy(c, signed(:v2, %{@session => nil}), scope: :local)

      assert Loader.status().version == "2"
    end

    test "a fleet target given as an IPv6 literal, with metadata", %{url: url} do
      {:ok, [t]} = Hotcode.Fleet.parse_targets(url <> " region=v6")
      assert t.metadata == %{"region" => "v6"}

      assert {:ok, %{counts: %{deployed: 1}}} =
               Hotcode.Fleet.run(signed(:v2, %{@session => nil}), [t], ctx: [key: priv(:alice)])
    end
  end

  describe "over Erlang distribution (a real peer node)" do
    @describetag :cluster

    setup do
      [n] = Hotcode.TestCluster.start([:solo])
      true = Node.connect(n.node)
      on_exit(fn -> Node.disconnect(n.node) end)
      {:ok, n: n, client: Client.new(n.node)}
    end

    test "manifest, status, plan, deploy and rollback by node name", %{n: n, client: c} do
      env = signed(:v2, %{@session => md5(:v1, Demo.Session)})

      assert {:ok, %{"audience" => "test"}} = Client.manifest(c)
      assert {:ok, status} = Client.status(c)
      assert status[n.node].accepting

      assert {:ok, plan} = Client.plan(c, env)
      assert plan.changed == [Demo.Session]

      assert {:ok, [{_, %{changed: [Demo.Session]}}]} = Client.deploy(c, env, scope: :local)
      assert Hotcode.TestCluster.call(n, Hotcode.Loader, :status, []).version == "2"

      assert {:ok, results} =
               Client.rollback(c, Hotcode.TestCluster.signed_rollback("2"), scope: :local)

      assert match?({:ok, _}, results[n.node])
      assert Hotcode.TestCluster.call(n, Hotcode.Loader, :status, []).version == "1"
    end

    test "the node refuses a forged envelope whichever way it arrives", %{n: n, client: c} do
      forged = signed(:v2, %{@session => md5(:v1, Demo.Session)}, signers: [:mallory])

      assert {:error, %{stage: :plan, reason: {:insufficient_signatures, _}}} =
               Client.deploy(c, forged, scope: :local)

      assert {:error, {:insufficient_signatures, _}} = Client.plan(c, forged)
      assert Hotcode.TestCluster.call(n, Hotcode.Loader, :status, []).version != "2"
    end
  end
end
