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

  def free_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(s)
    :gen_tcp.close(s)
    port
  end

  def env, do: [{"HOTCODE_PATH", @root}]

  def copy(from, to) do
    File.mkdir_p!(Path.dirname(to))
    File.cp_r!(from, to)
  end

  @doc "Runs a command; returns `{output, exit_status}`."
  def cmd(exe, args, dir, extra_env \\ []) do
    System.cmd(exe, args, cd: dir, env: env() ++ extra_env, stderr_to_stdout: true)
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

  @doc "Starts `mix run --no-halt` in `dir`; returns a handle for `stop_node/1`."
  def start_node(dir, extra_env, ports) do
    env =
      Enum.map(env() ++ extra_env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    port =
      Port.open({:spawn_executable, System.find_executable("mix")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["run", "--no-halt"],
        cd: dir,
        env: env
      ])

    for p <- ports, do: wait_for(p, port, 240)
    %{port: port, ports: ports}
  end

  def stop_node(%{port: port, ports: ports}) do
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         do: System.cmd("kill", [Integer.to_string(pid)])

    Process.sleep(400)

    for p <- ports do
      {pids, _} =
        System.cmd("lsof", ["-nP", "-t", "-iTCP:#{p}", "-sTCP:LISTEN"], stderr_to_stdout: true)

      for pid <- String.split(pids, "\n", trim: true), do: System.cmd("kill", [pid])
    end

    Process.sleep(200)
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
      {^port, {:exit_status, s}} -> raise "node exited early (#{s})"
      {^port, _} -> flush(port)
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
