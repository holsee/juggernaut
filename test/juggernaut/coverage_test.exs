defmodule Juggernaut.CoverageTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Coverage
  alias Juggernaut.Mutant

  defp mutant(id, switch), do: %Mutant{id: id, key: "key-#{id}", switch: switch, file: "lib/a.ex"}

  test "a test file costs what its last probe took, by the index read before the run" do
    record = &%{hash: "h", sources: %{}, keys: %{}, hit_sources: [], hits: %{}, us: &1}
    index = %Juggernaut.Coverage.Index{files: %{"test/a_test.exs" => record.(900)}}

    assert Coverage.costs(index) == %{"test/a_test.exs" => 900}
    assert Coverage.costs(nil) == %{}
  end

  test "the inventory keeps runnable tests by file, sorted" do
    tests = %{
      {A, :"test 2"} => %{file: "test/a_test.exs", line: 9, excluded?: false},
      {A, :"test 1"} => %{file: "test/a_test.exs", line: 3, excluded?: false},
      {A, :"test slow"} => %{file: "test/a_test.exs", line: 12, excluded?: true},
      {B, :"test 3"} => %{file: "test/b_test.exs", line: 2, excluded?: false}
    }

    assert Coverage.inventory(tests) == %{
             "test/a_test.exs" => [{A, :"test 1"}, {A, :"test 2"}],
             "test/b_test.exs" => [{B, :"test 3"}]
           }
  end

  test "sites map to their switched mutants; a switch with no live mutant is skipped" do
    one = mutant("one", 4)
    two = mutant("two", 5)

    assert Coverage.site_mutants(%{4 => [4, 5, 6], 9 => [9]}, [one, two]) ==
             %{4 => [one, two], 9 => []}
  end

  test "boot keys are the keys of the boot set's sites' mutants" do
    site_mutants = %{4 => [mutant("one", 4), mutant("two", 5)], 9 => [mutant("nine", 9)]}

    assert Coverage.boot_keys([4, 7], site_mutants) == MapSet.new(["key-one", "key-two"])
  end

  test "each mutant's selection comes from its key's labels and the boot keys" do
    one = mutant("one", 4)
    two = mutant("two", 5)
    three = mutant("three", 6)
    inventory = %{"test/a_test.exs" => [{A, :"test 1"}]}

    labels = %{
      "key-one" => [{:test, {"Elixir.A", "test 1"}}],
      "key-two" => [{:test, {A, :"test 1"}}]
    }

    assert %{
             "one" => %{selection: :tests, tests: [{A, :"test 1"}]},
             "two" => %{selection: :boot},
             "three" => %{selection: :none}
           } =
             Coverage.selections([one, two, three], labels, MapSet.new(["key-two"]), inventory)
  end
end
