defmodule ShopWeb.PriceViewTest do
  use ExUnit.Case, async: true

  test "format shows whole pounds" do
    assert ShopWeb.PriceView.format(1234) =~ "£"
  end
end
