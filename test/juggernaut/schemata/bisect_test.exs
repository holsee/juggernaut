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

  test "after its compiles, a function's mutants not proven are unproven and the proven stay" do
    unit = unit()

    [{function, poisoned} | _] =
      Enum.reverse(for %{kind: {:lift, f}} = entry <- unit.live, do: {f, entry.mutant.key})

    {done, compiles} =
      drive(
        Bisect.start(unit, "boom", 3),
        &Enum.any?(&1, fn entry -> entry.mutant.key == poisoned end)
      )

    # The poisoned function spends its three compiles; no function spends more.
    assert done.bisected[function] == 3
    assert Enum.all?(Map.values(done.bisected), &(&1 <= 3))
    assert compiles <= 3 * map_size(done.bisected) + 1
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

    {module, name, arity} = function

    budget =
      "poison isolation stopped after 3 compiles of the function's mutants " <>
        "(#{inspect(module)}.#{name}/#{arity}'s bisect budget)"

    assert Enum.all?(stopped, &String.starts_with?(&1, budget))
  end

  # A function whose every mutant is poisoned (a query's grammar, say) beside one whose
  # mutants all compile.
  @two_functions """
  defmodule Q do
    def query(x), do: [x + 1, x - 2, x * 3, x > 4, x == 5, x and true, x or false]
    def discount(total, n) when n > 3, do: total - n * 2
  end
  """

  defp function_keys(unit, name) do
    for %{mutant: %{function: {^name, _arity}}} = entry <- unit.live, do: entry.mutant.key
  end

  test "the budget is the function's: a poisoned function cannot take another's mutants" do
    [unit] =
      Schemata.units([
        %{file: "lib/q.ex", source: @two_functions, mutants: mutate(@two_functions).mutants}
      ])

    poisoned = function_keys(unit, :query)
    clean = function_keys(unit, :discount)
    assert length(poisoned) > 8 and clean != []
    bad? = &Enum.any?(&1, fn entry -> entry.mutant.key in poisoned end)

    {done, compiles} = drive(Bisect.start(unit, "lib/q.ex:2: boom", 6), bad?)

    refute Bisect.active?(done)
    refute done.verbatim?
    # Every mutant of discount/2 stays switched; query/1 alone runs out of its budget.
    assert Enum.sort(keys(done.live)) == Enum.sort(clean)
    assert Enum.sort(Map.keys(done.excluded)) == Enum.sort(poisoned)
    assert Enum.any?(Map.values(done.excluded), &(&1.status == :unproven))

    for %{status: :unproven, reason: reason} <- Map.values(done.excluded) do
      assert reason =~
               ~r/^poison isolation stopped after 6 compiles of the function's mutants \(Q\.query\/1's bisect budget\): /
    end

    # Each function spends at most its own budget.
    assert done.bisected[{Q, :query, 1}] <= 6
    assert done.bisected[{Q, :discount, 2}] <= 6
    assert compiles <= 2 * 6 + 1
  end

  test "a function bisected again gets only the compiles it has left" do
    [unit] =
      Schemata.units([
        %{file: "lib/q.ex", source: @two_functions, mutants: mutate(@two_functions).mutants}
      ])

    clean = function_keys(unit, :discount)
    spent = %{unit | bisected: %{{Q, :query, 1} => 6}}
    out = Bisect.start(spent, "lib/q.ex:2: boom", 6)

    # query/1 has no compiles left: its mutants are unproven at once; discount/2 is bisected.
    assert Bisect.active?(out)

    for key <- function_keys(unit, :query) do
      assert out.excluded[key].status == :unproven
    end

    {done, _compiles} = drive(out, fn _live -> false end)
    assert Enum.sort(keys(done.live)) == Enum.sort(clean)
  end

  test "the functions' groups are tried in the order of the file" do
    [unit] =
      Schemata.units([
        %{file: "lib/q.ex", source: @two_functions, mutants: mutate(@two_functions).mutants}
      ])

    started = Bisect.start(unit, "lib/q.ex:2: boom", 32)
    # The file as written first, then query/1's mutants alone, then discount/2's.
    assert started.live == []
    first = Bisect.step(started, nil)
    assert Enum.sort(keys(first.live)) == Enum.sort(function_keys(unit, :query))
    second = Bisect.step(first, nil)
    assert Enum.sort(keys(second.live)) == Enum.sort(keys(unit.live))
    refute Bisect.active?(Bisect.step(second, nil))
  end

  test "a function never bisected has its whole budget, even a budget of one" do
    out = Bisect.start(unit(), "boom", 1)
    assert Bisect.active?(out)
    assert out.excluded == %{}
  end

  test "a single lifted mutant that fails at the start is a compile error with the error" do
    unit = unit()
    [lifted | _] = for %{kind: {:lift, _}} = entry <- unit.live, do: entry
    out = Bisect.start(%{unit | live: [lifted]}, "lib/t.ex:3: boom", 32)

    assert %{status: :compile_error, reason: "compile error: lib/t.ex:3: boom"} =
             out.excluded[lifted.mutant.key]
  end

  test "a function that runs out on a compile that passed is stopped with no error" do
    [unit] =
      Schemata.units([
        %{file: "lib/q.ex", source: @two_functions, mutants: mutate(@two_functions).mutants}
      ])

    poisoned = unit |> function_keys(:query) |> List.last()

    {done, _compiles} =
      drive(
        Bisect.start(unit, "lib/q.ex:2: boom", 3),
        &Enum.any?(&1, fn entry -> entry.mutant.key == poisoned end)
      )

    budget =
      "poison isolation stopped after 3 compiles of the function's mutants " <>
        "(Q.query/1's bisect budget)"

    # The compile that spent query/1's last compile passed: its mutants still queued are
    # unproven, and no error is named.
    assert budget in Enum.map(Map.values(done.excluded), & &1.reason)
  end

  test "a file bisected again counts each function's compiles; with none left it is compiled as written" do
    unit = unit()
    [first_bad | _] = for %{kind: {:lift, _}} = entry <- unit.live, do: entry.mutant.key

    {done, first} =
      drive(Bisect.start(unit, "boom", 32), &Enum.any?(&1, fn e -> e.mutant.key == first_bad end))

    # Every compile but the first (the file as written) counts for each function in it.
    assert Enum.sum(Map.values(done.bisected)) >= first - 1
    assert Enum.all?(Map.values(done.bisected), &(&1 >= 1))

    # Its proven mutants fail again later: the compiles add up across bisections.
    {again, _second} = drive(Bisect.start(done, "boom", 32), fn _live -> false end)
    assert keys(again.live) == keys(done.live)
    assert Enum.all?(done.bisected, fn {f, n} -> again.bisected[f] > n end)

    # Once every function has spent its budget, the file is compiled as written.
    [proven | _] = again.live
    budget = again.bisected |> Map.values() |> Enum.min()
    out = Bisect.start(again, "lib/t.ex:3: boom", budget)
    refute Bisect.active?(out)
    assert out.verbatim?
    assert out.live == []

    {name, arity} = proven.mutant.function

    assert out.excluded[proven.mutant.key].reason ==
             "poison isolation stopped after #{budget} compiles of the function's mutants " <>
               "(#{inspect(proven.mutant.module)}.#{name}/#{arity}'s bisect budget): lib/t.ex:3: boom"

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
