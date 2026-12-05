defmodule App.LabelTest do
  use ExUnit.Case, async: true

  test "label" do
    assert App.Label.label(1) == "in stock"
  end
end
