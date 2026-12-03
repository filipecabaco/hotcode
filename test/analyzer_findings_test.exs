defmodule Hotcode.AnalyzerFindingsTest do
  @moduledoc "Findings about what a patch takes away or was built with."
  use ExUnit.Case, async: false

  alias Hotcode.{Analyzer, Bundle}

  defp compile(source) do
    [{mod, bin}] = Code.compile_string(source)
    {mod, bin}
  end

  defp bundle(entries) do
    {:ok, packed} = Bundle.build(entries, "t")
    {:ok, bundle} = Bundle.unpack(packed)
    bundle
  end

  test "a changed module that stops exporting functions is flagged, naming them" do
    old_src =
      "defmodule Hotcode.AnalyzerFindingsTest.Gone do\n def keep, do: 1\n def a, do: 1\n def b(x), do: x\nend"

    new_src = "defmodule Hotcode.AnalyzerFindingsTest.Gone do\n def keep, do: 2\nend"

    {mod, old_bin} = compile(old_src)
    {^mod, new_bin} = compile(new_src)

    # the node runs the OLD version when the patch is analyzed
    :code.purge(mod)
    {:module, ^mod} = :code.load_binary(mod, ~c"old", old_bin)

    findings = Analyzer.run(bundle([{mod, new_bin}]), [mod], [])
    removed = Enum.find(findings, &(&1.code == :removed_exports))
    assert removed.severity == :warn
    assert removed.message =~ "no longer exports a/0, b/1"
    refute removed.message =~ "keep"
  end

  test "a module whose exports are all still there is not flagged" do
    {mod, bin} = compile("defmodule Hotcode.AnalyzerFindingsTest.Same do\n def a, do: 1\nend")
    findings = Analyzer.run(bundle([{mod, bin}]), [mod], [])
    refute Enum.any?(findings, &(&1.code == :removed_exports))
  end

  test "a patch compiled outside prod says so" do
    {mod, bin} = compile("defmodule Hotcode.AnalyzerFindingsTest.Env do\n def a, do: 1\nend")
    b = bundle([{mod, bin}])
    assert b.mix_env == "test"

    assert Enum.any?(
             Analyzer.run(b, [mod], []),
             &(&1.code == :build_env and &1.severity == :warn)
           )

    assert Enum.any?(Analyzer.run(%{b | mix_env: "dev"}, [mod], []), &(&1.code == :build_env))
    refute Enum.any?(Analyzer.run(%{b | mix_env: "prod"}, [mod], []), &(&1.code == :build_env))
    refute Enum.any?(Analyzer.run(%{b | mix_env: nil}, [mod], []), &(&1.code == :build_env))
  end
end
