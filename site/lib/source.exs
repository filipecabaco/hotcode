defmodule Site.Source do
  @moduledoc false
  # Reads the repository: files, moduledocs, function docs, comment blocks.

  @root Path.expand("../..", __DIR__)

  def root, do: @root

  def path(rel), do: Path.join(@root, rel)

  def read!(rel) do
    case File.read(path(rel)) do
      {:ok, text} -> text
      {:error, reason} -> fail("missing source #{rel} (#{inspect(reason)})")
    end
  end

  def exists?(rel), do: File.exists?(path(rel))
  def dir?(rel), do: File.dir?(path(rel))

  def wildcard(pattern), do: pattern |> path() |> Path.wildcard() |> Enum.sort()

  def fail(message) do
    IO.puts(:stderr, "build failed: " <> message)
    System.halt(1)
  end

  def ast!(rel) do
    case Code.string_to_quoted(read!(rel), file: rel) do
      {:ok, ast} -> ast
      {:error, reason} -> fail("cannot parse #{rel}: #{inspect(reason)}")
    end
  end

  @doc "First literal @moduledoc string in the file (a module that hides its docs gives nil)."
  def moduledoc(ast) do
    {_, found} =
      Macro.prewalk(ast, nil, fn
        {:@, _, [{:moduledoc, _, [doc]}]} = node, nil when is_binary(doc) -> {node, doc}
        node, acc -> {node, acc}
      end)

    found
  end

  def shortdoc(ast) do
    {_, found} =
      Macro.prewalk(ast, nil, fn
        {:@, _, [{:shortdoc, _, [doc]}]} = node, nil when is_binary(doc) -> {node, doc}
        node, acc -> {node, acc}
      end)

    found
  end

  @doc "The value of a module attribute with a literal value, evaluated."
  def attribute(ast, name) do
    {_, found} =
      Macro.prewalk(ast, nil, fn
        {:@, _, [{^name, _, [value]}]} = node, nil -> {node, value}
        node, acc -> {node, acc}
      end)

    case found do
      nil -> nil
      value -> value |> Code.eval_quoted() |> elem(0)
    end
  end

  @doc """
  Public functions and macros with a documentation string, in source order:
  `%{name:, arity:, signature:, spec:, doc:}`. `@doc false` and undocumented ones are left out.
  """
  def functions(ast) do
    body =
      case module_body(ast) do
        {:__block__, _, exprs} -> exprs
        nil -> []
        single -> [single]
      end

    {funs, _} = Enum.reduce(body, {[], %{doc: nil, spec: nil}}, &collect/2)

    funs
    |> Enum.reverse()
    |> Enum.uniq_by(&{&1.name, &1.arity})
  end

  defp module_body(ast) do
    {_, found} =
      Macro.prewalk(ast, nil, fn
        {:defmodule, _, [_, [do: body]]} = node, nil -> {node, body}
        node, acc -> {node, acc}
      end)

    found
  end

  defp collect({:@, _, [{:doc, _, [doc]}]}, {acc, pending}), do: {acc, %{pending | doc: doc}}

  defp collect({:@, _, [{:spec, _, [spec]}]}, {acc, %{spec: nil} = pending}),
    do: {acc, %{pending | spec: spec}}

  defp collect({kind, _, [head | _]}, {acc, %{doc: doc} = pending})
       when kind in [:def, :defmacro] and is_binary(doc) do
    {name, args} = name_and_args(head)

    entry = %{
      name: name,
      arity: length(args),
      signature: Macro.to_string({name, [], args}),
      spec: pending.spec && Macro.to_string(pending.spec),
      doc: doc
    }

    {[entry | acc], %{doc: nil, spec: nil}}
  end

  defp collect({kind, _, _}, {acc, _}) when kind in [:def, :defp, :defmacro, :defmacrop],
    do: {acc, %{doc: nil, spec: nil}}

  defp collect(_other, state), do: state

  defp name_and_args({:when, _, [head | _]}), do: name_and_args(head)
  defp name_and_args({name, _, args}) when is_list(args), do: {name, args}
  defp name_and_args({name, _, _}), do: {name, []}

  @doc "The leading `#` comment block of a file (after a shebang), as plain text lines."
  def leading_comment(rel) do
    read!(rel)
    |> String.split("\n")
    |> Enum.drop_while(&String.starts_with?(&1, "#!"))
    |> Enum.take_while(&String.starts_with?(&1, "#"))
    |> Enum.map(&String.replace(&1, ~r/^# ?/, ""))
  end

  @doc "The first comment block that follows the moduledoc line of a module (`@moduledoc false`)."
  def inline_comment_block(rel, after_pattern) do
    lines = read!(rel) |> String.split("\n")

    lines
    |> Enum.drop_while(&(not String.contains?(&1, after_pattern)))
    |> Enum.drop(1)
    |> Enum.take_while(&String.match?(&1, ~r/^\s*#/))
    |> Enum.map(&String.replace(&1, ~r/^\s*# ?/, ""))
  end
end
