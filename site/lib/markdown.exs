defmodule Site.Markdown do
  @moduledoc false
  # Markdown to HTML (with build-time syntax highlighting) and the small text surgery that turns
  # ExDoc-style docstrings into something the same renderer can use.

  @opts [
    extension: [table: true, strikethrough: true, header_id_prefix: ""],
    render: [unsafe: true],
    syntax_highlight: [formatter: :html_linked]
  ]

  def to_html(md), do: MDEx.to_html!(md, @opts)

  @doc "Renders one line of markdown without the wrapping paragraph."
  def inline(md) do
    md
    |> to_html()
    |> String.trim()
    |> String.replace(~r/\A<p>/, "")
    |> String.replace(~r/<\/p>\z/, "")
  end

  @doc """
  Turns 4-space indented blocks (the ExDoc way of writing code) into fenced blocks, so they get
  highlighted. A block is only started after a blank line (or at the top) and never inside a
  list item. Usage synopses (`mix ...`, `hotcode ...`) are left as plain text.
  """
  def fence_indented(text) do
    text
    |> String.split("\n")
    |> walk(%{out: [], fence: false, block: nil, prev_blank: true, in_list: false})
    |> finish()
  end

  defp walk([], st), do: st

  defp walk([line | rest], %{fence: true} = st) do
    st = %{st | out: [line | st.out], fence: not fence_line?(line)}
    walk(rest, %{st | prev_blank: blank?(line)})
  end

  defp walk([line | rest], %{block: block} = st) when is_list(block) do
    if blank?(line) or indent(line) >= 4 do
      walk(rest, %{st | block: [line | block]})
    else
      walk([line | rest], flush(st))
    end
  end

  defp walk([line | rest], st) do
    cond do
      fence_line?(line) ->
        walk(rest, %{st | out: [line | st.out], fence: true, prev_blank: false, in_list: false})

      blank?(line) ->
        walk(rest, %{st | out: [line | st.out], prev_blank: true})

      indent(line) >= 4 and st.prev_blank and not st.in_list ->
        walk(rest, %{st | block: [line]})

      indent(line) >= 4 ->
        walk(rest, %{st | out: [line | st.out], prev_blank: false})

      true ->
        walk(rest, %{st | out: [line | st.out], prev_blank: false, in_list: list_item?(line)})
    end
  end

  defp finish(%{block: block} = st) when is_list(block), do: finish(flush(st))
  defp finish(st), do: st.out |> Enum.reverse() |> Enum.join("\n")

  defp flush(%{block: block} = st) do
    {trailing, code} = Enum.split_while(block, &blank?/1)
    code = Enum.reverse(code)
    dedent = code |> Enum.reject(&blank?/1) |> Enum.map(&indent/1) |> Enum.min()
    body = Enum.map(code, &String.slice(&1, dedent, String.length(&1)))

    fenced = ["```" <> language(body) | body] ++ ["```"]
    out = trailing ++ Enum.reverse(fenced) ++ st.out
    %{st | out: out, block: nil, prev_blank: trailing != [], in_list: false}
  end

  defp language([first | _]) do
    cond do
      String.starts_with?(first, ["mix ", "hotcode ", "elixir "]) -> "text"
      true -> "elixir"
    end
  end

  defp blank?(line), do: String.trim(line) == ""
  defp fence_line?(line), do: String.starts_with?(String.trim_leading(line), "```")
  defp list_item?(line), do: Regex.match?(~r/^\s*(\*|-|\d+\.)\s/, line)
  defp indent(line), do: String.length(line) - String.length(String.trim_leading(line))

  @doc "Moves every heading down `n` levels (outside fenced blocks)."
  def demote(text, n) do
    {lines, _} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(false, fn line, fence? ->
        cond do
          fence_line?(line) -> {line, not fence?}
          fence? -> {line, fence?}
          Regex.match?(~r/^\#{1,6} /, line) -> {String.duplicate("#", n) <> line, fence?}
          true -> {line, fence?}
        end
      end)

    Enum.join(lines, "\n")
  end

  @doc """
  The body of the section whose heading line matches `heading` (a string, compared without the
  `#` marks), up to the next heading of the same or a higher level.
  """
  def section(text, heading) do
    lines = String.split(text, "\n")

    case Enum.find_index(lines, &heading_is?(&1, heading)) do
      nil ->
        Site.Source.fail("no section #{inspect(heading)} in the source text")

      index ->
        level = lines |> Enum.at(index) |> heading_level()

        lines
        |> Enum.drop(index + 1)
        |> Enum.reduce_while({[], false}, fn line, {acc, fence?} ->
          fence? = if fence_line?(line), do: not fence?, else: fence?

          if not fence? and heading_level(line) in 1..level//1 do
            {:halt, {acc, fence?}}
          else
            {:cont, {[line | acc], fence?}}
          end
        end)
        |> elem(0)
        |> Enum.reverse()
        |> Enum.join("\n")
        |> String.trim()
    end
  end

  defp heading_is?(line, heading),
    do: Regex.match?(~r/^\#{1,6} /, line) and heading_text(line) == heading

  defp heading_text(line), do: line |> String.replace(~r/^\#{1,6} /, "") |> String.trim()

  defp heading_level(line) do
    case Regex.run(~r/^(\#{1,6}) /, line) do
      [_, hashes] -> String.length(hashes)
      nil -> 99
    end
  end

  @doc "The paragraph (blank-line separated) that starts with `prefix`."
  def paragraph(text, prefix) do
    text
    |> String.split(~r/\n\s*\n/)
    |> Enum.find(&String.starts_with?(&1, prefix))
    |> case do
      nil -> Site.Source.fail("no paragraph starting #{inspect(prefix)} in the source text")
      found -> String.trim(found)
    end
  end

  @doc "Everything before the first line that starts with `marker`."
  def before(text, marker) do
    text
    |> String.split("\n")
    |> Enum.take_while(&(not String.starts_with?(&1, marker)))
    |> Enum.join("\n")
    |> String.trim()
  end
end
