defmodule App.PriceTest do
  use ExUnit.Case, async: true

  test "gross adds the VAT" do
    assert App.Price.gross(100) == 120
    assert App.Price.gross(50) == 60
  end
end
