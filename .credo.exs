# Credo for this repository: the Hotcode rules (lib/hotcode/credo) installed the way a user does
# it, run over this repository's own code (the pulse example contains deliberate cases, see the
# static-analysis guide).
%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/"],
        excluded: [~r"/_build/", ~r"/deps/"]
      },
      plugins: [{Hotcode.Credo.Plugin, []}]
    }
  ]
}
