# Eight sync modules of six tests each: 48 tests, more than the 32 at which a MapSet stops
# iterating in sorted order. `Pool.FixtureTest` checks that fewer of a run's tests, with its
# seed, run in the order they ran in the whole run, across modules as well as within one.
for name <- ~w(Alpha Beta Delta Epsilon Eta Gamma Theta Zeta) do
  defmodule Module.concat(PlainLib, "PoolOrder#{name}Test") do
    use ExUnit.Case

    for n <- 1..6 do
      test "order #{n}" do
        assert unquote(n) in 1..6
      end
    end
  end
end
