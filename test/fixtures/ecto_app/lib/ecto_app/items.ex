defmodule EctoApp.Items do
  @moduledoc """
  Stock queries: `from` is a raw call, so its arguments are never mutated. The `where/3`
  and `select/3` calls of `stocked/1` are mutated, as notbot's are: a binding list
  (`[i]` to `[]`) drops the binding the query uses and never compiles, and the value
  pinned with `^(case ...)` holds mutants that switch inside an Ecto macro.
  """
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

  def stocked(min) do
    query =
      where(
        Item,
        [i],
        i.qty >=
          ^(case min do
              :any -> 0
              n -> n + 1
            end)
      )

    Repo.all(select(order_by(query, [i], i.name), [i], i.name))
  end
end
