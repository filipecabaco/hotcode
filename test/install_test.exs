defmodule Hotcode.InstallTest do
  @moduledoc """
  `mix igniter.install hotcode`: what the installer writes, and that it is safe to run twice.
  Igniter's own test project stands in for a user's application.
  """
  use ExUnit.Case, async: true

  import Igniter.Test

  defp project(files \\ %{}) do
    test_project(
      app_name: :my_app,
      files:
        Map.merge(
          %{"lib/my_app.ex" => "defmodule MyApp do\n  def hello, do: :world\nend\n"},
          files
        )
    )
  end

  defp install(igniter, argv \\ []), do: Igniter.compose_task(igniter, "hotcode.install", argv)

  defp runtime(igniter) do
    igniter.rewrite |> Rewrite.source!("config/runtime.exs") |> Rewrite.Source.get(:content)
  end

  test "writes the node's configuration for :prod, and trusts no key" do
    text = project() |> install() |> runtime()

    assert text =~ "config_env() == :prod"
    assert text =~ ~s|audience: "prod"|
    assert text =~ ~s|allowed_prefixes: ["MyApp"]|
    assert text =~ ~s|store_dir: "/var/lib/my_app/hotcode"|
    assert text =~ "threshold: 1"
    # a key is a decision the user makes: with none the node refuses every deploy
    refute text =~ "trusted_keys"
  end

  test "--audience and --store-dir are used" do
    text =
      project()
      |> install(["--audience", "staging", "--store-dir", "/data/hc"])
      |> runtime()

    assert text =~ ~s|audience: "staging"|
    assert text =~ ~s|store_dir: "/data/hc"|
  end

  test "adds Credo and the Hotcode rules, and says what to do about the key" do
    igniter = project() |> install()

    assert_creates(igniter, ".credo.exs")
    assert {:ok, dep} = Igniter.Project.Deps.get_dep(igniter, :credo)
    assert dep =~ "credo"

    creds = igniter.rewrite |> Rewrite.source!(".credo.exs") |> Rewrite.Source.get(:content)
    assert creds =~ "{Hotcode.Credo.Plugin, []}"

    assert Enum.any?(igniter.notices, &(&1 =~ "mix hotcode.gen_key"))
  end

  test "an existing .credo.exs is extended, not replaced" do
    existing = "%{configs: [%{name: \"default\", plugins: [{Other, []}], strict: true}]}\n"
    igniter = project(%{".credo.exs" => existing}) |> install()

    creds = igniter.rewrite |> Rewrite.source!(".credo.exs") |> Rewrite.Source.get(:content)
    assert creds =~ "plugins: [{Hotcode.Credo.Plugin, []}, {Other, []}]"
    assert creds =~ "strict: true"
  end

  test "--no-credo leaves Credo alone" do
    igniter = project() |> install(["--no-credo"])
    assert_unchanged(igniter, ".credo.exs")
    assert {:ok, nil} = Igniter.Project.Deps.get_dep(igniter, :credo)
  end

  test "what is already configured for :prod is kept, not overwritten" do
    existing = """
    import Config

    if config_env() == :prod do
      config :hotcode,
        threshold: 2,
        audience: "production",
        allowed_prefixes: ["MyApp", "MyAppWeb"],
        store_dir: "/srv/hc"
    end
    """

    text = project(%{"config/runtime.exs" => existing}) |> install() |> runtime()
    assert text =~ "threshold: 2"
    assert text =~ ~s|audience: "production"|
    assert text =~ ~s|"MyAppWeb"|
    assert text =~ ~s|store_dir: "/srv/hc"|
    refute text =~ ~s|audience: "prod"|
  end

  test "a Phoenix application's web modules are allowed too, and --threshold is used" do
    text =
      project(%{"lib/my_app_web.ex" => "defmodule MyAppWeb do\nend\n"})
      |> install(["--threshold", "2"])
      |> runtime()

    assert text =~ ~s|allowed_prefixes: ["MyApp", "MyAppWeb"]|
    assert text =~ "threshold: 2"
  end

  test "a Phoenix dependency adds MyAppWeb, and other namespaces under lib/ are listed" do
    text =
      project(%{
        "lib/my_app_database/repo.ex" => "defmodule MyAppDatabase.Repo do\nend\n",
        "lib/mix/tasks/my_app.seed.ex" => "defmodule Mix.Tasks.MyApp.Seed do\nend\n"
      })
      |> Igniter.Project.Deps.add_dep({:phoenix, "~> 1.8"})
      |> install()
      |> runtime()

    assert text =~ ~s|allowed_prefixes: ["MyApp", "MyAppWeb", "MyAppDatabase"]|
  end

  test "the notice names the prefixes and says MyApp does not match MyAppWeb" do
    igniter = project() |> install()
    assert Enum.any?(igniter.notices, &(&1 =~ ~s|allowed_prefixes: ["MyApp"]|))
    assert Enum.any?(igniter.notices, &(&1 =~ ~s|"MyApp" does not match "MyAppWeb"|))
  end

  test "installing twice changes nothing the second time" do
    once = project() |> install() |> apply_igniter!()
    assert_unchanged(install(once), "config/runtime.exs")
    assert_unchanged(install(once), ".credo.exs")
  end

  test "a .credo.exs it does not understand is left alone, with a warning" do
    igniter = project(%{".credo.exs" => "%{configs: [%{name: \"default\"}]}\n"}) |> install()
    assert_unchanged(igniter, ".credo.exs")
    assert Enum.any?(igniter.warnings, &(&1 =~ "no plugins list"))
  end
end
