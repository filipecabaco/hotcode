defmodule Demo.Repo do
  @moduledoc "Its pool holds the Postgres connections that must survive every deploy."
  use Ecto.Repo, otp_app: :demo, adapter: Ecto.Adapters.Postgres
end

defmodule Demo.Release do
  @moduledoc "Run by the pods' initContainer: `bin/demo eval Demo.Release.migrate`."
  def migrate do
    Application.load(:demo)

    for repo <- Application.fetch_env!(:demo, :ecto_repos) do
      {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end
end

defmodule Demo.Health do
  @moduledoc """
  What Hotcode checks on each pod right after upgrading it (`config :hotcode, health_check:`),
  once `settle` has passed. A failure stops the rollout and Hotcode rolls back every pod it
  already upgraded, this one included: a bad release reaches one or two pods, for seconds.

  It checks what users would notice, not just that the process is up: the database answers,
  this pod's clients have reported no new errors since this pod was upgraded, and (v13) the new
  `:beacon` dependency is ticking, which it only does once its application has been started.
  """

  @doc "Called on every deploy on this pod (`Demo.DeployFeed`): the clients' errors so far."
  def mark, do: :persistent_term.put({__MODULE__, :baseline}, client_errors())

  def check do
    with {:ok, _} <- Demo.Repo.query("SELECT 1"),
         ticks when ticks > 0 <- Beacon.ticks(),
         new when new <= 0 <- client_errors() - :persistent_term.get({__MODULE__, :baseline}, 0) do
      :ok
    else
      {:error, e} -> {:error, {:database, e}}
      0 -> {:error, :beacon_not_ticking}
      new -> {:error, {:client_errors, new, "since this pod was upgraded"}}
    end
  end

  @doc "The errors this pod's clients have reported (they check every reply's sequence number)."
  def client_errors do
    Registry.select(Demo.Streams, [{{:_, :_, :"$1"}, [], [:"$1"]}])
    |> Enum.map(&Map.get(&1, :errors, 0))
    |> Enum.sum()
  end
end
