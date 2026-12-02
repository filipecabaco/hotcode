defmodule Hotcode.ClusterTest do
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Loader, Rollout}

  @moduletag :cluster
  @moduletag timeout: 120_000

  setup_all do
    bundles()
    :ok
  end

  # Starts a peer BEAM with our code paths, one live client connection, and trust
  # configured like production (default deny, signed envelopes only).
  defp start_node(name) do
    {:ok, peer, node} =
      :peer.start_link(%{
        name: name,
        host: ~c"127.0.0.1",
        longnames: true,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    {:ok, _} = :erpc.call(node, Application, :ensure_all_started, [:hotcode])
    {:ok, _} = :erpc.call(node, Hotcode.Fixtures, :bootstrap, [bundles().v1])

    for {k, v} <- [
          trusted_keys: [%{name: "alice", public: pub(:alice)}],
          audience: "test",
          allowed_prefixes: ["Demo"],
          unsafe_allow_unsigned: false
        ] do
      :ok = :erpc.call(node, Application, :put_env, [:hotcode, k, v])
    end

    port = :erpc.call(node, Hotcode.Fixtures, :listener_port, [])
    sock = connect(port)
    assert ask(sock, "inc") == "count=1"
    {peer, node, sock}
  end

  @session "Elixir.Demo.Session"

  test "rolls node by node; every connection survives; a failing health check undoes the nodes done" do
    {p1, n1, s1} = start_node(:hc_a)
    {p2, n2, s2} = start_node(:hc_b)

    # 1) healthy roll of a signed patch: each node verifies it itself
    v2 = signed(:v2, %{@session => md5(:v1, Demo.Session)})
    assert {:ok, [{^n1, %{migrated: 1}}, {^n2, %{migrated: 1}}]} = Rollout.roll(v2, [n1, n2])

    assert ask(s1, "get") == "ok count=1 v2"
    assert ask(s2, "get") == "ok count=1 v2"

    # 2) second node fails its health check on v3: BOTH go back to v2
    health = fn
      ^n2 -> {:error, :error_rate_too_high}
      _ -> :ok
    end

    v3 = signed(:v3, %{@session => md5(:v2, Demo.Session)})

    assert {:error, %{node: ^n2, stage: :health, rolled_back: rolled}} =
             Rollout.roll(v3, [n1, n2], health: health)

    assert [{^n1, {:ok, _}}, {^n2, {:ok, _}}] = Enum.sort(rolled)
    assert ask(s1, "get") == "ok count=1 v2"
    assert ask(s2, "get") == "ok count=1 v2"
    assert %{version: "2"} = :erpc.call(n1, Loader, :status, [])

    :peer.stop(p1)
    :peer.stop(p2)
  end

  test "a node does not trust the coordinator: a bad signature is refused by each node" do
    {p1, n1, s1} = start_node(:hc_c)

    forged = signed(:v2, %{@session => md5(:v1, Demo.Session)}, signers: [:mallory])

    assert {:error, %{node: ^n1, stage: :deploy, reason: {:insufficient_signatures, _}}} =
             Rollout.roll(forged, [n1])

    assert ask(s1, "get") == "count=1"
    :peer.stop(p1)
  end

  test "tooling nodes that merely joined the cluster are not deploy targets" do
    {:ok, peer, tool} =
      :peer.start_link(%{
        name: :hc_tool,
        host: ~c"127.0.0.1",
        longnames: true,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    assert tool in Node.list()
    # the tool node never started the :hotcode application
    assert Rollout.nodes([]) == [node()]
    :peer.stop(peer)
  end
end
