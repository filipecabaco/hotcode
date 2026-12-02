# The legacy suites hand unsigned bundles straight to the loader, which is refused
# in every real configuration. Security tests turn the flag off (Fixtures.trust!/0).
Application.put_env(:hotcode, :unsafe_allow_unsigned, true)

cluster? =
  case Node.start(:"hotcode_test@127.0.0.1", :longnames) do
    {:ok, _} -> true
    {:error, _} -> false
  end

ExUnit.start(exclude: if(cluster?, do: [], else: [:cluster]))
