defmodule Hotcode.E2E.CredoTest do
  @moduledoc """
  The rules as a user's project meets them: a real Mix project that depends on Hotcode and
  Credo, `mix hotcode.check` and `mix hotcode.credo.install` run as OS processes, then plain
  `mix credo`.
  """
  use ExUnit.Case, async: false

  import Hotcode.E2E

  @moduletag :e2e
  @moduletag timeout: 600_000

  @fx Path.join(__DIR__, "fixtures/credo_app")

  @all [
    "Hotcode.Credo.Check.ClosureInState",
    "Hotcode.Credo.Check.NoNif",
    "Hotcode.Credo.Check.OnLoad",
    "Hotcode.Credo.Check.VersionedChain"
  ]

  setup_all do
    work = workdir("credo")
    app = Path.join(work, "app")
    copy(@fx, app)
    mix!(["deps.get"], app)
    mix!(["compile"], app)
    on_exit(fn -> File.rm_rf(work) end)
    {:ok, app: app}
  end

  # a clean configuration and the original source for each test
  setup %{app: app} do
    File.rm(Path.join(app, ".credo.exs"))
    File.cp!(Path.join(@fx, "lib/ticker.ex"), Path.join(app, "lib/ticker.ex"))
    :ok
  end

  defp issues(out) do
    json = out |> String.split("\n") |> Enum.drop_while(&(&1 != "{")) |> Enum.join("\n")

    json
    |> Hotcode.JSON.decode!()
    |> Map.fetch!("issues")
    |> Enum.map(& &1["check"])
    |> Enum.uniq()
    |> Enum.sort()
  end

  test "mix hotcode.check finds the mistakes with no configuration at all", %{app: app} do
    {out, status} = cmd_stdout("mix", ["hotcode.check", "--format", "json"], app)
    assert status == 16
    assert issues(out) == @all
  end

  test "mix hotcode.check exits 0 on code that follows the advice", %{app: app} do
    File.write!(Path.join(app, "lib/ticker.ex"), """
    defmodule CredoApp.Ticker do
      use Hotcode.Versioned, vsn: 2
      def init(_), do: {:ok, %{done: &Notifier.done/1}}
      def migrate(1, s), do: s
      def downgrade(2, s), do: s
    end
    """)

    {out, 0} = cmd("mix", ["hotcode.check"], app)
    assert out =~ "no issues"
  end

  test "mix hotcode.credo.install makes plain mix credo run the rules", %{app: app} do
    {out, 0} = cmd("mix", ["hotcode.credo.install"], app)
    assert out =~ "wrote .credo.exs"
    assert File.read!(Path.join(app, ".credo.exs")) =~ "Hotcode.Credo.Plugin"

    {out, status} =
      cmd_stdout("mix", ["credo", "--checks", "Hotcode.Credo", "--format", "json"], app)

    assert status == 16
    assert issues(out) == @all

    # a second run changes nothing
    {out, 0} = cmd("mix", ["hotcode.credo.install"], app)
    assert out =~ "already has the Hotcode plugin"
  end

  test "an existing configuration is extended, and a rule can be switched off by name", %{
    app: app
  } do
    File.write!(Path.join(app, ".credo.exs"), """
    %{
      configs: [
        %{
          name: "default",
          plugins: [],
          checks: %{disabled: [{Hotcode.Credo.Check.NoNif, []}]}
        }
      ]
    }
    """)

    {_, 0} = cmd("mix", ["hotcode.credo.install"], app)
    assert File.read!(Path.join(app, ".credo.exs")) =~ "plugins: [{Hotcode.Credo.Plugin, []}]"

    {out, 16} = cmd_stdout("mix", ["hotcode.check", "--format", "json"], app)
    assert issues(out) == @all -- ["Hotcode.Credo.Check.NoNif"]
  end

  test "mix hotcode.check runs the rules whatever the project's checks: list says, and cleans up",
       %{
         app: app
       } do
    File.write!(Path.join(app, ".credo.exs"), """
    %{
      configs: [
        %{
          name: "default",
          files: %{included: ["lib/"]},
          plugins: [],
          checks: %{enabled: [{Credo.Check.Readability.ModuleDoc, []}]}
        }
      ]
    }
    """)

    before = Path.wildcard(Path.join(System.tmp_dir!(), "hotcode_credo_*"))
    {out, 16} = cmd_stdout("mix", ["hotcode.check", "--format", "json"], app)
    assert issues(out) == @all
    # the temporary configuration is gone
    assert Path.wildcard(Path.join(System.tmp_dir!(), "hotcode_credo_*")) -- before == []

    # the installed plugin alone would be replaced by that list: the installer says so
    {out, 0} = cmd("mix", ["hotcode.credo.install"], app)
    assert out =~ "replaces the checks a plugin"
  end

  test "mix hotcode.check will not run with your own --config-file", %{app: app} do
    {out, 2} = cmd("mix", ["hotcode.check", "--config-file", ".credo.exs"], app)
    assert out =~ "builds its own configuration"
  end

  test "a configuration it does not understand is left alone, with the line to add", %{app: app} do
    original = "%{configs: [%{name: \"default\"}]}\n"
    File.write!(Path.join(app, ".credo.exs"), original)

    {out, status} = cmd("mix", ["hotcode.credo.install"], app)
    assert status == 1
    assert out =~ "{Hotcode.Credo.Plugin, []}"
    assert File.read!(Path.join(app, ".credo.exs")) == original
  end

  test "Credo missing from the project is explained", %{app: app} do
    # a project without Credo: this repository's own fixture for the deploy workflow
    work = Path.dirname(app)
    plain = Path.join(work, "plain")
    copy(Path.join(__DIR__, "fixtures/depbump/dep_v1"), Path.join(work, "dep"))
    copy(Path.join(__DIR__, "fixtures/depbump/app"), plain)
    mix!(["deps.get"], plain)

    {out, status} = cmd("mix", ["hotcode.check"], plain)
    assert status == 2
    assert out =~ "need Credo"
  end

  describe "mix hotcode.install (Igniter)" do
    # the project gets Igniter, which the installer task needs
    setup %{app: app} do
      mix_exs = Path.join(app, "mix.exs")
      text = File.read!(mix_exs)

      unless text =~ ":igniter" do
        File.write!(
          mix_exs,
          String.replace(
            text,
            "      {:jason,",
            "      {:igniter, \"~> 0.6\", only: [:dev, :test], runtime: false},\n      {:jason,"
          )
        )

        mix!(["deps.get"], app)
      end

      File.rm_rf(Path.join(app, "config"))
      :ok
    end

    test "writes the node's configuration and the Credo plugin; the result runs; twice is a no-op",
         %{app: app} do
      {out, 0} = cmd("mix", ["hotcode.install", "--yes", "--audience", "e2e"], app)
      assert out =~ "mix hotcode.gen_key"

      runtime = File.read!(Path.join(app, "config/runtime.exs"))
      assert runtime =~ ~s|audience: "e2e"|
      assert runtime =~ ~s|allowed_prefixes: ["CredoApp"]|
      refute runtime =~ "trusted_keys"
      assert File.read!(Path.join(app, ".credo.exs")) =~ "{Hotcode.Credo.Plugin, []}"

      # the configuration it wrote is loadable and the installed rules run
      {out, 16} =
        cmd_stdout("mix", ["credo", "--checks", "Hotcode.Credo", "--format", "json"], app)

      assert issues(out) == @all

      # a second run finds nothing to do
      before =
        {File.read!(Path.join(app, "config/runtime.exs")),
         File.read!(Path.join(app, ".credo.exs"))}

      {_, 0} = cmd("mix", ["hotcode.install", "--yes", "--audience", "e2e"], app)

      assert before ==
               {File.read!(Path.join(app, "config/runtime.exs")),
                File.read!(Path.join(app, ".credo.exs"))}
    end

    test "without Igniter the task says how to install", %{app: _app} do
      work = workdir("noigniter")
      plain = Path.join(work, "plain")
      copy(Path.join(__DIR__, "fixtures/depbump/dep_v1"), Path.join(work, "dep"))
      copy(Path.join(__DIR__, "fixtures/depbump/app"), plain)
      mix!(["deps.get"], plain)
      on_exit(fn -> File.rm_rf(work) end)

      {out, status} = cmd("mix", ["hotcode.install"], plain)
      assert status == 2
      assert out =~ "igniter.install hotcode"
    end
  end
end
