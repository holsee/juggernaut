defmodule GenserverApp.CounterTest do
  use ExUnit.Case, async: false

  alias GenserverApp.Counter

  test "bump adds to the total and replies with it" do
    before = Counter.total()
    assert Counter.bump(2) == before + 2
  end

  test "a delayed cast adds to the total later" do
    before = Counter.total()
    Counter.bump_later(3, 5)
    assert eventually(fn -> Counter.total() == before + 3 end)
  end

  test "a timer ticks" do
    before = Counter.ticks()
    :ok = Counter.tick_in(5)
    assert eventually(fn -> Counter.ticks() == before + 1 end)
  end

  defp eventually(check, tries \\ 200) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(5) && eventually(check, tries - 1)
    end
  end
end
