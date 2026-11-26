defmodule EctoApp.Item do
  @moduledoc "A stocked item."
  use Ecto.Schema

  schema "items" do
    field :name, :string
    field :qty, :integer
  end
end
