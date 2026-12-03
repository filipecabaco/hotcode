defmodule Demo.Bystander do
  @moduledoc "A GenServer that is NOT part of any patch but holds a struct that is (in its state)."
  use GenServer

  def start_link(held, opts \\ []), do: GenServer.start_link(__MODULE__, {held, opts})
  def held(pid), do: GenServer.call(pid, :held)

  @impl true
  def init({held, opts}) do
    # a Phoenix channel process is a Phoenix.Channel.Server that rewrites its initial call to
    # {MyChannel, :join, 3}: let a test look exactly like one
    if call = opts[:initial_call], do: Process.put(:"$initial_call", call)
    {:ok, %{held: held, note: "unrelated"}}
  end

  @impl true
  def handle_call(:held, _from, s), do: {:reply, s.held, s}
end
