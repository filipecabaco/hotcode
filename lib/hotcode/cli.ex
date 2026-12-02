defmodule Hotcode.CLI do
  @moduledoc false
  # Shared plumbing for the mix tasks.

  @doc "Private keys named with `--key` (repeatable)."
  def keys(opts),
    do: opts |> Keyword.get_values(:key) |> Enum.map(&Hotcode.Trust.read_private_key!/1)

  def client(target, opts) do
    if String.starts_with?(target, "http") do
      case keys(opts) do
        [key | _] ->
          Hotcode.Client.new(target, key: key)

        [] ->
          Mix.raise("an http target needs --key (a private key file) to authenticate the request")
      end
    else
      node = String.to_atom(target)
      [_, host] = String.split(target, "@")
      type = if String.contains?(host, "."), do: :longnames, else: :shortnames
      {:ok, _} = Node.start(:"hotcode_cli_#{System.unique_integer([:positive])}@#{host}", type)
      if opts[:cookie], do: Node.set_cookie(String.to_atom(opts[:cookie]))
      Node.connect(node) || Mix.raise("cannot connect to #{target} (cookie? epmd?)")
      Hotcode.Client.new(node)
    end
  end

  def compile_dirs do
    build_path = Mix.Project.build_path()

    for path <- Path.wildcard(Path.join(build_path, "lib/*/ebin")) do
      {path |> Path.dirname() |> Path.basename() |> String.to_atom(), path}
    end ++ [{:consolidated, Path.join(build_path, "consolidated")}]
  end

  def show(term), do: inspect(term, pretty: true, limit: 15, printable_limit: 80)

  def print_summary(s) do
    Mix.shell().info(
      "patch #{s.version}: #{length(s.changed)} changed, #{length(s.new)} new, #{length(s.removed)} removed (#{s.bytes} bytes)"
    )

    for b <- Map.get(s, :bumps, []),
        do: Mix.shell().info("  dependency #{b.app} #{b.from} -> #{b.to} (#{b.kind})")

    for m <- s.changed ++ s.new, do: Mix.shell().info("  ~ #{m}")
    for m <- s.removed, do: Mix.shell().info("  - #{m}")

    if s[:skipped] not in [nil, []] do
      Mix.shell().info(
        "  not shipped: #{length(s.skipped)} module(s) differ but are outside the node's allowed_prefixes " <>
          "(often a dependency built in another directory): #{Enum.join(Enum.take(s.skipped, 4), ", ")}" <>
          if(length(s.skipped) > 4, do: ", ...", else: "")
      )
    end
  end

  def print_plan(plan) do
    get = fn m, k -> Map.get(m, k) || Map.get(m, Atom.to_string(k)) end
    Mix.shell().info("#{get.(plan, :processes)} process(es) will be suspended and migrated")

    for f <- get.(plan, :findings) || [],
        do: Mix.shell().info("  [#{get.(f, :severity)}] #{get.(f, :message)}")
  end
end
