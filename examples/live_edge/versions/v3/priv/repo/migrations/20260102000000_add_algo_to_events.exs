defmodule Edge.Repo.Migrations.AddAlgoToEvents do
  use Ecto.Migration

  # EXPAND: a nullable column. Run BEFORE the code that writes it is deployed, and it stays
  # in place if that deploy is rolled back: the old code simply ignores it.
  def change do
    alter table(:events) do
      add(:algo, :string)
    end
  end
end
