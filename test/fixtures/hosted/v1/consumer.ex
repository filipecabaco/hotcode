defmodule Demo.Hosted.Item do
  @moduledoc "v1"
  defstruct name: nil
end

defmodule Demo.Hosted.Consumer do
  @moduledoc """
  v1: a user module run by a library host (`Lib.Host`, shaped like GenStage). The VM reports
  the process as `{Lib.Host, :init, 1}`: this module only appears inside the host's state.
  """
  @behaviour Hotcode.Versioned
  @vsn 1

  def init(name), do: {:ok, %{count: 0, item: %Demo.Hosted.Item{name: name}}}

  def handle_call(:state, _from, st), do: {:reply, st, st}
  def handle_call(:version, _from, st), do: {:reply, "v1", st}

  def code_change(old, st, extra),
    do: Hotcode.Versioned.code_change(__MODULE__, 1, old, st, extra)
end

defmodule Demo.Hosted.Handler do
  @moduledoc "v1: a gen_event handler (the manager reports {:gen_event, :init_it, 6})"
  @behaviour :gen_event
  @vsn 1

  def init(_), do: {:ok, %{events: 0}}
  def handle_event(_e, st), do: {:ok, %{st | events: st.events + 1}}
  def handle_call(:state, st), do: {:ok, st, st}
  def code_change({:down, _}, st, _extra), do: {:ok, st}
  def code_change(_old, st, _extra), do: {:ok, st}
end
