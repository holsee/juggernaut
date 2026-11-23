defmodule EctoApp.ItemsTest do
  use EctoApp.DataCase, async: true

  alias EctoApp.Items

  test "total sums the stock" do
    Items.create("bolt", 3)
    Items.create("nut", 4)
    assert Items.total() == 7
  end

  test "low lists items under the limit, by name" do
    Items.create("washer", 1)
    Items.create("bolt", 9)
    Items.create("nut", 2)
    assert Items.low(5) == ["nut", "washer"]
  end

  test "restock? below five" do
    assert Items.restock?(4)
    refute Items.restock?(5)
  end

  test "stocked lists items over the minimum, or every item for :any, by name" do
    Items.create("washer", 1)
    Items.create("bolt", 9)
    Items.create("nut", 5)
    assert Items.stocked(4) == ["bolt", "nut"]
    assert Items.stocked(5) == ["bolt"]
    assert Items.stocked(:any) == ["bolt", "nut", "washer"]
  end
end
