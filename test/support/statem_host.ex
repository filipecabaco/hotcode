defmodule Hotcode.Fixtures.StatemHost do
  @moduledoc false
  # A library-style gen_statem that hosts a user module, like a Postgrex replication connection:
  # its data keeps the user module and the user's state, and its code_change/4 forwards to the
  # user module's code_change/3.
  @behaviour :gen_statem

  def start(mod), do: :gen_statem.start(__MODULE__, mod, [])
  def bump(pid), do: :gen_statem.call(pid, :bump)

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init(mod), do: {:ok, :connected, %{mod: mod, state: mod.init_state()}}

  @impl true
  def handle_event({:call, from}, :bump, _name, data) do
    state = data.mod.bump(data.state)
    {:keep_state, %{data | state: state}, [{:reply, from, state}]}
  end

  @impl true
  def code_change(old_vsn, name, %{mod: mod} = data, extra) do
    {:ok, state} = mod.code_change(old_vsn, data.state, extra)
    {:ok, name, %{data | state: state}}
  end
end
