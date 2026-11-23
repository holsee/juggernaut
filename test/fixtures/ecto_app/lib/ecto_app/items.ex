defmodule EctoApp.Items do
  @moduledoc "Stock queries: `from` is a raw call, so its arguments are never mutated."
  import Ecto.Query

  alias EctoApp.Item
  alias EctoApp.Repo

  def create(name, qty) when qty >= 0, do: Repo.insert!(%Item{name: name, qty: qty})

  def total do
    Repo.one(from i in Item, select: coalesce(sum(i.qty), 0))
  end

  def low(limit) do
    Repo.all(from i in Item, where: i.qty < ^limit, order_by: i.name, select: i.name)
  end

  def restock?(qty), do: qty < 5
end
