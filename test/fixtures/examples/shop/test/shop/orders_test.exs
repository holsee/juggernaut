defmodule Shop.OrdersTest do
  use Shop.QueryCase, async: true

  alias Shop.Orders

  test "large pins the minimum in cents" do
    assert text(Orders.large(2)) =~ "o0.total > ^200"
  end

  test "search keeps the totals over 3, and pages" do
    query = text(Orders.search([3, 4]))
    assert query =~ "o0.total == ^4"
    refute query =~ "^3"
    assert query =~ "limit: ^10"
  end

  test "discount takes 10 off from 100" do
    assert Orders.discount(100) == 90
    assert Orders.discount(99) == 99
  end
end
