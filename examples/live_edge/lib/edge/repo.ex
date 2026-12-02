defmodule Edge.Repo do
  @moduledoc "The Ecto repo. Its pool holds the Postgres connections that must survive every deploy."
  use Ecto.Repo, otp_app: :edge, adapter: Ecto.Adapters.Postgres
end
