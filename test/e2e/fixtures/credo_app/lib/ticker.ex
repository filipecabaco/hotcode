defmodule CredoApp.Ticker do
  # what the Hotcode rules are for: a chain with a missing step, a closure kept in state,
  # an @on_load, a NIF
  use Hotcode.Versioned, vsn: 3

  @on_load :boot

  def boot, do: :erlang.load_nif(~c"priv/none", 0)

  def init(_), do: {:ok, %{done: fn r -> r end}}

  def migrate(1, s), do: s
  def downgrade(3, s), do: s
end
