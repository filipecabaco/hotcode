defmodule Hotcode.CLI.Main do
  @moduledoc false
  # Entry point of the stand-alone `hotcode` command (an escript, shipped in the CI image):
  # everything that does not need your project, so a pipeline can sign and push an envelope
  # without compiling anything. `build` and `deploy` compile your code, so they stay Mix
  # tasks, run inside your project.

  @version Mix.Project.config()[:version]

  @commands %{
    "sign" => Mix.Tasks.Hotcode.Sign,
    "push" => Mix.Tasks.Hotcode.Push,
    "status" => Mix.Tasks.Hotcode.Status,
    "rollback" => Mix.Tasks.Hotcode.Rollback,
    "describe" => Mix.Tasks.Hotcode.Describe,
    "wait" => Mix.Tasks.Hotcode.Wait,
    "promote" => Mix.Tasks.Hotcode.Promote,
    "resume" => Mix.Tasks.Hotcode.Resume,
    "gen-key" => Mix.Tasks.Hotcode.GenKey
  }

  def main(argv) do
    :erlang.halt(run(argv), flush: true)
  end

  # the exit code of a command
  defp run(argv) do
    dispatch(argv)
    0
  rescue
    e -> crashed(e, argv)
  catch
    :exit, {:shutdown, n} when is_integer(n) -> n
  end

  defp crashed(e, argv) do
    message = "hotcode: " <> Exception.message(e)
    IO.puts(:stderr, message)

    if "--json" in argv do
      error = %{kind: :error, message: message, exit_code: 1}
      IO.puts(Hotcode.JSON.encode!(%{ok: false, error: Hotcode.CLI.jsonable(error)}))
    end

    1
  end

  @doc false
  def dispatch(["--version"]), do: IO.puts("hotcode " <> @version)
  def dispatch(["version"]), do: IO.puts("hotcode " <> @version)
  def dispatch([]), do: usage(0)
  def dispatch(["help" | _]), do: usage(0)
  def dispatch(["--help" | _]), do: usage(0)

  def dispatch([cmd | rest]) when cmd in ["build", "deploy"] do
    Hotcode.CLI.init(json: "--json" in rest)

    Hotcode.CLI.fail(
      :usage,
      "`#{cmd}` compiles your project, so it runs inside it: `mix hotcode.#{cmd} ...` " <>
        "(this command signs, pushes and inspects what was built)"
    )
  end

  def dispatch([cmd | args]) do
    case @commands do
      %{^cmd => task} -> task.run(args)
      _ -> Hotcode.CLI.fail(:usage, "unknown command #{inspect(cmd)}; try `hotcode help`")
    end
  end

  defp usage(_) do
    IO.puts("""
    hotcode #{@version}

      hotcode describe ENVELOPE|MANIFEST.json [--json]
      hotcode sign ENVELOPE --key FILE|env:NAME [--yes] [--json]
      hotcode push ENVELOPE TARGET [--key FILE|env:NAME] [--dry-run] [--local] [--wait-for-old-code 60s] [--cookie C|env:NAME] [--cacert PEM] [--json]
      hotcode push ENVELOPE --targets FILE|- | --target URL[,KEY=VALUE...] ... | --targets-cmd CMD --key FILE|env:NAME
        [--canary N] [--canary-match KEY=VALUE ...] [--soak 5m] [--max-parallel N] [--max-failures N] [--health-url URL] [--health-timeout 30s]
        [--group-by KEY] [--group-order V1,V2] [--rollback-file F | --no-rollback] [--wait-for-old-code 60s] [--dry-run] [--cacert PEM] [--json]
      hotcode rollback TARGET --key FILE|env:NAME [--local] [--cookie C|env:NAME] [--out F | --file F] [--json]
      hotcode status TARGET [--spread] [--key FILE|env:NAME] [--cookie C|env:NAME] [--cacert PEM] [--json]
      hotcode status --targets FILE|- | --target URL ... | --targets-cmd CMD --key FILE|env:NAME [--json]
      hotcode wait TARGET [--done | --halted] [--timeout 30m] [--interval 5s] [--key ...] [--cookie ...] [--json]
      hotcode promote TARGET --key FILE|env:NAME [--version V] [--out F | --file F] [--cookie ...] [--json]
      hotcode resume TARGET --key FILE|env:NAME [--version V] [--out F | --file F] [--cookie ...] [--json]
      hotcode gen-key NAME [--dir DIR]

    TARGET is https://host:4747, a node name (app@host), or a target reached through a tunnel:
    k8s://NAMESPACE/KIND/NAME (kubectl port-forward), ssh://USER@HOST (ssh -L), cmd:COMMAND
    (any command forwarding {port}). After a deploy or rollback, k8s:// records the release in a
    ConfigMap (--no-record to skip). A push is refused while the workload rolls out another image
    (unless --during-rollout), and over nodes on different patches (unless --allow-uneven). Building a patch runs in your
    project: mix hotcode.build TARGET --out patch.hcp (or --manifest manifest.json, saved with
    mix hotcode.manifest when the release was built). --targets pushes to a fleet of nodes that
    are not an Erlang cluster, one by one: canary, soak, health checks, undo on failure.

    --cacert PEM (or HOTCODE_CACERT) trusts a private CA for https; HOTCODE_COOKIE, HOTCODE_CLI_HOST
    configure distribution.

    exit codes: 0 ok, 2 usage, 3 node unreachable, 4 refused, 5 roll failed (wait: halted),
    6 wait timed out with the spread still going, 1 other
    """)
  end
end
