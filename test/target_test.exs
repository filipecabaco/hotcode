defmodule Hotcode.TargetTest do
  @moduledoc "Reaching a cluster on any platform: targets, tunnels, probes, the manifest generator."
  use ExUnit.Case, async: false
  import Plug.Test

  alias Hotcode.{Target, Tunnel}
  alias Hotcode.Target.{Command, Kube, SSH}

  defmodule CustomTarget do
    @behaviour Hotcode.Target
    @impl true
    def parse("acme://" <> name), do: {:ok, name}
    @impl true
    def tunnel(name), do: {:url, "http://#{name}.internal:4747"}
  end

  describe "resolving targets" do
    test "k8s://: namespace, kind (short names too), name, context, port" do
      assert {Kube, %Kube{namespace: "shop", kind: "statefulset", name: "web", port: 4747}} =
               Target.resolve("k8s://shop/sts/web")

      assert {Kube, %Kube{kind: "deployment", context: "prod-eu", port: 4800}} =
               Target.resolve("k8s://shop/deploy/web?context=prod-eu&port=4800")

      assert_raise ArgumentError, ~r/not a valid k8s: target/, fn ->
        Target.resolve("k8s://shop/web")
      end

      assert_raise ArgumentError, fn -> Target.resolve("k8s://shop/cronjob/web") end
    end

    test "ssh://: user, host, ssh port and the remote endpoint port" do
      assert {SSH, %SSH{user: "deploy", host: "10.0.0.5", ssh_port: 2222, port: 4800}} =
               Target.resolve("ssh://deploy@10.0.0.5:2222?port=4800")

      assert {SSH, %SSH{user: nil, host: "web-1", ssh_port: nil}} =
               t = Target.resolve("ssh://web-1")

      assert {:command, ["ssh", "-N" | rest]} = SSH.tunnel(elem(t, 1))
      assert "{port}:127.0.0.1:4747" in rest
      assert List.last(rest) == "web-1"
    end

    test "cmd:: split like a shell, and must forward {port}" do
      assert {Command, ["fly", "proxy", "{port}:4747", "-a", "my web"]} =
               Target.resolve(~s|cmd:fly proxy {port}:4747 -a "my web"|)

      assert_raise ArgumentError, fn -> Target.resolve("cmd:fly proxy 4747") end
    end

    test "http(s) URLs and node names are not adapter targets" do
      assert Target.resolve("https://host:4747") == nil
      assert Target.resolve("app@10.0.0.1") == nil
      assert Target.resolve(:"app@10.0.0.1") == nil
    end

    test "a project registers its own platform in config" do
      Application.put_env(:hotcode, :targets, %{"acme" => CustomTarget})

      try do
        resolved = Target.resolve("acme://web")
        assert {CustomTarget, "web"} = resolved
        assert {"http://web.internal:4747", nil} = Target.open(resolved)
        # no record/2: nothing to record, not an error
        assert Target.record(resolved, "1") == :ok
      after
        Application.delete_env(:hotcode, :targets)
      end
    end

    test "a Kubernetes pod target records nothing (a pod has no workload to annotate)" do
      {Kube, pod} = Target.resolve("k8s://shop/pod/web-0")
      assert Kube.record(pod, "123") == :ok
    end
  end

  describe "tunnels" do
    test "ready when the local port accepts a connection; closed afterwards" do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)

      # the "tunnel" is any long-running command; here the port is already served
      assert {url, handle} = Tunnel.open(["sleep", "30"], port: port)
      assert url == "http://127.0.0.1:#{port}"
      assert :ok = Tunnel.close(handle)
      :gen_tcp.close(listener)
    end

    test "{port} is substituted, and a command that exits is reported in its own words, at once" do
      {us, _} =
        :timer.tc(fn ->
          assert_raise RuntimeError, ~r/forwarding to \d+ refused/, fn ->
            Tunnel.open(["sh", "-c", "echo forwarding to $0 refused; exit 1", "{port}"])
          end
        end)

      # not the 30 s readiness timeout: the wrapper exits with the command
      assert us < 5_000_000
    end

    test "closing the tunnel stops its command" do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      pidfile = Path.join(System.tmp_dir!(), "tunnel_pid_#{System.unique_integer([:positive])}")

      {_url, handle} =
        Tunnel.open(["sh", "-c", "echo $$ > #{pidfile}; exec sleep 60"], port: port)

      pid = wait_for_file(pidfile) |> String.trim()
      assert {_, 0} = System.cmd("kill", ["-0", pid])

      :ok = Tunnel.close(handle)

      assert eventually(fn ->
               match?({_, s} when s != 0, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
             end)

      :gen_tcp.close(listener)
      File.rm(pidfile)
    end

    test "a missing tool says so" do
      assert_raise RuntimeError, ~r/not on the PATH/, fn ->
        Tunnel.open(["definitely-not-a-tunnel-tool", "{port}"])
      end
    end

    test "kubectl's own error comes through for k8s:// targets, at once" do
      fake = Path.join(System.tmp_dir!(), "fake_kubectl_#{System.unique_integer([:positive])}")
      File.write!(fake, "#!/bin/sh\necho 'error: pods \"web-0\" not found' >&2\nexit 1\n")
      File.chmod!(fake, 0o755)
      System.put_env("HOTCODE_KUBECTL", fake)

      try do
        {us, _} =
          :timer.tc(fn ->
            assert_raise RuntimeError, ~r/not found/, fn ->
              Target.open(Target.resolve("k8s://shop/pod/web-0"))
            end
          end)

        assert us < 5_000_000
      after
        System.delete_env("HOTCODE_KUBECTL")
        File.rm(fake)
      end
    end
  end

  describe "the k8s:// adapter against kubectl" do
    # a kubectl that answers `get` with a replica count and logs every call
    setup do
      dir = Path.join(System.tmp_dir!(), "fake_kubectl_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      log = Path.join(dir, "calls")
      fake = Path.join(dir, "kubectl")

      File.write!(fake, """
      #!/bin/sh
      printf "%s\\n" "$*" >> #{log}
      case "$*" in
        *configmap*) [ -n "$FAKE_FAIL" ] && { echo 'forbidden' >&2; exit 1; }; echo patched ;;
      esac
      """)

      File.chmod!(fake, 0o755)
      System.put_env("HOTCODE_KUBECTL", fake)

      on_exit(fn ->
        System.delete_env("HOTCODE_KUBECTL")
        System.delete_env("FAKE_FAIL")
        File.rm_rf(dir)
      end)

      {:ok, log: log}
    end

    test "what runs is recorded in a ConfigMap; the release is recorded as such", %{log: log} do
      t = Target.resolve("k8s://shop/deploy/web")
      assert Target.record(t, "7") == :recorded
      assert Target.record(t, nil) == :recorded

      [first, second] = log |> File.read!() |> String.split("\n", trim: true)

      assert first =~ "-n shop patch configmap web-hotcode-release --type merge"
      assert first =~ ~s("version":"7")
      assert first =~ ~s("workload":"deployment/web")
      assert second =~ ~s("version":"release")
    end

    test "kubectl failing: the record error is returned, not raised", %{log: log} do
      System.put_env("FAKE_FAIL", "1")
      t = Target.resolve("k8s://shop/sts/web?context=prod")
      assert {:error, out} = Target.record(t, "7")
      assert out =~ "forbidden"
      # the context reaches kubectl
      assert File.read!(log) =~ "-n shop --context prod patch configmap web-hotcode-release"
    end

    test "the tunnel is kubectl port-forward to the workload's endpoint port" do
      {Hotcode.Target.Kube, t} = Target.resolve("k8s://shop/sts/web?port=4800")

      assert {:command,
              [_kubectl, "-n", "shop", "port-forward", "statefulset/web", "{port}:4800"]} =
               Hotcode.Target.Kube.tunnel(t)
    end
  end

  describe "the cmd: adapter" do
    test "runs the command with a free port and is ready when that port listens" do
      # the "forwarder" is a tiny server on {port}: any tool that listens there works
      server =
        ~s|{ok, L} = gen_tcp:listen(list_to_integer(hd(init:get_plain_arguments())), [{reuseaddr, true}]), receive after infinity -> ok end.|

      erl = System.find_executable("erl")
      target = Target.resolve(~s|cmd:#{erl} -noshell -eval "#{server}" -extra {port}|)
      assert {Hotcode.Target.Command, _} = target
      assert Target.record(target, "2") == :ok

      assert {"http://127.0.0.1:" <> port, handle} = Target.open(target)
      assert String.to_integer(port) > 0
      assert :ok = Tunnel.close(handle)
    end
  end

  describe "Hotcode.Health" do
    setup do
      on_exit(fn -> Application.delete_env(:hotcode, :health_check) end)
    end

    test "healthy by default, and per the configured check" do
      assert Hotcode.Health.check() == :ok

      for {result, expected} <- [
            {:ok, :ok},
            {true, :ok},
            {false, {:error, {:unhealthy, false}}},
            {{:error, :db_down}, {:error, :db_down}},
            {:weird, {:error, {:unhealthy, :weird}}}
          ] do
        Application.put_env(:hotcode, :health_check, {Function, :identity, [result]})
        assert Hotcode.Health.check() == expected
      end
    end

    test "a check that raises is unhealthy, never a crash" do
      Application.put_env(:hotcode, :health_check, {String, :to_integer, ["nope"]})
      assert {:error, message} = Hotcode.Health.check()
      assert is_binary(message)
    end
  end

  describe "Hotcode.Probes" do
    test "liveness answers without touching anything; readiness follows Hotcode.ready?/0" do
      opts = Hotcode.Probes.init([])
      assert %{status: 200, halted: true} = Hotcode.Probes.call(conn(:get, "/healthz"), opts)
      # convergence in its default :report mode: nothing to catch up, always ready
      assert %{status: 200, resp_body: "ready"} = Hotcode.Probes.call(conn(:get, "/readyz"), opts)
      # anything else passes through
      assert %{halted: false, status: nil} = Hotcode.Probes.call(conn(:get, "/"), opts)
    end

    test "paths are configurable" do
      opts = Hotcode.Probes.init(live: "/livez", ready: "/ready")
      assert %{status: 200} = Hotcode.Probes.call(conn(:get, "/livez"), opts)
      assert %{halted: false} = Hotcode.Probes.call(conn(:get, "/healthz"), opts)
    end
  end

  describe "mix hotcode.gen.k8s" do
    setup do
      dir = Path.join(System.tmp_dir!(), "hotcode_gen_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    test "writes the manifests and the release env script, and refuses to overwrite", %{dir: dir} do
      Mix.shell(Mix.Shell.Process)

      File.cd!(dir, fn ->
        Mix.Tasks.Hotcode.Gen.K8s.run([
          "--name",
          "web",
          "--namespace",
          "shop",
          "--image",
          "web:1",
          "--udp-port",
          "4433",
          "--udp-port",
          "5353"
        ])

        yaml = File.read!("k8s/hotcode.yaml")
        assert yaml =~ "kind: StatefulSet"
        assert yaml =~ "image: web:1"
        assert yaml =~ "value: web-headless.shop.svc.cluster.local"
        assert yaml =~ "publishNotReadyAddresses: true"
        assert yaml =~ "resources: [pods/portforward]"
        # a deployer who could patch the workload could run any image
        assert yaml =~ "resourceNames: [web]\n    verbs: [get] #"
        assert yaml =~ "resourceNames: [web-hotcode-release]\n    verbs: [get, patch]"
        assert yaml =~ "kind: Group, name: hotcode-deployers"
        refute yaml =~ "pods/exec\n"
        assert yaml =~ "path: /readyz"

        # the NetworkPolicy, the Service and the Pod: UDP in all three
        assert yaml =~
                 "- ports: [{port: 4000}, {port: 4433, protocol: UDP}, {port: 5353, protocol: UDP}]"

        assert yaml =~ "{name: udp-4433, port: 4433, targetPort: 4433, protocol: UDP}"

        assert yaml =~
                 "            - {name: udp-4433, containerPort: 4433, protocol: UDP}\n" <>
                   "            - {name: udp-5353, containerPort: 5353, protocol: UDP}\n"

        assert_raise Mix.Error, ~r/port number/, fn ->
          Mix.Tasks.Hotcode.Gen.K8s.run(["--udp-port", "http"])
        end

        assert Enum.any?(
                 printed_lines(),
                 &(&1 =~ "convergence: [mode: :converge, after_ms: 10_000]")
               )

        env = File.read!("rel/env.sh.eex")
        assert env =~ ~s|RELEASE_NODE="<%= @release.name %>@${POD_IP:-127.0.0.1}"|
        assert env =~ "inet_dist_listen_min 9100"

        assert_raise Mix.Error, ~r/exists/, fn -> Mix.Tasks.Hotcode.Gen.K8s.run([]) end

        Mix.Tasks.Hotcode.Gen.K8s.run([
          "--namespace",
          "shop",
          "--service-account",
          "ci/deployer",
          "--force"
        ])

        assert File.read!("k8s/hotcode.yaml") =~
                 "- {kind: ServiceAccount, name: deployer, namespace: ci}"
      end)
    after
      Mix.shell(Mix.Shell.IO)
    end
  end

  defp wait_for_file(path, tries \\ 50) do
    case File.read(path) do
      {:ok, text} when text != "" -> text
      _ when tries > 0 -> Process.sleep(50) && wait_for_file(path, tries - 1)
      _ -> flunk("#{path} never appeared")
    end
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  defp printed_lines do
    receive do
      {:mix_shell, :info, [text]} -> String.split(text, "\n") ++ printed_lines()
    after
      0 -> []
    end
  end
end
