defmodule CharactersTest do
  use ExUnit.Case, async: true

  test "over/3" do
    assert Characters.over(2, 3, 4) == :yes
    assert Characters.over(1, 3, 4) == :no
    assert Characters.over(0, 3, 4) == :no
    assert Characters.over(-2, 3, 4) == :no
  end

  test "only/2" do
    assert Characters.only(true, false) == :yes
    assert Characters.only(true, true) == :no
    assert Characters.only(false, false) == :no
  end

  test "loved/2" do
    assert Characters.loved("❤️", false) == :yes
    assert Characters.loved("❤️", true) == :no
    assert Characters.loved("", false) == :no
    assert Characters.loved("juggernaut", false) == :no
  end
end
