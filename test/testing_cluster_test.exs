defmodule Hotcode.TestingClusterTest do
  @moduledoc "`Hotcode.Test.Cluster`: real nodes, generated keys, a signed roll, mixed versions."
  use Hotcode.Test

  alias Hotcode.Test.Cluster

  @moduletag :cluster
  @moduletag :capture_log
  @moduletag timeout: 180_000

  defp echo(n) do
    build(%{
      "echo.ex" => """
      defmodule HcC.Echo do
        def version, do: #{n}
      end
      """
    })
  end

  test "a signed roll reaches every node, and one node can be moved alone" do
    v1 = echo(1)
    v2 = echo(2)
    v3 = echo(3)

    cluster = Cluster.start([:a, :b], release: v1)
    on_exit(fn -> Cluster.stop(cluster) end)

    assert Cluster.call(cluster, :a, HcC.Echo, :version, []) == 1

    assert Cluster.call(cluster, :b, Application, :get_env, [:hotcode, :allowed_prefixes]) == [
             "HcC"
           ]

    # signed with the cluster's generated key, across both nodes
    assert {:ok, _} = Cluster.deploy(cluster, v2)
    assert Cluster.versions(cluster) == %{a: v2.version, b: v2.version}

    # unsigned code is refused by the nodes: they are configured like production
    assert {:error, _} = Cluster.call(cluster, :a, Hotcode.Loader, :deploy, [v3.bundle])

    # b alone moves on: a cluster on mixed versions
    assert {:ok, _} = Cluster.load(cluster, :b, v3)
    assert Cluster.call(cluster, :a, HcC.Echo, :version, []) == 2
    assert Cluster.call(cluster, :b, HcC.Echo, :version, []) == 3
    assert Cluster.versions(cluster) == %{a: v2.version, b: v3.version}

    # a statement signed by a key the nodes do not trust is refused
    other = Hotcode.Trust.generate_key()
    stranger = %{cluster | keys: %{"stranger" => other}}
    assert {:error, _} = Cluster.deploy(stranger, v3)
    assert Cluster.call(cluster, :a, HcC.Echo, :version, []) == 2
  end
end
