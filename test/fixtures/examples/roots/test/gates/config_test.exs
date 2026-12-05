defmodule Gates.ConfigTest do
  use ExUnit.Case, async: true

  test "passes at the threshold" do
    assert Gates.Config.passes?(80, 80)
  end
end
