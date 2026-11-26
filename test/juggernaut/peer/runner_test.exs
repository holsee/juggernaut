defmodule Juggernaut.Peer.RunnerTest do
  use Juggernaut.UnitCase, async: true

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.Runner

  @tests %{{A, :"test one"} => %{}, {A, :"test two"} => %{}, {B, :"test three"} => %{}}

  defp outcome(state), do: %{id: {A, :"test #{state}"}, state: state, time_us: 1, failure: nil}

  describe "selection/2" do
    test "a MapSet of known tests is the selection" do
      ids = MapSet.new([{A, :"test one"}, {B, :"test three"}])
      assert Runner.selection(ids, @tests) == {:ok, ids}
    end

    test "a list is refused: ExUnit would silently run nothing" do
      assert {:error, message} = Runner.selection([{A, :"test one"}], @tests)
      assert message =~ "only_test_ids must be a MapSet"
      assert message =~ "got: [{A, :\"test one\"}]"
    end

    test "an empty selection and unknown tests are refused" do
      assert Runner.selection(MapSet.new(), @tests) == {:error, "the job selects no tests"}

      assert {:error, "the job selects unknown tests: [{C, :\"test four\"}]"} =
               Runner.selection(MapSet.new([{A, :"test one"}, {C, :"test four"}]), @tests)
    end
  end

  describe "counted/3" do
    test "every selected test reported: counts by state" do
      outcomes = Enum.map([:passed, :failed, :invalid, :excluded, :skipped], &outcome/1)

      assert %{status: :ok, max_failures?: false, outcomes: ^outcomes, counts: counts} =
               Runner.counted(5, outcomes, false)

      assert counts == %{selected: 5, run: 3, failed: 2, excluded: 1, skipped: 1}
    end

    test "fewer reported than selected is a harness error unless max_failures stopped the run" do
      outcomes = [outcome(:failed)]

      assert Runner.counted(3, outcomes, false) ==
               {:error, "selected 3 tests, ExUnit reported 1"}

      assert %{status: :ok, max_failures?: true, counts: %{run: 1, failed: 1}} =
               Runner.counted(3, outcomes, true)
    end

    test "more reported than selected is always a harness error" do
      outcomes = [outcome(:passed), outcome(:passed)]
      assert Runner.counted(1, outcomes, true) == {:error, "selected 1 tests, ExUnit reported 2"}
    end
  end

  describe "modules/2" do
    test "the selection's modules are sorted whatever its size" do
      modules = Enum.map(~w(Alpha Beta Delta Epsilon Eta Gamma Theta Zeta), &Module.concat([&1]))
      ids = MapSet.new(for module <- modules, n <- 1..6, do: {module, :"test #{n}"})

      # Above 32 elements a MapSet iterates in hash order, not sorted.
      assert MapSet.size(ids) > 32
      assert Runner.modules(ids) == modules

      # Fewer of the tests (a kill's narrowed control) keep the modules' relative order.
      fewer = ids |> Enum.sort() |> Enum.drop(9) |> Enum.take(20) |> MapSet.new()
      assert Runner.modules(fewer) == modules |> Enum.drop(1) |> Enum.take(4)
    end

    test "the modules named in the order come first, in it, then the others sorted" do
      [a, b, c, d] = Enum.map(~w(Alpha Beta Gamma Delta), &Module.concat([&1]))
      ids = MapSet.new(for module <- [a, b, c, d], n <- 1..9, do: {module, :"test #{n}"})

      assert Runner.modules(ids, [c, a, Gone, c]) == [c, a, b, d]

      # A subset with the same order keeps the relative order (a control's replay).
      fewer = MapSet.new(for {module, _name} = id <- ids, module in [a, d, c], do: id)
      assert Runner.modules(fewer, [c, a, Gone, c]) == [c, a, d]
      assert Runner.modules(ids, []) == Runner.modules(ids)
    end
  end
end
