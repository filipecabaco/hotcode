#!/usr/bin/env elixir
# Runs the CI test matrix locally, in docker, the way .github/workflows/ci.yml does.
#
#   elixir scripts/matrix.exs                 # every pair of the workflow
#   elixir scripts/matrix.exs 1.17:26 1.20:29 # chosen pairs
#
# Each pair gets a clean copy of the repository (no _build, no deps) and its own container,
# so nothing is shared with your machine's build. Logs: /tmp/hotcode_matrix/<elixir>-otp<otp>.log

root = Path.expand("..", __DIR__)
out = "/tmp/hotcode_matrix"
File.mkdir_p!(out)

workflow = File.read!(Path.join(root, ".github/workflows/ci.yml"))

all =
  Regex.scan(~r/\{ elixir: "([\d.]+)", otp: "(\d+)" \}/, workflow)
  |> Enum.map(fn [_, e, o] -> {e, o} end)
  |> Enum.uniq()

pairs =
  case System.argv() do
    [] -> all
    args -> Enum.map(args, fn a -> a |> String.split(":") |> List.to_tuple() end)
  end

steps =
  "apt-get update >/dev/null && apt-get install -y --no-install-recommends lsof >/dev/null" <>
    " && mix local.hex --force >/dev/null && mix local.rebar --force >/dev/null" <>
    " && mix deps.get >/dev/null && mix format --check-formatted && mix compile >/dev/null && mix hotcode.check --strict && mix test"

results =
  pairs
  |> Task.async_stream(
    fn {e, o} ->
      src = Path.join(out, "src-#{e}-otp#{o}")
      File.rm_rf!(src)
      File.mkdir_p!(src)

      {_, 0} =
        System.cmd(
          "rsync",
          ~w(-a --exclude _build --exclude deps --exclude .git --exclude cover
          --exclude tmp --exclude erl_crash.dump) ++ [root <> "/", src]
        )

      log = Path.join(out, "#{e}-otp#{o}.log")

      {output, status} =
        System.cmd(
          "docker",
          [
            "run",
            "--rm",
            "-e",
            "HOTCODE_REQUIRE_CLUSTER=1",
            "-v",
            "#{src}:/src",
            "-w",
            "/src",
            "elixir:#{e}-otp-#{o}",
            "sh",
            "-c",
            steps
          ],
          stderr_to_stdout: true
        )

      File.write!(log, output)
      File.rm_rf!(src)
      summary = output |> String.split("\n") |> Enum.find(&(&1 =~ ~r/(\d+ tests?, \d+ failures?|^Result: )/))
      {{e, o}, status, summary, log}
    end,
    max_concurrency: 2,
    timeout: :infinity
  )
  |> Enum.map(fn {:ok, r} -> r end)

for {{e, o}, status, summary, log} <- results do
  IO.puts(
    "#{if status == 0, do: "PASS", else: "FAIL"}  Elixir #{e} / OTP #{o}  #{summary || "(no test summary)"}  #{log}"
  )
end

if Enum.any?(results, fn {_, s, _, _} -> s != 0 end), do: System.halt(1)
