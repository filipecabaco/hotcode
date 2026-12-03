defmodule Hotcode.Credo.InstallTest do
  @moduledoc """
  `mix hotcode.credo.install` edits a file the user owns: what it recognises it extends, what it
  does not it leaves alone. (The task run for real, against a Mix project, is in
  `test/e2e/credo_e2e_test.exs`.)
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Hotcode.Credo.Install

  @plugin "{Hotcode.Credo.Plugin, []}"

  test "an empty plugins list gets the plugin" do
    assert {:patched, text} =
             Install.install_into("%{configs: [%{name: \"default\", plugins: [], files: %{}}]}")

    assert text =~ "plugins: [#{@plugin}]"
  end

  test "a plugins list keeps the plugins it has" do
    assert {:patched, text} =
             Install.install_into("%{configs: [%{plugins: [{Other.Plugin, [x: 1]}]}]}")

    assert text =~ "plugins: [#{@plugin}, {Other.Plugin, [x: 1]}]"
    # the result is still a configuration Elixir can read
    assert {%{configs: [%{plugins: [{Hotcode.Credo.Plugin, []}, {Other.Plugin, [x: 1]}]}]}, _} =
             Code.eval_string(text)
  end

  test "multi-line plugin lists are extended too" do
    text =
      "%{\n  configs: [\n    %{\n      plugins: [\n        {Other, []}\n      ]\n    }\n  ]\n}\n"

    assert {:patched, new} = Install.install_into(text)

    assert {%{configs: [%{plugins: [{Hotcode.Credo.Plugin, []}, {Other, []}]}]}, _} =
             Code.eval_string(new)
  end

  test "installing twice changes nothing" do
    {:patched, once} = Install.install_into("%{configs: [%{plugins: []}]}")
    assert {:already, ^once} = Install.install_into(once)
  end

  test "comments are not configuration: a commented plugins list is not patched, a comment naming the plugin is not an install" do
    commented = "%{configs: [%{\n  # plugins: [] -- none yet\n  plugins: []\n}]}"
    assert {:patched, text} = Install.install_into(commented)
    assert text =~ "# plugins: [] -- none yet"
    assert text =~ "  plugins: [#{@plugin}]"

    assert {:patched, _} =
             Install.install_into(
               "# add Hotcode.Credo.Plugin later\n%{configs: [%{plugins: []}]}"
             )
  end

  test "every configuration of the file gets the plugin" do
    text = "%{configs: [%{name: \"default\", plugins: []}, %{name: \"ci\", plugins: []}]}"
    assert {:patched, new} = Install.install_into(text)
    assert length(String.split(new, @plugin)) == 3
  end

  test "an enabled: list is recognised, a commented one is not" do
    assert Install.overrides_checks?("checks: %{enabled: [{Foo, []}]}")
    refute Install.overrides_checks?("# checks: %{enabled: [{Foo, []}]}\nchecks: %{extra: []}")
  end

  test "a configuration with no plugins key is not rewritten" do
    assert :manual = Install.install_into("%{configs: [%{name: \"default\"}]}")
  end

  test "the configuration written when there is none is valid and has the plugin" do
    assert {%{configs: [%{name: "default", plugins: [{Hotcode.Credo.Plugin, []}]}]}, _} =
             Code.eval_string(Install.fresh())
  end
end
