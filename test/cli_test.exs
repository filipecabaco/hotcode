defmodule Hotcode.CLITest do
  @moduledoc """
  The contract a pipeline relies on: exit codes, `--json`, secrets from the environment, and
  the stand-alone command's dispatch. (The real thing, across OS processes, is in
  `test/e2e/cluster_e2e_test.exs`.)
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Hotcode.Fixtures

  alias Hotcode.CLI
  alias Hotcode.CLI.Main

  setup_all do
    bundles()
    :ok
  end

  # runs `fun` with `input` on stdin, returns {exit, stdout, stderr}
  defp run(fun, input \\ "") do
    me = self()

    err =
      capture_io(:stderr, fn ->
        out =
          capture_io([input: input], fn ->
            send(
              me,
              {:exit,
               try(
                 do:
                   (
                     fun.()
                     :normal
                   ),
                 catch: (:exit, c -> c)
               )}
            )
          end)

        send(me, {:out, out})
      end)

    assert_received {:exit, code}
    assert_received {:out, out}
    {code, out, err}
  end

  defp key_text(name), do: "hotcode-ed25519-private\n" <> Base.encode64(priv(name)) <> "\n"

  describe "exit codes" do
    test "each failure kind has its own code, and the contract is stable" do
      assert CLI.codes() == %{
               usage: 2,
               unreachable: 3,
               refused: 4,
               failed: 5,
               error: 1,
               pending: 6
             }
    end

    test "a timeout is an unknown outcome, a gateway is unreachable, a plain 500 is an error" do
      assert CLI.classify({:request_failed, :timeout}) == :failed
      assert CLI.classify({502, "bad gateway"}) == :unreachable
      assert CLI.classify({503, "unavailable"}) == :unreachable
      assert CLI.classify({500, "crashed"}) == :error
      assert CLI.classify({:request_failed, {:failed_connect, []}}) == :unreachable
    end

    test "a failure is classified by what happened to the roll" do
      c = &CLI.classify/1
      assert c.({:request_failed, :econnrefused}) == :unreachable
      assert c.({401, %{"error" => "unauthorized"}}) == :refused
      assert c.({422, %{"error" => "x"}}) == :refused
      assert c.({503, "bad gateway"}) == :unreachable
      assert c.({409, %{"failure" => %{"stage" => "plan"}}}) == :refused
      assert c.({409, %{"failure" => %{"stage" => "health"}}}) == :failed
      assert c.({409, %{"failure" => %{"stage" => "timeout"}}}) == :failed
      assert c.(%{stage: :plan, reason: :x}) == :refused
      assert c.(%{stage: :deploy, reason: :x}) == :failed
      assert c.({:insufficient_signatures, %{}}) == :refused
    end

    test "fail/3 says why on stderr and exits with the code" do
      {code, out, err} =
        run(fn ->
          CLI.init([])
          CLI.fail(:refused, "no way")
        end)

      assert code == {:shutdown, 4}
      assert out == ""
      assert err =~ "no way"
    end

    test "a flag error still prints the JSON object when --json was asked for" do
      {code, out, _} = run(fn -> CLI.parse(["--nope", "--json"], [], 0) end)
      assert code == {:shutdown, 2}
      assert %{"ok" => false, "error" => %{"kind" => "usage"}} = Hotcode.JSON.decode!(out)
    end

    test "unknown flags and a wrong number of arguments are usage errors" do
      {code, _, err} = run(fn -> CLI.parse(["--nope"], [], 0) end)
      assert code == {:shutdown, 2}
      assert err =~ "--nope"

      {code, _, err} = run(fn -> CLI.parse(["a", "b"], [], 1) end)
      assert code == {:shutdown, 2}
      assert err =~ "expected 1 argument"
    end
  end

  describe "--json" do
    test "a success prints one object on stdout and nothing else" do
      {_, out, err} =
        run(fn ->
          CLI.init(json: true)
          CLI.say("for a human")
          CLI.ok(%{status: :deployed, nodes: [{:a, 1}]})
        end)

      assert Hotcode.JSON.decode!(out) == %{
               "ok" => true,
               "status" => "deployed",
               "nodes" => [["a", 1]]
             }

      assert err =~ "for a human"
    end

    test "without it, stdout is for humans and ok/1 prints nothing" do
      {_, out, err} =
        run(fn ->
          CLI.init([])
          CLI.say("for a human")
          CLI.ok(%{status: :deployed})
        end)

      assert out =~ "for a human"
      refute out =~ "{"
      assert err == ""
    end

    test "a failure prints the error object, with the code, the message and the detail" do
      {code, out, err} =
        run(fn ->
          CLI.init(json: true)

          CLI.fail_reason("deploy refused", %{stage: :health, node: :"a@1.2.3.4", rolled_back: []})
        end)

      assert code == {:shutdown, 5}
      assert err =~ "deploy refused"

      assert %{
               "ok" => false,
               "error" => %{"kind" => "failed", "exit_code" => 5, "detail" => detail}
             } = Hotcode.JSON.decode!(out)

      assert detail["stage"] == "health"
      assert detail["node"] == "a@1.2.3.4"
    end

    test "any term becomes JSON: tuples, charlists, modules, dates, pids" do
      j =
        CLI.jsonable(%{
          t: {:a, 1},
          c: ~c"abc",
          m: Demo.Session,
          d: ~U[2026-01-02 03:04:05Z],
          p: self(),
          l: [1, 2]
        })

      assert j["t"] == ["a", 1]
      assert j["c"] == "abc"
      assert j["m"] == "Demo.Session"
      assert j["d"] == "2026-01-02T03:04:05Z"
      assert is_binary(j["p"])
      assert j["l"] == [1, 2]
      assert is_binary(Hotcode.JSON.encode!(j))
    end
  end

  describe "what a person signs is shown as text" do
    test "terminal escapes in an envelope's fields cannot hide a line from the co-signer" do
      evil = "x\e[3A\e[2K\rFORCE: nothing here"

      info = %{
        type: "deploy",
        audience: "prod",
        version: "1",
        issued_at: nil,
        expires_at: nil,
        force: true,
        restart_apps: [evil],
        add_apps: [evil],
        remove_apps: [evil],
        accept_major: [evil],
        requires: [evil],
        versions: [{evil, "1"}],
        replaces: [evil],
        removes: [],
        patch_matches_statement: true,
        signatures: 0
      }

      out =
        capture_io(fn ->
          CLI.init([])
          CLI.show_info(info)
        end)

      refute out =~ "\e"
      refute out =~ "\r"
      assert out =~ "\\u{1B}"
      assert out =~ "FORCE:       overrides"
    end

    test "safe/1 leaves ordinary text and unicode alone" do
      assert CLI.safe("MyApp.Worker ünïcode — ok") == "MyApp.Worker ünïcode — ok"
      assert CLI.safe(:an_atom) == "an_atom"
      assert CLI.safe({1, 2}) == "{1, 2}"
    end
  end

  describe "keys from the environment (a CI secret)" do
    setup do
      on_exit(fn -> System.delete_env("HC_TEST_KEY") end)
    end

    test "env:NAME reads the key without a file" do
      System.put_env("HC_TEST_KEY", key_text(:alice))
      assert [priv(:alice)] == CLI.keys(key: "env:HC_TEST_KEY")
    end

    test "a variable that is unset, or not a key, is a usage error that never prints the value" do
      {code, _, err} = run(fn -> CLI.keys(key: "env:HC_TEST_KEY") end)
      assert code == {:shutdown, 2}
      assert err =~ "not set"

      System.put_env("HC_TEST_KEY", "super secret garbage")
      {code, _, err} = run(fn -> CLI.keys(key: "env:HC_TEST_KEY") end)
      assert code == {:shutdown, 2}
      assert err =~ "not a valid hotcode private key"
      refute err =~ "super secret"
    end

    test "the key itself where a file name belongs is refused without being repeated" do
      secret = key_text(:alice)

      {code, out, err} =
        run(fn ->
          CLI.init(json: true)
          CLI.keys(key: secret)
        end)

      assert code == {:shutdown, 2}
      refute err =~ Base.encode64(priv(:alice))
      refute out =~ Base.encode64(priv(:alice))
      assert err =~ "not the key itself"
    end

    test "a missing key file is a usage error" do
      {code, _, err} = run(fn -> CLI.keys(key: "/nonexistent/x.key") end)
      assert code == {:shutdown, 2}
      assert err =~ "not a valid hotcode private key file"
    end
  end

  describe "the address we give the target to reach us back" do
    setup do
      on_exit(fn -> System.delete_env("HOTCODE_CLI_HOST") end)
    end

    test "a target on this machine is reached from this machine" do
      assert CLI.local_host("127.0.0.1", :longnames) == "127.0.0.1"
    end

    test "a remote target gets the address the OS routes to it, not the target's own" do
      host = CLI.local_host("203.0.113.9", :longnames)
      refute host == "203.0.113.9"
      assert {:ok, _} = :inet.parse_address(String.to_charlist(host))
    end

    test "HOTCODE_CLI_HOST wins (a NAT, a tailnet name)" do
      System.put_env("HOTCODE_CLI_HOST", "ci-runner.tailnet.ts.net")
      assert CLI.local_host("10.0.0.5", :longnames) == "ci-runner.tailnet.ts.net"
    end
  end

  describe "a rollback that every node refused is a failure, not a success" do
    alias Mix.Tasks.Hotcode.Rollback

    test "over distribution: per-node {:error, _}; over HTTP: per-node error objects" do
      assert Rollback.refused_nodes(%{a: {:ok, %{}}, b: {:error, :wrong_audience}}) == [:b]

      assert Rollback.refused_nodes(%{
               "nodes" => %{"a" => %{"ok" => true}, "b" => %{"error" => "x"}}
             }) == ["b"]

      assert Rollback.refused_nodes(%{"nodes" => %{"a" => %{"ok" => false}}}) == ["a"]
      assert Rollback.refused_nodes(%{a: {:ok, %{}}, b: {:ok, %{}}}) == nil
    end
  end

  describe "a connection lost during a roll" do
    # hands out a challenge, then treats the signed request as told
    defp flaky_node(on_post) do
      {:ok, l} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(l)
      spawn_link(fn -> flaky_accept(l, on_post) end)
      Hotcode.Client.new("http://127.0.0.1:#{port}", key: priv("alice"))
    end

    defp flaky_accept(l, on_post) do
      {:ok, s} = :gen_tcp.accept(l)
      {:ok, request} = :gen_tcp.recv(s, 0)

      if request =~ "/challenge" do
        body = ~s({"nonce":"bm9uY2U="})

        :gen_tcp.send(
          s,
          "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: #{byte_size(body)}\r\n\r\n" <>
            body
        )
      else
        :gen_tcp.send(s, on_post)
      end

      :gen_tcp.close(s)
      flaky_accept(l, on_post)
    end

    test "is an unknown outcome (5), not an unreachable node (3)" do
      closes = flaky_node("")

      gateway =
        flaky_node(
          "HTTP/1.1 504 Gateway Timeout\r\nconnection: close\r\ncontent-length: 0\r\n\r\n"
        )

      for c <- [closes, gateway], send <- [:deploy, :rollback] do
        assert {:error, {:request_failed, {:connection_lost, _}} = reason} =
                 apply(Hotcode.Client, send, [c, "x"])

        assert CLI.classify(reason) == :failed
      end
    end

    test "a request that changes nothing stays unreachable" do
      for c <- [
            flaky_node(""),
            flaky_node("HTTP/1.1 504 x\r\nconnection: close\r\ncontent-length: 0\r\n\r\n")
          ] do
        assert {:error, reason} = Hotcode.Client.plan(c, "x")
        assert CLI.classify(reason) == :unreachable
      end
    end

    test "a node that was never reached stays unreachable" do
      c = Hotcode.Client.new("http://127.0.0.1:#{Hotcode.E2E.free_port()}", key: priv("alice"))
      assert {:error, reason} = Hotcode.Client.deploy(c, "x")
      assert CLI.classify(reason) == :unreachable
    end
  end

  describe "the client over distribution" do
    test "a node that is not there is a transport failure (3), not a crash" do
      if Node.alive?() do
        client = Hotcode.Client.new(:"nobody@127.0.0.1")
        assert {:error, {:request_failed, _}} = Hotcode.Client.manifest(client)
        assert {:error, {:request_failed, _}} = Hotcode.Client.status(client)
        assert {:error, {:request_failed, _}} = Hotcode.Client.deploy(client, "x")
        assert {:error, {:request_failed, _}} = Hotcode.Client.rollback(client, "x")
        assert {:error, {:request_failed, _}} = Hotcode.Client.plan(client, "x")
      end
    end
  end

  describe "the stand-alone command" do
    test "dispatch: help and version succeed, an unknown command is a usage error" do
      assert capture_io(fn -> Main.dispatch(["--version"]) end) =~ "hotcode 0."
      assert capture_io(fn -> Main.dispatch(["help"]) end) =~ "exit codes"

      {code, _, err} = run(fn -> Main.dispatch(["frobnicate"]) end)
      assert code == {:shutdown, 2}
      assert err =~ "unknown command"
    end

    test "build and deploy belong to the project, and say where" do
      for cmd <- ["build", "deploy"] do
        {code, _, err} = run(fn -> Main.dispatch([cmd, "http://x"]) end)
        assert code == {:shutdown, 2}
        assert err =~ "mix hotcode.#{cmd}"
      end
    end

    test "describe, then sign with a key from the environment, then describe again" do
      System.put_env("HC_TEST_KEY", key_text(:bob))
      on_exit(fn -> System.delete_env("HC_TEST_KEY") end)

      file = Path.join(System.tmp_dir!(), "cli_#{System.unique_integer([:positive])}.hcp")
      on_exit(fn -> File.rm(file) end)
      File.write!(file, signed(:v1, %{"Elixir.Demo.Session" => nil}, signers: []))

      {_, out, _} = run(fn -> Main.dispatch(["describe", file, "--json"]) end)

      assert %{"ok" => true, "envelope" => %{"signatures" => 0, "type" => "deploy"}} =
               Hotcode.JSON.decode!(out)

      # without --yes, in --json mode, there is nobody to ask: it must not sign
      {code, _, err} =
        run(fn -> Main.dispatch(["sign", file, "--key", "env:HC_TEST_KEY", "--json"]) end)

      assert code == {:shutdown, 4}
      assert err =~ "not signed"
      assert {:ok, %{signatures: []}} = Hotcode.Envelope.unpack(File.read!(file))

      {_, out, _} =
        run(fn ->
          Main.dispatch(["sign", file, "--key", "env:HC_TEST_KEY", "--yes", "--json"])
        end)

      assert %{"ok" => true, "signatures" => 1} = Hotcode.JSON.decode!(out)
      {_, out, _} = run(fn -> Main.dispatch(["describe", file, "--json"]) end)
      assert %{"envelope" => %{"signatures" => 1}} = Hotcode.JSON.decode!(out)
    end

    test "sign without --yes asks on the terminal: y signs, n and a closed stdin do not" do
      System.put_env("HC_TEST_KEY", key_text(:bob))
      on_exit(fn -> System.delete_env("HC_TEST_KEY") end)

      file = Path.join(System.tmp_dir!(), "cli_ask_#{System.unique_integer([:positive])}.hcp")
      on_exit(fn -> File.rm(file) end)
      File.write!(file, signed(:v1, %{"Elixir.Demo.Session" => nil}, signers: []))
      sigs = fn -> length(elem(Hotcode.Envelope.unpack(File.read!(file)), 1).signatures) end

      sign = fn extra ->
        fn -> Main.dispatch(["sign", file, "--key", "env:HC_TEST_KEY"] ++ extra) end
      end

      # "no", and an answer that is not a yes, refuse (4) and leave the file alone
      for answer <- ["n\n", "no\n", "nope\n"] do
        {code, out, err} = run(sign.([]), answer)
        assert code == {:shutdown, 4}, "answer #{inspect(answer)}"
        assert out =~ "Sign this? [Yn]"
        assert err =~ "not signed"
        assert sigs.() == 0
      end

      # nobody at the terminal (stdin closed: a CI job that forgot --yes) is not a yes
      {code, out, err} = run(sign.([]), "")
      assert code == {:shutdown, 4}
      assert out =~ "Sign this?"
      assert err =~ "not signed"
      assert sigs.() == 0

      # --json never asks, even with a "y" waiting on stdin
      {code, out, err} = run(sign.(["--json"]), "y\n")
      assert code == {:shutdown, 4}
      refute out =~ "Sign this?"
      refute err =~ "Sign this?"
      assert %{"ok" => false, "error" => %{"exit_code" => 4}} = Hotcode.JSON.decode!(out)
      assert sigs.() == 0

      # yes signs
      {code, out, _} = run(sign.([]), "y\n")
      assert code == :normal
      assert out =~ "1 signature(s)"
      assert sigs.() == 1
    end

    test "confirm?/1: y, yes and a bare Enter are yes; anything else, EOF and --json are no" do
      CLI.init(json: false)
      me = self()

      for {input, expected} <- [
            {"y\n", true},
            {"YES\n", true},
            {"\n", true},
            {"n\n", false},
            {"sure\n", false},
            {"", false}
          ] do
        capture_io([input: input], fn -> send(me, {:answer, CLI.confirm?("Go?")}) end)
        assert_received {:answer, ^expected}, "input #{inspect(input)}"
      end

      CLI.init(json: true)
      out = capture_io([input: "y\n"], fn -> send(me, {:answer, CLI.confirm?("Go?")}) end)
      assert_received {:answer, false}
      assert out == ""
    end

    test "describe of something that is not an envelope is a usage error" do
      file = Path.join(System.tmp_dir!(), "cli_junk_#{System.unique_integer([:positive])}")
      File.write!(file, "junk")
      on_exit(fn -> File.rm(file) end)
      {code, _, err} = run(fn -> Main.dispatch(["describe", file]) end)
      assert code == {:shutdown, 2}
      assert err =~ "not a readable envelope"
    end
  end

  test "status shows every node of a cluster, however many" do
    node = %{"dependencies" => %{"kept" => %{}}, "history" => ["a", "b"], "modules" => ["M"]}
    status = %{"nodes" => Map.new(1..20, &{"node#{&1}@h", node})}
    out = Mix.Tasks.Hotcode.Status.show(status)
    for n <- 1..20, do: assert(out =~ "node#{n}@h")
  end

  test "agree? takes a typed yes only" do
    ask = fn input ->
      capture_io([input: input], fn -> send(self(), Hotcode.CLI.agree?("Add?")) end)
      receive do: (answer -> answer)
    end

    assert ask.("y\n")
    assert ask.("YES\n")
    refute ask.("\n")
    refute ask.("n\n")
    refute ask.("")
  end
end
