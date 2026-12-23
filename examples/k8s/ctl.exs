#!/usr/bin/env elixir
#
# Drives the hot-upgrade demo on a local Kubernetes (OrbStack) with the real Hotcode mix tasks.
#
#   elixir ctl.exs start       build the images, deploy Postgres + 3 pods (v1), start the swarm: the
#                              clients, in Docker containers OUTSIDE the cluster
#   elixir ctl.exs up          hot-deploy the next version to every pod
#   elixir ctl.exs down        signed rollback of the last deploy, on every pod
#   elixir ctl.exs goto N      up or down until the cluster runs version N
#   elixir ctl.exs status      `mix hotcode.status`: what each pod runs, whether they agree
#   elixir ctl.exs scale N     change the number of pods: a new one boots the image's code, then
#                              catches up with its peers (convergence) before it is Ready
#   elixir ctl.exs reset-clients  restart the client containers: reconnects and errors back to 0
#   elixir ctl.exs reset-metrics  zero the clients' errors and reconnects and the mesh's lost
#                              pings, in place: nothing restarts, nothing reconnects
#   elixir ctl.exs kill        delete a random pod: its replacement boots the image's release,
#                              catches up with its peers (convergence), and only then is Ready
#   elixir ctl.exs apps        ask every pod whether the added :beacon application runs (v13)
#   elixir ctl.exs bake        build an image of the version the cluster runs and roll it out
#                              (what CI should do after every hot deploy)
#   elixir ctl.exs panel       (re)start the control panel at http://localhost:4100 as a service
#                              that outlives this terminal: a launchd agent on macOS (restarted
#                              if it dies, back after a reboot), a detached process elsewhere
#   elixir ctl.exs panel stop  stop it
#   elixir ctl.exs stop        delete the namespace, the swarm, the builder container and the panel
#
# This script only picks versions and moves files. Everything Kubernetes-specific is Hotcode's
# own toolkit, run inside a container shaped like a CI deploy job (the image's build stage +
# kubectl, the cluster's kubeconfig):
#
#   mix hotcode.deploy   k8s://hotcode-demo/statefulset/demo --key ...   kubectl port-forward,
#   mix hotcode.rollback k8s://hotcode-demo/statefulset/demo --key ...   then the release is
#   mix hotcode.status   k8s://hotcode-demo/statefulset/demo --key ...   recorded in a ConfigMap
#
# The signing key is generated inside that container and never leaves it.
#
# Needs docker and kubectl, with the current context pointing at OrbStack's Kubernetes.
# Dashboard: http://localhost:4000

defmodule Live do
  @moduledoc false
  # A Collectable for System.cmd: prints each complete line at once (minus the compiler's
  # chatter about dependencies) and returns everything at the end.
  defstruct buf: "", all: []

  defimpl Collectable do
    def into(acc) do
      {acc,
       fn
         acc, {:cont, chunk} -> flush(%{acc | buf: acc.buf <> chunk, all: [chunk | acc.all]})
         acc, :done -> acc.all |> Enum.reverse() |> IO.iodata_to_binary()
         _, :halt -> :ok
       end}
    end

    defp flush(acc) do
      {complete, [rest]} = acc.buf |> String.split("\n") |> Enum.split(-1)

      for l <- complete,
          l != "",
          not String.match?(l, ~r/^(==> |\s*warning)|│|└/),
          do: IO.puts("  " <> l)

      %{acc | buf: rest}
    end
  end
end

defmodule Ctl do
  @root Path.expand(__DIR__)
  @repo Path.expand("../..", __DIR__)
  @ns "hotcode-demo"
  @target "k8s://hotcode-demo/statefulset/demo"
  @builder "hotcode-demo-builder"
  @swarm_label "hotcode-demo=swarm"
  @swarm_size 4
  @last 13
  # the applications a version adds to the running pods: the signers have to name them
  @adds %{13 => ["beacon"]}
  # releases the cluster is expected to stop, and what stops them; never part of another
  # version's code (v11 is built on v8)
  @bad %{
    9 =>
      {"migration_failed",
       "REFUSED, as intended: its migration raised, so the pod put everything back"},
    10 =>
      {~s|"stage" => "health"|,
       "CAUGHT by the health check, as intended: Demo.Health saw client errors on the upgraded " <>
         "pod,\nso the rollout stopped and Hotcode rolled back every pod it had upgraded"}
  }
  @changes %{
    1 => "baseline (green)",
    2 => "a struct in every live channel gains `peak`, migrated in place; a new metric (amber)",
    3 =>
      "the Reporter's state changes MEANING (Hotcode.Versioned upgrade/downgrade); bar charts (blue)",
    4 => "a NEW module, Demo.Insights, and a panel that uses it (pink)",
    5 => "the channel struct gains `recent`; every client becomes a live sparkline (orange)",
    6 => "the Reporter's state gains a memory history: a two-step migration chain (cyan)",
    7 => "a per-version node legend, to watch a rollout move (lime)",
    8 => "a light theme, swapped in under open pages (violet)",
    9 =>
      "REFUSED on purpose: its state migration raises, so every node keeps what it runs (yellow)",
    10 =>
      "a REGRESSION (sequence numbers skip): the health check catches it and Hotcode rolls it back by itself (red)",
    11 =>
      "the FIX for v10: healthy, so it rolls out pod by pod past every health check (emerald)",
    12 =>
      "the UDP server's PROCESS is replaced: same socket, same counts, no datagram lost (indigo)",
    13 =>
      "a NEW dependency with a supervision tree (:beacon), added and started on every pod (teal)"
  }

  def main(["start" | _]), do: start()
  def main(["up" | _]), do: with_run(&up/1)
  def main(["down" | _]), do: with_run(&down/1)
  def main(["goto", n | _]), do: with_run(&goto(&1, String.to_integer(n)))

  def main(["status" | _]) do
    if File.exists?(run_file()), do: status(read_run()), else: fail("not started")
  end

  def main(["apps" | _]), do: apps()
  def main(["versions" | _]), do: versions()
  def main(["reset-clients" | _]), do: with_run(fn _ -> reset_clients() end)
  def main(["scale", n | _]), do: with_run(fn _ -> scale(n) end)
  def main(["kill" | _]), do: with_run(&kill/1)
  def main(["reset-metrics" | _]), do: with_run(fn _ -> reset_metrics() end)
  def main(["bake" | _]), do: with_run(&bake/1)
  def main(["panel", "stop" | _]), do: panel_stop()
  def main(["panel" | _]), do: panel()
  def main(["stop" | _]), do: stop()

  def main(_) do
    IO.puts(
      "usage: elixir ctl.exs start | up | down | goto N | status | versions | scale N | kill | apps | reset-clients | reset-metrics | bake | panel [stop] | stop"
    )

    System.halt(2)
  end

  # -- start ----------------------------------------------------------------------------

  defp start do
    need("docker")
    need("kubectl")
    ctx = sh!("kubectl", ["config", "current-context"]) |> String.trim()
    if ctx != "orbstack", do: IO.puts("\e[33mnote: kubectl context is #{ctx}, not orbstack\e[0m")

    step(
      "images: hotcode-demo:v1 (the release) and hotcode-demo-deploy:v1 (build stage + kubectl)"
    )

    docker_build(["-t", "hotcode-demo:v1"])
    docker_build(["--target", "deploy", "-t", "hotcode-demo-deploy:v1"])

    # Host networking + the kubeconfig: inside, kubectl reaches the cluster exactly as on this
    # machine, and Hotcode's port-forwards listen on the same loopback mix talks to.
    step("the deploy container (like a CI job), and a signing key that never leaves it")
    sh("docker", ["rm", "-f", @builder])

    sh!("docker", [
      "run",
      "-d",
      "--name",
      @builder,
      "--network",
      "host",
      "-v",
      "#{Path.expand("~/.kube/config")}:/root/.kube/config:ro",
      "hotcode-demo-deploy:v1",
      "sleep",
      "infinity"
    ])

    exec!(["mix", "hotcode.gen_key", "operator", "--dir", "/build/keys"])
    pub = exec!(["cat", "/build/keys/operator.pub"]) |> String.trim()

    step("namespace, secret (cookie + PUBLIC key + database), Postgres, the StatefulSet")

    sh!("kubectl", ["create", "namespace", @ns, "--dry-run=client", "-o", "yaml"])
    |> apply_stdin()

    cookie = :crypto.strong_rand_bytes(24) |> Base.encode16(case: :lower)
    pg_password = :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)

    sh!("kubectl", [
      "-n",
      @ns,
      "create",
      "secret",
      "generic",
      "demo-secrets",
      "--dry-run=client",
      "-o",
      "yaml",
      "--from-literal=RELEASE_COOKIE=#{cookie}",
      "--from-literal=HOTCODE_PUBKEY=#{pub}",
      "--from-literal=POSTGRES_PASSWORD=#{pg_password}",
      "--from-literal=DATABASE_URL=ecto://postgres:#{pg_password}@postgres/demo"
    ])
    |> apply_stdin()

    sh!("kubectl", ["apply", "-f", Path.join(@root, "k8s/demo.yaml")])
    sh!("kubectl", ["-n", @ns, "rollout", "status", "statefulset/demo", "--timeout=300s"])
    # the swarm connects once and stays: start it after every pod is Ready, so the clients
    # spread over all of them (long-lived connections never rebalance by themselves)
    step("the swarm: #{@swarm_size} client containers, outside the cluster")
    # a pod is Ready a few seconds before the LoadBalancer sends it anything
    Process.sleep(5_000)
    start_swarm()

    write_run(%{"current" => 1, "stack" => []})
    panel()
    IO.puts("\nrunning v1. Dashboard: \e[1mhttp://localhost:4000\e[0m   next: elixir ctl.exs up")
  end

  # -- moving between versions ----------------------------------------------------------

  defp up(%{"current" => c}) when c >= @last, do: fail("already at the last version (v#{@last})")
  defp up(run), do: deploy(run, run["current"] + 1)

  defp down(%{"stack" => []}), do: fail("nothing to roll back: the cluster runs what it booted")

  defp down(%{"stack" => [from | rest]} = run) do
    to = List.first(rest, run["base"] || 1)
    step("down: v#{from} -> v#{to}  mix hotcode.rollback #{@target}")
    {_out, status} = exec_live(["mix", "hotcode.rollback", @target, "--key", key()])
    if status != 0, do: fail("rollback failed (exit #{status})")
    write_run(%{run | "current" => to, "stack" => rest})
    IO.puts("cluster now on v#{to}")
  end

  defp goto(_run, n) when n < 1 or n > @last, do: fail("versions are 1..#{@last}")

  # Up: ONE patch straight to N (Hotcode.Versioned runs every migration step in between).
  # Down: signed rollbacks, each restoring exactly the code and state before that deploy,
  # until the cluster is at or below N; then up again if it went below.
  defp goto(run, n) do
    cond do
      run["current"] == n ->
        IO.puts("the cluster runs v#{n}")

      n < run["current"] and run["stack"] != [] ->
        down(run)
        goto(read_run(), n)

      n < run["current"] ->
        fail(
          "v#{n} is older than the release the pods booted (v#{run["base"] || 1}): bake or restart"
        )

      true ->
        deploy(run, n)
    end
  end

  # the overlays that make up version v: every one up to v, but never a stopped release
  # (v10 and v11 are built on v8, not on the refused v9; v11 not on the caught v10)
  defp chain(v), do: for(o <- 2..v//1, o == v or not Map.has_key?(@bad, o), do: o)

  defp versions do
    current = if File.exists?(run_file()), do: read_run()["current"]

    for v <- 1..@last do
      mark = if v == current, do: "*", else: " "
      IO.puts("#{mark} v#{String.pad_trailing(Integer.to_string(v), 3)} #{@changes[v]}")
    end
  end

  defp deploy(run, v) do
    step("up: v#{run["current"]} -> v#{v}  #{@changes[v]}")
    install(v)
    t0 = System.monotonic_time(:millisecond)

    adds =
      for o <- chain(v), o > run["current"], app <- Map.get(@adds, o, []), do: ["--add-app", app]

    {out, status} =
      exec_live(["mix", "hotcode.deploy", @target, "--key", key()] ++ Enum.concat(adds))

    ms = System.monotonic_time(:millisecond) - t0

    if status != 0 do
      # put the builder back on what the cluster runs, so the next build diffs correctly
      install(run["current"])

      # stopped the way this release is meant to be stopped (and not, say, by a preflight)
      with {marker, message} <- @bad[v], true <- String.contains?(out, marker) do
        IO.puts("\n#{message}. The cluster still runs v#{run["current"]}.")
        System.halt(0)
      end

      fail("deploy of v#{v} REFUSED (exit #{status}); the cluster still runs v#{run["current"]}")
    end

    write_run(%{run | "current" => v, "stack" => [v | run["stack"]]})

    IO.puts(
      "cluster now on v#{v} (#{ms} ms: compile, build, sign, port-forward, roll over every pod)"
    )

    if adds != [], do: apps()
  end

  # Proof that an added application really runs: asked of every pod, beside its restart count
  # (0 means the pod was never replaced, so the application was started in the running VM).
  defp apps do
    step(":beacon on every pod")

    expr =
      ~S|started = List.keymember?(Application.started_applications(), :beacon, 0); | <>
        ~S|ticks = if started, do: apply(Beacon, :ticks, []), else: "-"; | <>
        ~S|IO.puts("BEACON started=#{started} ticks=#{ticks}")|

    for pod <- pods() do
      out = sh!("kubectl", ["-n", @ns, "exec", pod, "-c", "demo", "--", "bin/demo", "rpc", expr])
      [state] = Regex.run(~r/BEACON .*/, out) || ["?"]
      restarts = pod_field(pod, "{.status.containerStatuses[0].restartCount}")
      IO.puts("  #{pod}  restarts=#{restarts}  #{state}")
    end
  end

  defp pods do
    sh!("kubectl", [
      "-n",
      @ns,
      "get",
      "pods",
      "-l",
      "app=demo",
      "-o",
      "jsonpath={.items[*].metadata.name}"
    ])
    |> String.split()
  end

  # The builder's sources = the base, then each overlay up to v, in order. `docker cp` keeps
  # old modification times, and lib/demo.ex is the same size in most versions: without the touch,
  # Mix takes it for the file it already compiled, and the patch leaves it out.
  defp install(v) do
    exec!(["rm", "-rf", "/build/app/lib", "/build/app/vendor"])
    sh!("docker", ["cp", Path.join(@root, "lib"), "#{@builder}:/build/app/lib"])
    sh!("docker", ["cp", Path.join(@root, "mix.exs"), "#{@builder}:/build/app/mix.exs"])

    for o <- chain(v) do
      version = Path.join(@root, "versions/v#{o}")
      sh!("docker", ["cp", "#{version}/lib/.", "#{@builder}:/build/app/lib/"])

      # a version that changes the dependencies also brings its mix.exs and the new sources
      for extra <- ["mix.exs", "vendor"],
          path = Path.join(version, extra),
          File.exists?(path),
          do: sh!("docker", ["cp", path, "#{@builder}:/build/app/"])
    end

    exec!(~w(touch /build/app/mix.exs))
    exec!(~w(find /build/app/lib -name *.ex -exec touch {} +))
  end

  # -- status, scale, bake ----------------------------------------------------------------

  defp status(run) do
    IO.puts("ctl: the cluster was moved to v#{run["current"]} (#{@changes[run["current"]]})\n")
    {out, _} = exec(["mix", "hotcode.status", @target, "--key", key()])
    show(out)

    # not there before the first deploy
    record =
      sh!("kubectl", [
        "-n",
        @ns,
        "get",
        "configmap/demo-hotcode-release",
        "--ignore-not-found",
        "-o",
        "jsonpath={.data.version} at {.data.at}"
      ])

    IO.puts("\nrecorded in configmap/demo-hotcode-release: #{record}")
  end

  # The clients count errors and reconnects for as long as they live. New clients start at
  # zero: a clean slate before showing a regression. (This drops their sockets, on purpose.)
  defp reset_clients do
    step("restart the swarm: new clients, counters back to zero")
    start_swarm()
    IO.puts("clients reconnected; reconnects and errors start from 0")
  end

  # The users: plain Docker containers (the same image, ROLE=swarm), not pods. They come in from
  # outside, through the LoadBalancer, like anyone else, and share nothing with the cluster.
  defp start_swarm do
    stop_swarm()
    host = load_balancer(30)

    for _ <- 1..@swarm_size do
      # new ids each time, so a client is never taken for the one it replaces
      name = "swarm-" <> (:crypto.strong_rand_bytes(3) |> Base.encode16(case: :lower))

      env = [
        POD_NAME: name,
        ROLE: "swarm",
        SWARM_HOST: host,
        SWARM_CLIENTS: 16,
        SWARM_H1: 4,
        SWARM_H2: 4,
        SWARM_H3: 4,
        SWARM_UDP: 4,
        RELEASE_TMP: "/tmp",
        RELEASE_MODE: "interactive",
        ERL_FLAGS: "+S 1:1 +SDcpu 1:1 +SDio 1 +A 1 +sbwt none +sbwtdcpu none +sbwtdio none"
      ]

      sh!(
        "docker",
        ~w(run -d --name hotcode-demo-#{name} --label #{@swarm_label} --restart on-failure) ++
          ~w(--memory 128m --read-only --tmpfs /tmp --cap-drop ALL) ++
          ~w(--security-opt no-new-privileges) ++
          Enum.flat_map(env, fn {k, v} -> ["-e", "#{k}=#{v}"] end) ++ ["hotcode-demo:v1"]
      )
    end

    IO.puts("  #{@swarm_size} containers, calling #{host}")
  end

  defp stop_swarm do
    {ids, 0} = sh("docker", ["ps", "-aq", "--filter", "label=#{@swarm_label}"])

    case String.split(ids) do
      [] -> :ok
      ids -> sh!("docker", ["rm", "-f" | ids])
    end
  end

  # the address of the `demo` Service outside the cluster
  defp load_balancer(0), do: fail("the demo Service has no LoadBalancer address")

  defp load_balancer(tries) do
    path = "jsonpath={.status.loadBalancer.ingress[0]['ip','hostname']}"

    case sh!("kubectl", ["-n", @ns, "get", "service/demo", "-o", path]) |> String.trim() do
      "" ->
        Process.sleep(1_000)
        load_balancer(tries - 1)

      address ->
        address
    end
  end

  # Self-healing, the part Kubernetes cannot do alone: it replaces the pod, but from the IMAGE,
  # which runs the base release. Convergence pulls the patches it missed from its peers, and
  # /readyz keeps it out of the Service until it runs what they run.
  defp kill(run) do
    pods =
      sh!("kubectl", [
        "-n",
        @ns,
        "get",
        "pods",
        "-l",
        "app=demo",
        "-o",
        "jsonpath={.items[*].metadata.name}"
      ])
      |> String.split()

    pod = Enum.random(pods)
    uid = pod_field(pod, "{.metadata.uid}")

    step(
      "delete #{pod}: Kubernetes brings it back from the image (v#{run["base"] || 1}); the cluster runs v#{run["current"]}"
    )

    sh!("kubectl", ["-n", @ns, "delete", "pod", pod, "--wait=false"])
    t0 = System.monotonic_time(:millisecond)
    watch_replacement(pod, uid, t0, nil)

    {out, _} = exec(["mix", "hotcode.status", @target, "--key", key()])
    show(out)
  end

  defp watch_replacement(pod, old_uid, t0, last) do
    s = div(System.monotonic_time(:millisecond) - t0, 1000)
    if s > 240, do: fail("#{pod} was not Ready after 240 s")

    phase =
      case pod_field(
             pod,
             ~s|{.metadata.uid} {.status.phase} {.status.conditions[?(@.type=="Ready")].status}|
           ) do
        ^old_uid <> _ ->
          "the old pod is terminating (its clients reconnect to other pods)"

        "" ->
          "gone; waiting for the replacement"

        line ->
          case String.split(line) do
            [_, "Running", "True"] ->
              :ready

            [_, "Running" | _] ->
              "the replacement booted the image's release and is catching up with its peers (not Ready yet)"

            [_, phase | _] ->
              "the replacement is #{phase}"

            _ ->
              "waiting for the replacement"
          end
      end

    cond do
      phase == :ready ->
        IO.puts("  #{s}s  #{pod} is Ready: it caught up before taking traffic")

      phase != last ->
        IO.puts("  #{s}s  #{phase}")
        Process.sleep(1000)
        watch_replacement(pod, old_uid, t0, phase)

      true ->
        Process.sleep(1000)
        watch_replacement(pod, old_uid, t0, last)
    end
  end

  defp pod_field(pod, path) do
    case sh("kubectl", ["-n", @ns, "get", "pod", pod, "-o", "jsonpath=#{path}"]) do
      {out, 0} -> String.trim(out)
      _ -> ""
    end
  end

  # In place, on every pod at once (Demo.Tables.reset_cluster/0, over the cluster's own
  # distribution): no pod or client restarts, so a deploy that follows starts from a clean slate
  # with every connection, table and process it had.
  defp reset_metrics do
    step("reset the demo's counters on every pod (nothing restarts, nothing reconnects)")

    out =
      sh!("kubectl", [
        "-n",
        @ns,
        "exec",
        "demo-0",
        "-c",
        "demo",
        "--",
        "bin/demo",
        "rpc",
        "IO.inspect(Demo.Tables.reset_cluster())"
      ])

    # the VM's notice that the image has no SCTP library is noise here
    case Regex.run(~r/%\{reset: (\d+), unreachable: (.*)\}/, out) do
      [_, n, "[]"] -> IO.puts("  #{n} pods reset")
      [_, n, bad] -> IO.puts("  #{n} pods reset; unreachable: #{bad}")
      nil -> fail("reset failed:\n#{out}")
    end

    IO.puts("clients zero their errors and reconnects on their next reading")
  end

  defp scale(n) do
    step("scale the StatefulSet to #{n}")
    sh!("kubectl", ["-n", @ns, "scale", "statefulset/demo", "--replicas=#{n}"])
    t0 = System.monotonic_time(:millisecond)
    # Ready means caught up: /readyz (Hotcode.Probes) answers 503 until convergence is level
    sh!("kubectl", ["-n", @ns, "rollout", "status", "statefulset/demo", "--timeout=300s"])
    IO.puts("all #{n} pods Ready after #{div(System.monotonic_time(:millisecond) - t0, 1000)} s")
    status(read_run())
  end

  defp bake(run) do
    v = run["current"]
    # a tag per bake: the same tag twice would not change the StatefulSet, and restart nothing
    image = "hotcode-demo:v#{v}-baked-#{System.os_time(:second)}"
    step("bake v#{v} into #{image} and roll the StatefulSet onto it")
    releases = hot_releases()

    IO.puts(
      "  the image declares the hot-deployed releases it contains: #{Enum.join(releases, " ")}"
    )

    docker_build([
      "--build-arg",
      "DEMO_OVERLAYS=#{Enum.join(chain(v), " ")}",
      "--build-arg",
      "HOTCODE_RELEASES=#{Enum.join(releases, " ")}",
      "-t",
      image
    ])

    sh!("kubectl", [
      "-n",
      @ns,
      "set",
      "image",
      "statefulset/demo",
      "demo=#{image}",
      "migrate=#{image}"
    ])

    sh!("kubectl", ["-n", @ns, "rollout", "status", "statefulset/demo", "--timeout=300s"])
    # the image IS v; nothing left to roll back to by hand
    write_run(Map.merge(run, %{"stack" => [], "base" => v}))

    IO.puts(
      "every pod now boots v#{v} from its image; their stored patches were dropped as superseded"
    )
  end

  # what the pods run as hot patches now (newest first), and what earlier bakes declared
  defp hot_releases do
    out =
      sh!("kubectl", [
        "-n",
        @ns,
        "exec",
        "demo-0",
        "-c",
        "demo",
        "--",
        "bin/demo",
        "rpc",
        ~s|s = Hotcode.Loader.status(); IO.puts("RELEASES " <> Enum.join(Enum.uniq(s.history ++ Map.get(s, :releases, [])), " "))|
      ])

    case Regex.run(~r/^RELEASES ?(.*)$/m, out) do
      [_, list] -> String.split(list)
      nil -> fail("could not read the releases the cluster runs:\n#{out}")
    end
  end

  defp stop do
    sh("kubectl", ["delete", "namespace", @ns, "--wait=false"])
    sh("docker", ["rm", "-f", @builder])
    stop_swarm()
    File.rm(run_file())
    panel_stop()
    IO.puts("deleted namespace #{@ns}, the swarm and the builder container (images kept)")
  end

  # -- control panel ----------------------------------------------------------------------

  # The panel is a long-lived local server, so it runs as a service of this machine rather than
  # of whichever terminal started it. It gets this shell's PATH (docker, kubectl, elixir) and
  # the run file's location, so it drives the same demo as the commands typed here.
  @panel_port 4100
  @label "dev.hotcode.demo-panel"

  defp panel do
    panel_stop(quiet: true)

    argv = [
      System.find_executable("elixir"),
      Path.join(@root, "control.exs"),
      "--port",
      "#{@panel_port}"
    ]

    env = %{
      "PATH" => System.get_env("PATH"),
      "HOME" => System.user_home!(),
      "DEMO_RUN" => run_file()
    }

    case :os.type() do
      {:unix, :darwin} -> launchd_start(argv, env)
      _ -> detached_start(argv, env)
    end

    if wait_port(@panel_port, 120),
      do:
        IO.puts(
          "control panel: \e[1mhttp://localhost:#{@panel_port}\e[0m   (log: #{panel_log()})"
        ),
      else: fail("the control panel did not come up; see #{panel_log()}")
  end

  defp panel_stop(opts \\ []) do
    case :os.type() do
      {:unix, :darwin} ->
        sh("launchctl", ["bootout", "gui/#{uid()}/#{@label}"])
        File.rm(plist())

      _ ->
        with {:ok, pid} <- File.read(pid_file()), do: sh("kill", [String.trim(pid)])
        File.rm(pid_file())
    end

    unless opts[:quiet], do: IO.puts("control panel stopped")
  end

  # KeepAlive: launchd restarts it if it exits; RunAtLoad + ~/Library/LaunchAgents: back at login
  defp launchd_start(argv, env) do
    item = fn v ->
      "<string>#{v |> String.replace("&", "&amp;") |> String.replace("<", "&lt;")}</string>"
    end

    env_xml = for {k, v} <- env, into: "", do: "<key>#{k}</key>#{item.(v)}"

    File.mkdir_p!(Path.dirname(plist()))

    File.write!(plist(), """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>Label</key><string>#{@label}</string>
      <key>ProgramArguments</key><array>#{Enum.map_join(argv, item)}</array>
      <key>WorkingDirectory</key>#{item.(@root)}
      <key>EnvironmentVariables</key><dict>#{env_xml}</dict>
      <key>RunAtLoad</key><true/>
      <key>KeepAlive</key><true/>
      <key>StandardOutPath</key>#{item.(panel_log())}
      <key>StandardErrorPath</key>#{item.(panel_log())}
    </dict></plist>
    """)

    sh!("launchctl", ["bootstrap", "gui/#{uid()}", plist()])
  end

  # nohup + its own session: the panel survives the terminal (not a reboot)
  defp detached_start([exe | args], env) do
    cmd = Enum.map_join([exe | args], " ", &shell_quote/1)

    script =
      "cd #{shell_quote(@root)} && nohup setsid #{cmd} >> #{shell_quote(panel_log())} 2>&1 < /dev/null & echo $!"

    {pid, 0} = System.cmd("sh", ["-c", script], env: env)
    File.write!(pid_file(), String.trim(pid))
  end

  defp wait_port(_port, 0), do: false

  defp wait_port(port, tries) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [], 500) do
      {:ok, s} -> :gen_tcp.close(s) || true
      _ -> Process.sleep(1000) && wait_port(port, tries - 1)
    end
  end

  defp uid, do: sh!("id", ["-u"]) |> String.trim()
  defp plist, do: Path.expand("~/Library/LaunchAgents/#{@label}.plist")
  defp pid_file, do: Path.join(System.tmp_dir!(), "hotcode_k8s_demo.panel.pid")

  defp panel_log,
    do:
      if(:os.type() == {:unix, :darwin},
        do: Path.expand("~/Library/Logs/hotcode-demo-panel.log"),
        else: Path.join(System.tmp_dir!(), "hotcode-demo-panel.log")
      )

  defp shell_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  # -- plumbing -------------------------------------------------------------------------

  # Runs a mix task in the builder and prints its output as it happens (the control panel
  # streams this), minus the compiler's chatter.
  defp exec_live(args),
    do:
      sh("docker", ["exec", "-e", "MIX_ENV=prod", "-w", "/build/app", @builder | args],
        into: %Live{}
      )

  # what the mix task said, without the compiler's chatter
  defp show(out) do
    for l <- String.split(out, "\n"),
        l != "",
        not String.match?(l, ~r/^(Compiling|Generated|==> |\s*warning|\s*│|\s*└)/),
        do: IO.puts("  " <> l)
  end

  defp key, do: "/build/keys/operator.key"

  defp docker_build(args),
    do: sh!("docker", ["build", "-q", "-f", Path.join(@root, "Dockerfile")] ++ args ++ [@repo])

  defp exec(args),
    do: sh("docker", ["exec", "-e", "MIX_ENV=prod", "-w", "/build/app", @builder | args])

  defp exec!(args) do
    case exec(args) do
      {out, 0} -> out
      {out, s} -> fail("#{Enum.join(args, " ")} failed in the builder (exit #{s}):\n#{out}")
    end
  end

  defp apply_stdin(yaml) do
    tmp = Path.join(System.tmp_dir!(), "hotcode-demo-#{System.unique_integer([:positive])}.yaml")
    File.write!(tmp, yaml)
    sh!("kubectl", ["apply", "-f", tmp])
    File.rm(tmp)
  end

  defp sh(cmd, args, opts \\ []), do: System.cmd(cmd, args, [stderr_to_stdout: true] ++ opts)

  defp sh!(cmd, args) do
    case sh(cmd, args) do
      {out, 0} -> out
      {out, s} -> fail("#{cmd} #{Enum.join(args, " ")} failed (exit #{s}):\n#{out}")
    end
  end

  def run_file,
    do: System.get_env("DEMO_RUN") || Path.join(System.tmp_dir!(), "hotcode_k8s_demo.run.json")

  # One command at a time, whoever runs it (a terminal, the control panel): two deploys at
  # once would each build against what the other is changing.
  defp with_run(fun) do
    unless File.exists?(run_file()), do: fail("not started: run `elixir ctl.exs start`")
    lock = run_file() <> ".lock"

    case File.write(lock, System.pid(), [:exclusive]) do
      :ok ->
        :ok

      {:error, :eexist} ->
        pid = File.read!(lock) |> String.trim()

        if match?({_, 0}, sh("kill", ["-0", pid])),
          do: fail("another ctl.exs command is running (pid #{pid}); wait for it to finish"),
          else: File.write!(lock, System.pid())
    end

    # removed when the command ends; after System.halt (fail/1) it stays, and the pid check
    # above treats it as stale
    try do
      fun.(read_run())
    after
      File.rm(lock)
    end
  end

  defp read_run, do: run_file() |> File.read!() |> JSON.decode!()
  defp write_run(run), do: File.write!(run_file(), JSON.encode!(run))

  defp step(text), do: IO.puts("\n\e[1m#{text}\e[0m")

  defp fail(text) do
    IO.puts(:stderr, "\e[31m#{text}\e[0m")
    System.halt(1)
  end

  defp need(tool), do: System.find_executable(tool) || fail("`#{tool}` must be on PATH")
end

Ctl.main(System.argv())
