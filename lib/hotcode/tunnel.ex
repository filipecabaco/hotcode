defmodule Hotcode.Tunnel do
  @moduledoc """
  Runs a port-forwarding command for the length of one mix task (see `Hotcode.Target`).

  `"{port}"` in any argument becomes a free local port. The tunnel is ready when that port
  accepts a TCP connection, which works for any tool (`kubectl port-forward`, `ssh -L`,
  `fly proxy`, an SSM session) without parsing its output. The command runs under a small
  shell that kills it when this VM goes away, so a crashed task never leaves a tunnel behind.
  """

  @ready_timeout 30_000

  @doc """
  Opens the tunnel: `{"http://127.0.0.1:PORT", handle}`. Raises with the command's own output
  if it exits before the port opens, or after 30 s. Option `:port` picks the local port.
  """
  def open([exe | args], opts \\ []) do
    local = Keyword.get_lazy(opts, :port, &free_port/0)
    argv = Enum.map([exe | args], &String.replace(&1, "{port}", Integer.to_string(local)))
    executable = resolve!(hd(argv))

    # The shell waits on the command, so it exits (and we hear `exit_status`) as soon as the
    # command does: a tunnel that fails fails at once, with its output. A background watchdog
    # kills the command when our end of the port closes (the VM exited, or close/1). It reads
    # from fd 3: a non-interactive shell gives background jobs /dev/null as stdin.
    script =
      ~s|exec 3<&0; "$0" "$@" & pid=$!; { read _ <&3; kill $pid 2>/dev/null; } & | <>
        ~s|watch=$!; wait $pid; code=$?; kill $watch 2>/dev/null; exit $code|

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", script, executable | tl(argv)]
      ])

    deadline = System.monotonic_time(:millisecond) + @ready_timeout

    case await(port, local, "", deadline) do
      :ok ->
        {"http://127.0.0.1:#{local}", port}

      {:error, out} ->
        close(port)
        raise "tunnel `#{Enum.join(argv, " ")}` did not open: #{String.trim(out)}"
    end
  end

  # the receive only says what happened; the loop is decided outside it
  defp await(port, local, out, deadline) do
    event =
      receive do
        {^port, {:data, data}} -> {:output, data}
        {^port, {:exit_status, _}} -> :exited
      after
        100 -> :tick
      end

    case event do
      {:output, data} -> await(port, local, out <> data, deadline)
      :exited -> {:error, out}
      :tick -> check(port, local, out, deadline)
    end
  end

  defp check(port, local, out, deadline) do
    cond do
      listening?(local) -> :ok
      System.monotonic_time(:millisecond) > deadline -> {:error, out <> " (timed out)"}
      true -> await(port, local, out, deadline)
    end
  end

  defp listening?(local) do
    case :gen_tcp.connect(~c"127.0.0.1", local, [:binary, active: false], 200) do
      {:ok, s} ->
        :gen_tcp.close(s)
        true

      _ ->
        false
    end
  end

  @doc "Closes a tunnel opened by `open/2` (nil is a no-op)."
  def close(nil), do: :ok

  def close(port) when is_port(port) do
    if Port.info(port), do: Port.close(port)
    :ok
  catch
    _, _ -> :ok
  end

  defp resolve!(exe) do
    cond do
      String.contains?(exe, "/") and File.exists?(exe) -> exe
      found = System.find_executable(exe) -> found
      true -> raise "tunnel command `#{exe}` is not on the PATH"
    end
  end

  defp free_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, p} = :inet.port(s)
    :gen_tcp.close(s)
    p
  end
end
