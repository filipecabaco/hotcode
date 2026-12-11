defmodule Hotcode.NextReleaseTest do
  # scripts/next_release.exs: which version a merge releases, and what it writes
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @script Path.expand("../scripts/next_release.exs", __DIR__)

  defp run(dir, last, titles, opts \\ []) do
    File.write!(Path.join(dir, "mix.exs"), ~s(  @version "#{opts[:version] || "0.1.0"}"\n))
    File.write!(Path.join(dir, "README.md"), ~s({:hotcode, "~> 0.1.0"},\n))

    File.write!(
      Path.join(dir, "CHANGELOG.md"),
      "# Changelog\n\n## [Unreleased]\n#{opts[:notes]}\n## [0.1.0] - 2026-12-10\n\nThe first.\n"
    )

    File.write!(Path.join(dir, "titles"), Enum.map_join(titles, &(&1 <> "\n")))

    {out, 0} = System.cmd("elixir", [@script, last, "titles"], cd: dir)

    String.trim(out)
  end

  defp read(dir, file), do: File.read!(Path.join(dir, file))

  test "the first release is the version in mix.exs, with nothing to write", %{tmp_dir: dir} do
    assert run(dir, "", ["feat/ All of it (#6)"]) == "0.1.0"
    assert read(dir, "CHANGELOG.md") =~ "## [Unreleased]\n\n## [0.1.0] - 2026-12-10\n"
  end

  test "fix is a patch, feat a minor, and feat wins", %{tmp_dir: dir} do
    assert run(dir, "0.1.0", ["fix: a"]) == "0.1.1"
    assert run(dir, "0.1.3", ["feat(cli): b"]) == "0.2.0"
    assert run(dir, "0.1.0", ["fix/ a", "chore/ c", "feat/ b"]) == "0.2.0"
  end

  test "chore, or a title with no prefix, releases nothing", %{tmp_dir: dir} do
    assert run(dir, "0.1.0", ["chore/ c", "features: x", "Fix something", ""]) == ""
    assert run(dir, "0.1.0", []) == ""
    assert read(dir, "mix.exs") =~ "0.1.0"
  end

  test "a version the PR raised itself is released as it is", %{tmp_dir: dir} do
    assert run(dir, "0.1.0", ["fix: a"], version: "1.0.0") == "1.0.0"
  end

  test "writes the version, and moves the unreleased notes under it", %{tmp_dir: dir} do
    assert run(dir, "0.1.0", ["feat: b (#8)"], notes: "\n- Written by hand.\n") == "0.2.0"
    assert read(dir, "mix.exs") =~ ~s(@version "0.2.0")
    assert read(dir, "README.md") =~ ~s("~> 0.2.0")

    assert read(dir, "CHANGELOG.md") ==
             "# Changelog\n\n## [Unreleased]\n\n## [0.2.0] - #{Date.utc_today()}\n\n" <>
               "- Written by hand.\n\n## [0.1.0] - 2026-12-10\n\nThe first.\n"
  end

  test "with no notes written, the PR titles are the notes", %{tmp_dir: dir} do
    assert run(dir, "0.1.0", ["fix/ b — naïve (#8)"]) == "0.1.1"
    assert read(dir, "CHANGELOG.md") =~ "\n\n- b — naïve (#8)\n\n## [0.1.0]"
  end
end
