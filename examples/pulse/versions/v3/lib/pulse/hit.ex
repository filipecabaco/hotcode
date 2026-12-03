defmodule Pulse.Hit do
  @moduledoc "One row per counted request."
  use Ecto.Schema

  schema "hits" do
    field(:client, :string)
    field(:n, :integer)
    field(:ck, :integer)
    # v3: which Rust library computed the checksum (the column was added before this deploy)
    field(:nif, :integer)
    timestamps(updated_at: false)
  end

  def record(client, n, ck) do
    Pulse.Repo.insert!(%__MODULE__{client: client, n: n, ck: ck, nif: Pulse.Native.version()})
    :ok
  end
end
