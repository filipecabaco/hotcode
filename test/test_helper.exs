# The legacy suites hand unsigned bundles straight to the loader, which is refused
# in every real configuration. Security tests turn the flag off (Fixtures.trust!/0).
Application.put_env(:hotcode, :unsafe_allow_unsigned, true)

# Credo's services (the rule tests parse source with them); it is `runtime: false`
Application.ensure_all_started(:credo)

# a fresh machine or container has no epmd yet, and the cluster tests need distribution
if epmd = System.find_executable("epmd"), do: System.cmd(epmd, ["-daemon"])

cluster? =
  case Node.start(:"hotcode_test@127.0.0.1", :longnames) do
    {:ok, _} -> true
    {:error, _} -> false
  end

# :docker needs a docker daemon and a node reachable from a container (see CONTRIBUTING)
# CI and the matrix set this: a suite that silently skips every cluster test is not a pass
if not cluster? and System.get_env("HOTCODE_REQUIRE_CLUSTER") do
  raise "distribution could not start (epmd missing, or another test run holds the node name), " <>
          "and HOTCODE_REQUIRE_CLUSTER is set"
end

ExUnit.start(exclude: [:docker, :known_bug, :bench | if(cluster?, do: [], else: [:cluster])])
