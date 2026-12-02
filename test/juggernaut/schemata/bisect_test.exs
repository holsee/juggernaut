defmodule Juggernaut.Schemata.BisectTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers, only: [mutate: 1]

  alias Juggernaut.Schemata
  alias Juggernaut.Schemata.Bisect
  alias Juggernaut.Schemata.Poison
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
    assert done.excluded[poisoned].status == :compile_error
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
             &(&1.reason == "compile error outside its mutants: lib/t.ex:3: boom" and
                 &1.status == :compile_error)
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

    # Those the budget gave up on are not proven not to compile: they are unproven.
    assert Enum.all?(
             Map.values(done.excluded),
             &(&1.status == if(&1.reason =~ "stopped", do: :unproven, else: :compile_error))
           )

    assert Enum.all?(
             stopped,
             &(&1 =~ ~r/^poison isolation stopped after 3 compiles of the file's mutants/)
           )
  end

  test "a file bisected again gets only the compiles it has left, then is compiled as written" do
    unit = unit()

    [first_bad, second_bad | _] =
      for %{kind: {:lift, _}} = entry <- unit.live, do: entry.mutant.key

    {done, first} =
      drive(Bisect.start(unit, "boom", 32), &Enum.any?(&1, fn e -> e.mutant.key == first_bad end))

    assert done.bisected == first
    # Its proven mutants fail again later: the second bisection has two compiles left.
    {again, second} =
      drive(
        Bisect.start(done, "boom", first + 2),
        &Enum.any?(&1, fn entry -> entry.mutant.key == second_bad end)
      )

    assert second == 2
    assert again.bisected == first + 2

    [proven | _] = again.live
    out = Bisect.start(again, "lib/t.ex:3: boom", first + 2)
    refute Bisect.active?(out)
    assert out.verbatim?
    assert out.live == []

    assert out.excluded[proven.mutant.key].reason ==
             "poison isolation stopped after #{first + 2} compiles of the file's mutants " <>
               "(its bisect budget): " <>
               "lib/t.ex:3: boom"

    assert out.excluded[proven.mutant.key].status == :unproven
  end

  test "taking out every lifted mutant of a function drops its lift plan; others keep theirs" do
    unit = unit()
    lifted = for %{kind: {:lift, function}} = entry <- unit.live, do: {function, entry.mutant.key}
    [{function, _} | _] = lifted
    keys = for {^function, key} <- lifted, do: key
    assert Map.has_key?(unit.lifts, function)

    out = Unit.exclude(unit, keys, "gone")

    refute Map.has_key?(out.lifts, function)
    assert Map.keys(out.lifts) == Map.keys(unit.lifts) -- [function]
    assert Enum.all?(keys, &(out.excluded[&1].status == :compile_error))
  end

  # Two files, each with one poisoned lifted mutant (the key per file).
  defp two_files do
    inputs =
      for name <- ["B", "C"] do
        source = String.replace(@source, "defmodule T", "defmodule " <> name)

        %{
          file: "lib/#{String.downcase(name)}.ex",
          source: source,
          mutants: mutate(source).mutants
        }
      end

    units = Schemata.units(inputs)
    {units, Map.new(units, &{&1.file, last_lifted(&1)})}
  end

  defp last_lifted(unit),
    do: List.last(for %{kind: {:lift, _}} = e <- unit.live, do: e.mutant.key)

  # Like Mix, the stand-in compile reports one failing file (alternating which) and
  # nothing for a file it did not compile because another failed.
  defp reported(units, bad, compiles) do
    order = if rem(compiles, 2) == 0, do: units, else: Enum.reverse(units)

    case Enum.find(order, fn unit -> Enum.any?(unit.live, &(&1.mutant.key == bad[unit.file])) end) do
      nil -> []
      unit -> [%{file: unit.file, position: nil, message: "boom", severity: :error}]
    end
  end

  # Compiles and isolates the way `Schemata.build/3` does, counting the compiles.
  defp build(units, bad, compiles \\ 1) do
    errors = reported(units, bad, compiles)

    if errors == [] and not Enum.any?(units, &Bisect.active?/1) do
      {units, compiles}
    else
      {:ok, units} = Poison.isolate(units, errors, 5, 32)
      build(units, bad, compiles + 1)
    end
  end

  test "two files bisected in the same compiles each lose only their poisoned mutant" do
    {units, bad} = two_files()
    {done, compiles} = build(units, bad)

    for {unit, before} <- Enum.zip(done, units) do
      refute unit.verbatim?
      assert Map.keys(unit.excluded) == [bad[unit.file]]
      assert keys(unit.live) == keys(before.live) -- [bad[unit.file]]
    end

    # One bisection per file: a compile in which the other file failed proves nothing.
    n = units |> Enum.map(&length(&1.live)) |> Enum.max()
    assert compiles <= 2 * (2 * Float.ceil(:math.log2(n)) + 2) + 1
  end
end
