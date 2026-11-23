defmodule Juggernaut.Schemata.BisectTest do
  use ExUnit.Case, async: true

  import Juggernaut.MutatorHelpers, only: [mutate: 1]

  alias Juggernaut.Schemata
  alias Juggernaut.Schemata.Bisect
  alias Juggernaut.Schemata.Unit

  @source """
  defmodule T do
    def a(x), do: x + 1
    def b(x), do: x * 2
    def c(x) when x > 0, do: x - 3
  end
  """

  defp unit do
    [unit] =
      Schemata.units([%{file: "lib/t.ex", source: @source, mutants: mutate(@source).mutants}])

    unit
  end

  defp keys(entries), do: entries |> Enum.map(& &1.mutant.key) |> Enum.sort()

  # Steps a bisection with a stand-in compile: it fails while `fails?` holds for the live
  # entries. Returns the finished unit and the number of compiles it took.
  defp drive(unit, fails?, compiles \\ 0) do
    if Bisect.active?(unit) do
      error = if fails?.(unit.live), do: "lib/t.ex:3: boom"
      drive(Bisect.step(unit, error), fails?, compiles + 1)
    else
      {unit, compiles}
    end
  end

  test "finds a poisoned lifted mutant and keeps every other mutant switched" do
    unit = unit()
    [poisoned | _] = for %{kind: {:lift, _}} = entry <- unit.live, do: entry.mutant.key
    bad? = &(&1.mutant.key == poisoned)

    started = Bisect.start(unit, "lib/t.ex:3: boom", 32)
    assert Bisect.active?(started)
    # The file is compiled with no mutant first.
    assert started.live == []

    {done, compiles} = drive(started, &Enum.any?(&1, bad?))

    refute Bisect.active?(done)
    refute done.verbatim?
    assert Map.keys(done.excluded) == [poisoned]
    assert done.excluded[poisoned].reason == "compile error: lib/t.ex:3: boom"
    assert keys(done.live) == keys(unit.live) -- [poisoned]
    # The proven mutants keep the order they were classified in.
    assert Enum.map(done.live, & &1.mutant.key) ==
             Enum.map(unit.live, & &1.mutant.key) -- [poisoned]

    assert compiles <= 2 * Float.ceil(:math.log2(length(unit.live))) + 2
    assert Unit.render(done).switches |> Map.keys() |> Enum.sort() == keys(done.live)
  end

  test "a failing group with inline mutants is tried again with them lifted" do
    unit = unit()
    inline = for %{kind: :inline} = entry <- unit.live, do: entry.mutant.key
    assert inline != []
    # Only an inline place fails: every mutant compiles once lifted.
    {done, _compiles} =
      drive(Bisect.start(unit, "boom", 32), &Enum.any?(&1, fn entry -> entry.kind == :inline end))

    assert done.excluded == %{}
    assert keys(done.live) == keys(unit.live)
    assert Enum.all?(done.live, &match?({:lift, _}, &1.kind))
  end

  test "an error with no mutant compiles the file as written" do
    unit = unit()
    {done, compiles} = drive(Bisect.start(unit, "boom", 32), fn _live -> true end)

    assert compiles == 1
    assert done.verbatim?
    assert done.live == []
    assert keys(Map.values(done.excluded)) == keys(unit.live)

    assert Enum.all?(
             Map.values(done.excluded),
             &(&1.reason == "compile error outside its mutants: lib/t.ex:3: boom")
           )
  end

  test "after its compiles, the mutants not proven are compile errors and the proven stay" do
    unit = unit()
    poisoned = List.last(for %{kind: {:lift, _}} = entry <- unit.live, do: entry.mutant.key)

    {done, compiles} =
      drive(
        Bisect.start(unit, "boom", 3),
        &Enum.any?(&1, fn entry -> entry.mutant.key == poisoned end)
      )

    assert compiles == 3
    refute Bisect.active?(done)
    assert Map.has_key?(done.excluded, poisoned)
    assert done.live != []
    assert Enum.sort(keys(done.live) ++ Map.keys(done.excluded)) == keys(unit.live)

    stopped = for {_key, %{reason: reason}} <- done.excluded, reason =~ "stopped", do: reason
    assert stopped != []

    assert Enum.all?(
             stopped,
             &(&1 =~ ~r/^poison isolation stopped after 3 compiles of the file's mutants/)
           )
  end
end
