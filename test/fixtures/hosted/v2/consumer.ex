defmodule Demo.Hosted.Item do
  @moduledoc "v2: gains :qty"
  defstruct name: nil, qty: 1
end

defmodule Demo.Hosted.Consumer do
  @moduledoc "v2: state gains :history"
  @behaviour Hotcode.Versioned
  @vsn 2

  def init(name), do: {:ok, %{count: 0, history: [], item: %Demo.Hosted.Item{name: name}}}

  def handle_call(:state, _from, st), do: {:reply, st, st}
  def handle_call(:version, _from, st), do: {:reply, "v2", st}

  def upgrade(1, st), do: Map.put(st, :history, [:migrated])
  def downgrade(2, st), do: Map.delete(st, :history)

  def code_change(old, st, extra),
    do: Hotcode.Versioned.code_change(__MODULE__, 2, old, st, extra)
end

defmodule Demo.Hosted.Handler do
  @moduledoc "v2: state gains :seen_by"
  @behaviour :gen_event
  @vsn 2

  def init(_), do: {:ok, %{events: 0, seen_by: :v2}}
  def handle_event(_e, st), do: {:ok, %{st | events: st.events + 1}}
  def handle_call(:state, st), do: {:ok, st, st}
  def code_change({:down, _}, st, _extra), do: {:ok, Map.delete(st, :seen_by)}
  def code_change(_old, st, _extra), do: {:ok, Map.put(st, :seen_by, :code_change)}
end
