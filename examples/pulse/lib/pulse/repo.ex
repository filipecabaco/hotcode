defmodule Pulse.Repo do
  @moduledoc "Its pool holds the Postgres connections that must survive every deploy."
  use Ecto.Repo, otp_app: :pulse, adapter: Ecto.Adapters.Postgres
end
