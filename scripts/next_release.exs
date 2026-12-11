#!/usr/bin/env elixir
# Works out the next version from the titles of the merged PRs (a file, one per line), writes it to
# mix.exs, CHANGELOG.md and README.md in the current directory, and prints it. Prints nothing when
# there is nothing to release. .github/workflows/tag.yml runs it.
#
#   elixir scripts/next_release.exs LAST_RELEASED_VERSION TITLES     # "" before the first one

defmodule NextRelease do
  @title ~r{^(feat|fix|chore)(\([^)]+\))?[:/]\s*(.+)$}
  @version ~r/@version "([^"]+)"/

  def run(last, titles) do
    changes =
      for title <- titles,
          [_, kind, _, text] when kind != "chore" <- [Regex.run(@title, title)],
          do: {kind, text}

    if changes != [] do
      current = current_version()
      next = next(current, last, changes)
      replace("mix.exs", "@version \"#{current}\"", "@version \"#{next}\"")
      replace("README.md", "{:hotcode, \"~> #{current}\"}", "{:hotcode, \"~> #{next}\"}")
      changelog(next, changes)
      IO.puts(next)
    end
  end

  defp current_version do
    [_, version] = Regex.run(@version, File.read!("mix.exs"))
    version
  end

  # the first release, or a PR that raised the version itself
  defp next(current, "", _changes), do: current

  defp next(current, last, changes) do
    if Version.compare(current, last) == :gt,
      do: current,
      else: bump(Version.parse!(last), changes)
  end

  defp bump(v, changes) do
    if List.keymember?(changes, "feat", 0),
      do: "#{v.major}.#{v.minor + 1}.0",
      else: "#{v.major}.#{v.minor}.#{v.patch + 1}"
  end

  # [Unreleased] becomes the version's section; with nothing in it, the PR titles do
  defp changelog(version, changes) do
    text = File.read!("CHANGELOG.md")

    unless text =~ "## [#{version}]" do
      [before, rest] = String.split(text, "## [Unreleased]\n", parts: 2)
      [notes | older] = String.split(rest, ~r/^(?=## \[)/m, parts: 2)

      notes =
        if String.trim(notes) == "",
          do: Enum.map_join(changes, "\n", fn {_, text} -> "- #{text}" end),
          else: String.trim(notes)

      File.write!("CHANGELOG.md", [
        before,
        "## [Unreleased]\n\n## [#{version}] - #{Date.utc_today()}\n\n#{notes}\n\n",
        older
      ])
    end
  end

  defp replace(path, from, to),
    do: File.write!(path, String.replace(File.read!(path), from, to))
end

[last, titles] = System.argv()
NextRelease.run(last, titles |> File.read!() |> String.split("\n", trim: true))
