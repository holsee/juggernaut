defmodule Shop.Orders do
  @moduledoc "Order queries, as a Phoenix context writes them, and the pricing they use."

  import Ecto.Query

  # A keyword query: the query grammar is left alone (raw_calls), the pinned values are not.
  def large(min) do
    from o in "orders", where: o.total > ^(min * 100), select: o.id
  end

  # Ordinary code piped into a raw call: it is still mutated (F2).
  def search(totals) do
    totals
    |> Enum.filter(&(&1 > 3))
    |> Enum.reduce("orders", fn total, query -> or_where(query, total: ^total) end)
    |> order_by([o], desc: o.inserted_at)
    |> limit(^Application.fetch_env!(:shop, :page_size))
  end

  def discount(total) when total >= 100, do: total - 10
  def discount(total), do: total
end
