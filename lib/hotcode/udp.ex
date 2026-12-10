defmodule Hotcode.UDP do
  @moduledoc """
  Opens a UDP socket in a way that survives the process being replaced.

  A UDP server binds its port in `init/1`. When `Hotcode.Swap` replaces it, or
  `Hotcode.AppSwap` restarts its application, the old socket is kept open in the
  `Hotcode.Holder`, so no datagram is lost. But the replacement's own `init/1` then runs
  `:gen_udp.open/2` on a port that is still bound, and fails with `:eaddrinuse`. (TCP does not
  meet this: its listener and its connections are different sockets, and only connections are
  handed over.)

  `open/2` is `:gen_udp.open/2`, except in that situation, where it returns the socket that is
  being handed over:

      def init(port) do
        {:ok, socket} = Hotcode.UDP.open(port, [:binary, active: true])
        {:ok, %{socket: socket}}
      end

  A socket that is handed over keeps the options it was first opened with. If the new code asks
  for others, set them with `:inet.setopts/2`.

  The socket becomes the caller's right after its `init/1` returns, so `init/1` must not read
  from it (`:gen_udp.recv/2`); sending is fine. A server that does not use this function still
  comes back, with a new socket and a fresh state: the handoff is given up and reported.

  Only needed for a fixed port, or a `{:local, path}` address. A socket on port 0 never collides.
  """

  alias Hotcode.Holder

  @doc "Like `:gen_udp.open/2`, or the socket being handed over if one holds this address."
  @spec open(:inet.port_number(), [:gen_udp.option() | :inet.inet_backend() | term()]) ::
          {:ok, :gen_udp.socket()} | {:error, :inet.posix() | term()}
  def open(port, opts \\ []) do
    case port |> address(opts) |> claim() do
      {:ok, socket} -> {:ok, socket}
      :error -> :gen_udp.open(port, opts)
    end
  end

  defp claim({_ip, 0}), do: :error

  defp claim(address) do
    Holder.claim(address)
  catch
    # no holder (Hotcode is not started): nothing can be in its hands
    :exit, _ -> :error
  end

  # What `:inet.sockname/1` says of a socket opened with these arguments.
  defp address(port, opts) do
    inet6? = :inet6 in opts or option(opts, :family) == :inet6

    case ip(option(opts, :ip) || option(opts, :ifaddr) || :any, inet6?) do
      {:local, _} = local -> local
      ip -> {ip, port}
    end
  end

  defp ip(:any, true = _inet6?), do: {0, 0, 0, 0, 0, 0, 0, 0}
  defp ip(:any, false = _inet6?), do: {0, 0, 0, 0}
  defp ip(:loopback, true = _inet6?), do: {0, 0, 0, 0, 0, 0, 0, 1}
  defp ip(:loopback, false = _inet6?), do: {127, 0, 0, 1}
  defp ip(%{addr: addr}, inet6?), do: ip(addr, inet6?)
  defp ip(ip, _inet6?), do: ip

  # `opts` is not a keyword list: it may hold bare atoms (`:binary`, `:inet6`)
  defp option(opts, key) do
    case List.keyfind(opts, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end
end
