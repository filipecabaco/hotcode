defmodule Hotcode.E2E do
  @moduledoc false
  # Real OS processes: a node (`mix run`), a dev checkout, the real `mix hotcode.*` tasks and a
  # real TCP client. Nothing here calls into Hotcode; everything is done from the outside.

  @root Path.expand("../..", __DIR__)

  def root, do: @root

  @doc "A fresh working directory."
  def workdir(name) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "hotcode_e2e_#{name}_#{:erlang.unique_integer([:positive])}_#{:crypto.strong_rand_bytes(3) |> Base.encode16()}"
      )

    File.mkdir_p!(dir)
    dir
  end

  # A port for a node to bind, seconds from now, in another OS process. It is chosen BELOW the
  # kernel's ephemeral range: a port from `listen(0)` is free only until the next `bind(0)` on the
  # machine (the node's own distribution listener, the next `free_port`), and a node that cannot
  # bind its port exits on boot. Nothing takes a port from this range unless asked for it, and a
  # port is never handed out twice in one run (tcp and http of one node must differ).
  @ports 20_000..29_999

  def free_port do
    port = Enum.random(@ports)
    given = :persistent_term.get({__MODULE__, :ports}, MapSet.new())

    with false <- MapSet.member?(given, port),
         {:ok, s} <- :gen_tcp.listen(port, ip: {127, 0, 0, 1}) do
      :gen_tcp.close(s)
      :persistent_term.put({__MODULE__, :ports}, MapSet.put(given, port))
      port
    else
      _ -> free_port()
    end
  end

  def env, do: [{"HOTCODE_PATH", @root}]

  def copy(from, to) do
    # a dependency swapped a moment after it was compiled: wait for the clock to tick over
    if Path.basename(to) == "dep", do: Process.sleep(1_100)
    File.mkdir_p!(Path.dirname(to))
    File.cp_r!(from, to)
    # Mix decides what to recompile by modification time: files copied from an older checkout
    # would look older than the build they replace, and a version bump would be ignored
    for path <- Path.wildcard(Path.join(to, "**/*"), match_dot: true),
        File.regular?(path),
        do: File.touch!(path)
  end

  @doc "Runs a command; returns `{output, exit_status}`."
  def cmd(exe, args, dir, extra_env \\ []) do
    System.cmd(exe, args, cd: dir, env: env() ++ extra_env, stderr_to_stdout: true)
  end

  @doc "Like `cmd/4` but stdout only (stderr discarded): for commands whose stdout is JSON."
  def cmd_stdout(exe, args, dir, extra_env \\ []) do
    System.cmd("sh", ["-c", ~s(exec "$0" "$@" 2>/dev/null), exe | args],
      cd: dir,
      env: env() ++ extra_env
    )
  end

  def mix!(args, dir, extra_env \\ []) do
    case cmd("mix", args, dir, extra_env) do
      {out, 0} -> out
      {out, st} -> raise "mix #{Enum.join(args, " ")} failed (#{st}) in #{dir}:\n#{out}"
    end
  end

  def gen_key(work, project_dir, name) do
    keys = Path.join(work, "keys")
    mix!(["hotcode.gen_key", name, "--dir", keys], project_dir)

    %{
      public: keys |> Path.join("#{name}.pub") |> File.read!() |> String.trim(),
      private: Path.join(keys, "#{name}.key")
    }
  end

  @doc "A path dependency with a supervision tree, written under `dir`."
  def library(dir, name, deps) do
    mod = Macro.camelize(name)
    File.mkdir_p!(Path.join([dir, name, "lib"]))

    File.write!(Path.join([dir, name, "mix.exs"]), """
    defmodule #{mod}.MixProject do
      use Mix.Project
      def project, do: [app: :#{name}, version: "1.0.0", deps: #{deps}]
      def application, do: [mod: {#{mod}, []}]
    end
    """)

    File.write!(Path.join([dir, name, "lib/#{name}.ex"]), """
    defmodule #{mod} do
      use Application
      def start(_, _), do: Supervisor.start_link([], strategy: :one_for_one)
      def v, do: 1
    end
    """)
  end

  @doc """
  Starts `mix run --no-halt` in `dir`, or the program given (`{path, args}`); returns a handle for
  `stop_node/1`.
  """
  def start_node(dir, extra_env, ports, program \\ nil) do
    {exe, args} = program || {System.find_executable("mix"), ["run", "--no-halt"]}

    env =
      Enum.map(env() ++ extra_env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: args,
        cd: dir,
        env: env
      ])

    for p <- ports, do: wait_for(p, port, 240)
    %{port: port, ports: ports}
  end

  def stop_node(%{port: port, ports: ports}) do
    started =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> [Integer.to_string(pid)]
        nil -> []
      end

    # looked up while the ports are still open: afterwards nothing leads to the VM
    pids = Enum.uniq(started ++ Enum.flat_map(ports, &listeners/1))
    for pid <- started, do: System.cmd("kill", [pid])

    Process.sleep(400)

    # the BEAM under `mix run` outlives the port's pid: find it by the port it listens on
    # (needs `lsof`; the CI workflow installs it)
    kill_listeners(ports, [])

    # the next node on these ports must be a NEW VM: wait until the old one has let go (a test
    # that restarts a node would otherwise talk to the dying one and pass without a re-apply).
    # A VM that is slow to shut down (a loaded machine, a container) is given a few seconds, then
    # killed outright.
    for p <- ports do
      unless closed?(p, 15) do
        kill_listeners([p], ["-9"])
        wait_closed(p, 40)
      end
    end

    # a VM closes its ports before it exits, and keeps its node name until it has: a new node of
    # that name started in between is refused ("seems to be in use by another Erlang node")
    for pid <- pids, not exited?(pid, 75) do
      System.cmd("kill", ["-9", pid], stderr_to_stdout: true)
      exited?(pid, 25)
    end

    :ok
  end

  defp exited?(pid, tries) do
    case System.cmd("kill", ["-0", pid], stderr_to_stdout: true) do
      {_, 0} when tries > 0 ->
        Process.sleep(200)
        exited?(pid, tries - 1)

      {_, status} ->
        status != 0
    end
  end

  defp kill_listeners(ports, kill_args) do
    for p <- ports, pid <- listeners(p), do: System.cmd("kill", kill_args ++ [pid])
    :ok
  end

  # the OS pids listening on `port`; none without `lsof`
  defp listeners(port) do
    if lsof = System.find_executable("lsof") do
      {pids, _} = System.cmd(lsof, ["-nP", "-t", "-iTCP:#{port}", "-sTCP:LISTEN"])
      String.split(pids, "\n", trim: true)
    else
      []
    end
  end

  defp closed?(port, tries) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [], 200) do
      {:ok, s} ->
        :gen_tcp.close(s)

        if tries > 0 do
          Process.sleep(200)
          closed?(port, tries - 1)
        else
          false
        end

      {:error, _} ->
        true
    end
  end

  defp wait_closed(port, tries) do
    unless closed?(port, tries),
      do: raise("the node did not stop: port #{port} is still open (is lsof installed?)")

    :ok
  end

  defp wait_for(tcp, node_port, tries) do
    flush(node_port)

    case :gen_tcp.connect(~c"127.0.0.1", tcp, [], 500) do
      {:ok, s} ->
        :gen_tcp.close(s)

      {:error, _} when tries > 0 ->
        Process.sleep(500)
        wait_for(tcp, node_port, tries - 1)

      {:error, r} ->
        raise "node did not open port #{tcp}: #{inspect(r)}"
    end
  end

  defp flush(port) do
    receive do
      {^port, {:exit_status, s}} ->
        raise "node exited early (#{s}):\n#{Process.get({:node_out, port}, "")}"

      {^port, {:data, d}} ->
        Process.put({:node_out, port}, Process.get({:node_out, port}, "") <> d)
        flush(port)

      {^port, _} ->
        flush(port)
    after
      0 -> :ok
    end
  end

  # -- a line-based TCP client ------------------------------------------------------------

  def connect(port) do
    {:ok, s} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false])
    s
  end

  @doc "Sends one line and returns the reply line (without the newline)."
  def ask(sock, line \\ "go") do
    :ok = :gen_tcp.send(sock, line <> "\n")
    {:ok, reply} = :gen_tcp.recv(sock, 0, 5_000)
    String.trim(reply)
  end

  def alive?(sock) do
    case :gen_tcp.recv(sock, 0, 0) do
      {:error, :timeout} -> true
      {:error, _} -> false
      {:ok, _} -> true
    end
  end
end
