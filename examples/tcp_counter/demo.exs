#!/usr/bin/env elixir
#
# The real workflow, end to end, with the real mix tasks:
#
#   elixir examples/tcp_counter/demo.exs            (takes about a minute the first time)
#
# What happens:
#   1. two copies of this project are made: the "node" (what runs in production) and
#      "dev" (your working copy). They need separate _build directories: a deploy made
#      from the directory the node runs from would be refused, because the code on disk
#      would no longer be what is loaded, so rollback could not be guaranteed
#   2. a signing key is generated; the node is told only its PUBLIC half
#   3. the node starts and a TCP client connects and counts
#   4. version 2 of the session (one new struct field) is deployed over HTTP with
#      `mix hotcode.deploy`; the client's connection is never touched
#   5. `mix hotcode.rollback` undoes it
#
# Needs: mix and elixir on PATH, network for `mix deps.get`. Pass --keep to keep the
# working directories for inspection.

defmodule Demo do
  @tcp 4040
  @http 4750

  def say(text), do: IO.puts("\n\e[1m#{text}\e[0m")
  def note(text), do: IO.puts("  #{text}")

  def run(keep?) do
    root = Path.expand(__DIR__)
    hotcode = Path.expand("../..", root)

    work =
      Path.join(
        System.tmp_dir!(),
        "hotcode_tcp_counter_#{:erlang.unique_integer([:positive])}_#{:crypto.strong_rand_bytes(3) |> Base.encode16()}"
      )

    node_dir = Path.join(work, "node")
    dev_dir = Path.join(work, "dev")
    env = [{"HOTCODE_PATH", hotcode}]

    for port <- [@tcp, @http],
        not port_free?(port),
        do: raise("port #{port} is in use; stop whatever listens there and try again")

    say("1. Two copies of the project: the node (production) and dev (your checkout)")
    for dir <- [node_dir, dev_dir], do: copy_project(root, dir)
    note("node: #{node_dir}")
    note("dev:  #{dev_dir}")

    for dir <- [node_dir, dev_dir] do
      mix(["deps.get"], dir, env)
      mix(["compile"], dir, env)
    end

    say("2. A signing key. The node will only ever see the PUBLIC half")
    keys = Path.join(work, "keys")
    mix(["hotcode.gen_key", "alice", "--dir", keys], dev_dir, env) |> indent()
    public_key = keys |> Path.join("alice.pub") |> File.read!() |> String.trim()
    private_key = Path.join(keys, "alice.key")

    say("3. Start the node (version 1) and open a TCP connection to it")
    store = Path.join(work, "store")

    node =
      start_node(node_dir, env ++ [{"DEMO_PUBKEY", public_key}, {"DEMO_STORE", store}])

    try do
      {:ok, client} =
        :gen_tcp.connect(~c"127.0.0.1", @tcp, [:binary, packet: :line, active: false])

      note("client connected, local port #{elem(:inet.sockname(client) |> elem(1), 1)}")
      note("client: inc      -> #{ask(client, "inc")}")
      note("client: inc      -> #{ask(client, "inc")}")
      note("client: version  -> #{ask(client, "version")}")

      say("4. Without a key, the deploy endpoint tells a stranger nothing")
      {_, status} = http_status("http://127.0.0.1:#{@http}/manifest")
      note("GET /manifest with no signature -> HTTP #{status}")

      say("5. Change the code (version 2 adds a field to the session struct) and deploy it")

      File.cp!(
        Path.join(dev_dir, "versions/v2/session.ex"),
        Path.join(dev_dir, "lib/tcp_counter/session.ex")
      )

      note("$ mix hotcode.deploy http://127.0.0.1:#{@http} --key alice.key")

      out =
        mix(["hotcode.deploy", "http://127.0.0.1:#{@http}", "--key", private_key], dev_dir, env)

      out
      |> String.split("\n")
      |> Enum.filter(
        &String.contains?(&1, ["patch", " ~ ", "process", "\"migrated\"", "\"ms\"", "\"ok\""])
      )
      |> Enum.each(&note/1)

      say("6. The SAME connection, never reconnected: new code, old count")
      note("client: version  -> #{ask(client, "version")}")

      note(
        "client: get      -> #{ask(client, "get")}       (the count survived: the struct was migrated)"
      )

      note("client: inc      -> #{ask(client, "inc")}")

      note(
        "client: history  -> #{ask(client, "history")}   (the new field exists, starting empty for the old count)"
      )

      say("7. Roll it back (a signed request, like the deploy)")
      mix(["hotcode.rollback", "http://127.0.0.1:#{@http}", "--key", private_key], dev_dir, env)
      note("client: version  -> #{ask(client, "version")}")
      note("client: get      -> #{ask(client, "get")}")

      say("8. What the node recorded")

      store
      |> Path.join("audit.log")
      |> File.stream!()
      |> Enum.each(fn line ->
        e = JSON.decode!(line)

        note(
          "#{String.pad_trailing(e["event"], 18)} by=#{inspect(e["signers"] || e["by"] || [])} #{e["version"] || ""}"
        )
      end)
    after
      stop_node(node)
      if keep?, do: IO.puts("\nkept: #{work}"), else: File.rm_rf(work)
    end

    say("Done: a code change, a rollback, one TCP connection, never dropped.")
  end

  # -- plumbing ----------------------------------------------------------------------

  defp copy_project(from, to) do
    File.mkdir_p!(to)

    for entry <- ["mix.exs", "config", "lib", "versions"],
        do: File.cp_r!(Path.join(from, entry), Path.join(to, entry))
  end

  defp mix(args, dir, env) do
    {out, status} = System.cmd("mix", args, cd: dir, env: env, stderr_to_stdout: true)
    if status != 0, do: raise("mix #{Enum.join(args, " ")} failed:\n#{out}")
    out
  end

  defp indent(text),
    do:
      text
      |> String.split("\n", trim: true)
      |> Enum.reject(&String.starts_with?(&1, "==>"))
      |> Enum.each(&note/1)

  defp start_node(dir, env) do
    env = Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    exe = System.find_executable("mix")

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["run", "--no-halt"],
        cd: dir,
        env: env
      ])

    wait_for(@tcp, port)
    wait_for(@http, port)
    note("node is up (TCP #{@tcp}, deploy endpoint #{@http})")
    port
  end

  defp stop_node(port) do
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         do: System.cmd("kill", [Integer.to_string(pid)])

    Process.sleep(500)
  end

  defp wait_for(tcp_port, node_port, tries \\ 120) do
    flush(node_port)

    case :gen_tcp.connect(~c"127.0.0.1", tcp_port, [], 500) do
      {:ok, s} ->
        :gen_tcp.close(s)

      {:error, _} when tries > 0 ->
        Process.sleep(500)
        wait_for(tcp_port, node_port, tries - 1)

      {:error, reason} ->
        raise "node did not open port #{tcp_port}: #{inspect(reason)}"
    end
  end

  defp flush(port) do
    receive do
      {^port, {:exit_status, s}} -> raise "node exited early with status #{s}"
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  defp ask(client, text) do
    :ok = :gen_tcp.send(client, text <> "\n")
    {:ok, line} = :gen_tcp.recv(client, 0, 3_000)
    String.trim(line)
  end

  defp http_status(url) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, {{_, status, _}, _, _}} = :httpc.request(:get, {String.to_charlist(url), []}, [], [])
    {url, status}
  end

  defp port_free?(port) do
    case :gen_tcp.listen(port, ip: {127, 0, 0, 1}) do
      {:ok, s} -> :gen_tcp.close(s) && true
      {:error, _} -> false
    end
  end
end

Demo.run("--keep" in System.argv())
