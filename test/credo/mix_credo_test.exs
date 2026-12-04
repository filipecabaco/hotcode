defmodule Hotcode.Credo.MixCredoTest do
  @moduledoc """
  The rules through the real `mix credo`, the way a user meets them: configured with
  `Hotcode.Credo.checks/0` in a `.credo.exs`, run as a separate OS process, read from its JSON
  output and exit status. `checks_test.exs` covers each rule on source text; this proves the
  wiring (the public config, the check ids, the exit code CI relies on) and that the rules
  find what the repository's own examples contain.
  """
  use ExUnit.Case, async: false

  @root Path.expand("../..", __DIR__)

  # credo exits 16 when it finds issues, 0 when it does not
  defp credo(args, dir \\ @root) do
    {out, status} =
      System.cmd("mix", ["credo", "--format", "json"] ++ args,
        cd: dir,
        env: [{"MIX_ENV", "dev"}],
        stderr_to_stdout: false
      )

    # the JSON object is the last thing printed (compile output may precede it)
    json = out |> String.split("\n") |> Enum.drop_while(&(&1 != "{")) |> Enum.join("\n")
    {Hotcode.JSON.decode!(json), status}
  end

  setup_all do
    {_, 0} = System.cmd("mix", ["compile"], cd: @root, env: [{"MIX_ENV", "dev"}])
    :ok
  end

  defp tmp_project(files) do
    # inside the repository: Credo only reads files under the directory it runs in
    dir = Path.join(@root, "tmp/hc_credo_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "lib"))
    on_exit(fn -> File.rm_rf(dir) end)
    for {name, body} <- files, do: File.write!(Path.join([dir, "lib", name]), body)

    # the configuration a user writes (`included` is relative to where credo runs)
    File.write!(Path.join(dir, ".credo.exs"), """
    %{configs: [%{name: "default", files: %{included: ["#{Path.relative_to(dir, @root)}/lib/"]},
                  checks: %{extra: Hotcode.Credo.checks()}}]}
    """)

    dir
  end

  defp run_in(dir) do
    credo([
      "--config-file",
      Path.join(dir, ".credo.exs"),
      "--checks",
      "Hotcode.Credo"
    ])
  end

  defp checks(%{"issues" => issues}), do: issues |> Enum.map(& &1["check"]) |> Enum.sort()

  test "the forgotten downgrade in the pulse example is found, and the exit code says so" do
    {json, status} =
      credo(["--checks", "Hotcode.Credo", "examples/pulse/versions/v5/lib/pulse/ticker.ex"])

    assert status == 16
    assert [issue] = json["issues"]
    assert issue["check"] == "Hotcode.Credo.Check.VersionedChain"
    assert issue["trigger"] == "downgrade(2, state)"
    # reported on the `use` line; found by content so an edit above it does not break this
    line =
      "examples/pulse/versions/v5/lib/pulse/ticker.ex"
      |> File.read!()
      |> String.split("\n")
      |> Enum.find_index(&String.contains?(&1, "use Hotcode.Versioned"))

    assert issue["line_no"] == line + 1
  end

  test "the NIF modules of the example are flagged by both NIF rules" do
    {json, status} = credo(["--checks", "Hotcode.Credo", "examples/pulse/lib/pulse/native/v1.ex"])
    assert status == 16
    assert checks(json) == ["Hotcode.Credo.Check.NoNif", "Hotcode.Credo.Check.OnLoad"]
  end

  test "the library's own code is clean (the rules run in this repository's CI)" do
    {json, status} = credo(["--checks", "Hotcode.Credo", "--strict", "lib"])
    assert json["issues"] == []
    assert status == 0
  end

  test "all four rules fire from a user's .credo.exs, each once" do
    dir =
      tmp_project(%{
        "bad.ex" => """
        defmodule Bad do
          use Hotcode.Versioned, vsn: 2
          @on_load :boot
          def boot, do: :erlang.load_nif(~c"x", 0)
          def init(_), do: {:ok, %{cb: fn -> :ok end}}
          def upgrade(_, s), do: s
        end
        """
      })

    {json, status} = run_in(dir)
    assert status == 16

    assert checks(json) == [
             "Hotcode.Credo.Check.ClosureInState",
             "Hotcode.Credo.Check.NoNif",
             "Hotcode.Credo.Check.OnLoad",
             "Hotcode.Credo.Check.VersionedChain"
           ]
  end

  test "code that follows the advice passes with exit 0" do
    dir =
      tmp_project(%{
        "good.ex" => """
        defmodule Good do
          use Hotcode.Versioned, vsn: 2
          def init(_), do: {:ok, %{cb: &Notifier.notify/1, mfa: {Notifier, :notify}}}
          def upgrade(1, s), do: s
          def downgrade(2, s), do: s
        end
        """
      })

    {json, status} = run_in(dir)
    assert json["issues"] == []
    assert status == 0
  end
end
