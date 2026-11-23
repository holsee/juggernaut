defmodule EctoApp.Repo.Migrations.CreateItems do
  use Ecto.Migration

  def change do
    create table(:items) do
      add :name, :string, null: false
      add :qty, :integer, null: false
    end
  end
end
