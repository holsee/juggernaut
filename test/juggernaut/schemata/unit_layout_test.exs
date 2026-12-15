defmodule Juggernaut.Schemata.UnitLayoutTest do
  @moduledoc """
  A file's metamutant as text and data: which mutants are live and how each is switched,
  which are left out and why, and the rendered source. Nothing here is compiled or
  switched, so, unlike `Juggernaut.Schemata.UnitTest`, these run in Juggernaut's own
  mutation workers too.
  """
  use Juggernaut.UnitCase, async: true

  import Juggernaut.MutatorHelpers, only: [mutate: 1]

  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Schemata
  alias Juggernaut.Schemata.Lift
  alias Juggernaut.Schemata.Text
  alias Juggernaut.Schemata.Unit

  defp unit(source, mutants \\ nil) do
    mutants = mutants || mutate(source).mutants
    "lib/t.ex" |> Unit.new(source, mutants, 1) |> Unit.render()
  end

  defp reasons(unit), do: unit.excluded |> Map.values() |> Enum.map(& &1.reason) |> Enum.uniq()

  # HOL-601: switches ran on from file to file, so one more mutant renumbered, and made
  # Mix compile again, every later file.
  test "a mutant more or less in one file leaves the other files' text as it was" do
    input = fn name, mutants ->
      source = "defmodule #{name} do\n  def f(x), do: x + 1\n  def g(x), do: x - 1\nend\n"
      %{file: "lib/#{name}.ex", source: source, mutants: mutants.(mutate(source).mutants)}
    end

    all = & &1
    [_first, before] = Schemata.units([input.("A", &tl/1), input.("B", all)])
    [first, second] = Schemata.units([input.("A", all), input.("B", all)])

    assert second.rendered == before.rendered
    assert Unit.metamutant?(second)

    # Each file's switches are its own, however many it has: here more than one slot holds.
    many = for(n <- 1..40, do: "  def f#{n}(x), do: x + #{n}\n") |> Enum.join()
    source = "defmodule A do\n" <> many <> "end\n"
    large = %{file: "lib/A.ex", source: source, mutants: mutate(source).mutants}
    units = Schemata.units([large, input.("B", all), input.("C", all)])
    switches = Enum.flat_map(units, &Map.values(&1.switches))
    assert length(large.mutants) > 64
    assert switches == Enum.uniq(switches)
    assert Enum.min(Map.values(first.switches)) == 1
  end

  test "mutants in a macro body are left out with the reason" do
    unit = unit("defmodule T do\n  defmacro m(x) do\n    y = x + 1\n    y\n  end\nend\n")

    assert unit.live == []
    assert map_size(unit.excluded) > 0

    assert reasons(unit) == [
             "a mutant in a macro body runs at compile time, so no run-time switch can turn it on"
           ]

    refute Unit.metamutant?(unit)
    assert unit.rendered == unit.text.source
  end

  test "a lift-only mutant inside a default argument is left out as never reached" do
    unit = unit("defmodule T do\n  def f(x, y \\\\ [a: 1]) when x > 0, do: {x, y}\nend\n")

    assert "a mutant in a default argument of a lifted function is never reached" in reasons(unit)
    assert Enum.any?(unit.live, &match?({:lift, _}, &1.kind))
  end

  test "a function whose name is an operator is not lifted, so its mutants are unproven" do
    unit = unit("defmodule T do\n  def a <~> b when a > 0, do: {a, b}\nend\n")

    assert [reason] = reasons(unit)
    assert reason =~ "its function cannot be lifted: function name :<~> cannot be lifted"
    # Nothing was compiled, so nothing was proven: not a compile error (HOL-182).
    assert Enum.all?(Map.values(unit.excluded), &(&1.status == :unproven))
  end

  test "an inline site crossing another one is lifted instead" do
    source = "defmodule T do\n  def f(x), do: x + 1\nend\n"
    [first | _] = mutants = mutate(source).mutants
    plus = Enum.find(mutants, &(&1.original == "x + 1" and &1.position == :runtime))
    one = Enum.find(mutants, &(&1.original == "1" and &1.replacement == "2"))
    # Make the literal's range cross the sum's end, into the next line.
    crossing = %{one | location: %{one.location | end: {3, 1}}, original: "1"}

    unit = unit(source, [plus, crossing])
    kinds = Map.new(unit.live, &{&1.mutant.key, &1.kind})

    assert kinds[plus.key] == :inline
    assert {:lift, {T, :f, 1}} = kinds[crossing.key]
    assert first.module == T
  end

  test "mutants whose clause or location is not in the file are left out" do
    source = "defmodule T do\n  def f(x), do: x + 1\nend\n"
    [mutant | _] = mutate(source).mutants
    lost = %{mutant | key: "lost", clause: 9}
    outside = %{mutant | key: "outside", location: %{start: {40, 1}, end: {40, 2}}}

    unit = unit(source, [lost, outside])
    assert unit.excluded["lost"].reason == "its function clause is not in the file"
    assert unit.excluded["outside"].reason == "its location is not in the file"
  end

  test "a lifted mutant whose copy does not parse is left out; the others stay" do
    source = "defmodule T do\n  def f(x) when x > 0, do: x\nend\n"
    mutants = mutate(source).mutants
    [guard | _] = guards = Enum.filter(mutants, &(&1.position == :guard))
    broken = %{guard | replacement: "((("}
    unit = unit(source, [broken | tl(guards)])

    assert unit.excluded[broken.key].reason == "its lifted copy does not parse"
    assert length(unit.live) == length(guards) - 1
    assert {:ok, _} = Code.string_to_quoted(unit.rendered)
  end

  test "a file that does not parse is compiled as written" do
    source = "defmodule T do\n  def f(x), do: x + 1\nend\n"
    mutants = mutate(source).mutants
    unit = unit("defmodule T do\n  def f(x), do: (x\nend\n", mutants)

    assert unit.verbatim?
    assert reasons(unit) == ["the file does not parse"]
    assert map_size(unit.excluded) == length(mutants)
  end

  test "exclude/3 renumbers the block and drops lifts with no mutants left" do
    source = "defmodule T do\n  def f(x) when x > 0, do: x + 1\nend\n"
    unit = unit(source)
    lifted = for %{kind: {:lift, _}, mutant: m} <- unit.live, do: m.key

    unit = unit |> Unit.exclude(lifted, "test") |> Unit.render()

    assert unit.lifts == %{}
    assert unit.switches |> Map.values() |> Enum.sort() == Enum.to_list(1..length(unit.live))
    refute unit.rendered =~ "__jg_0_f__"

    assert Unit.keys(unit, [1]) == [
             Enum.find(unit.live, &(unit.switches[&1.mutant.key] == 1)).mutant.key
           ]
  end

  # A mutant of the sum in `def f(x), do: x + 1 + 2 + 3`, its location moved to columns
  # `from..to` (from the sum's first column) and its texts given.
  defp at(base, key, {from, to}, original, replacement) do
    {line, col} = base.location.start

    %{
      base
      | id: "T.f/1:arithmetic:" <> key,
        key: key,
        original: original,
        replacement: replacement,
        location: %{start: {line, col + from}, end: {line, col + to}}
    }
  end

  defp sum_mutant(source) do
    source
    |> Juggernaut.MutatorHelpers.mutate(families: [:arithmetic])
    |> Map.fetch!(:mutants)
    |> Enum.find(&(&1.original == "x + 1 + 2 + 3"))
  end

  test "an inline site is a case on its first switch: the original at 0, each mutant after" do
    source = "defmodule T do\n  def f(x), do: x + 1\nend\n"
    mutants = Juggernaut.MutatorHelpers.mutate(source, families: [:arithmetic]).mutants
    unit = "lib/t.ex" |> Unit.new(source, mutants, 7) |> Unit.render()
    switched = unit |> Unit.switched() |> Enum.sort_by(& &1.switch)
    n = length(mutants)

    assert n >= 1 and Enum.map(switched, & &1.switch) == Enum.to_list(7..(6 + n))
    assert unit.sites == %{7 => Enum.to_list(7..(6 + n))}

    branches =
      switched
      |> Enum.with_index(1)
      |> Enum.map_join(fn {m, i} -> "; #{i} -> (#{m.replacement})" end)

    assert unit.rendered ==
             "defmodule T do\n  def f(x), do: " <>
               "(case Juggernaut.Peer.Switch.site(7, #{n}) do 0 -> (x + 1)#{branches} end)\nend\n"
  end

  test "of two sites that start together the longer is outer and switched first" do
    source = "defmodule T do\n  def f(x), do: x + 1 + 2 + 3\nend\n"
    base = sum_mutant(source)
    outer = at(base, "outer", {0, 13}, "x + 1 + 2 + 3", "x - 1 + 2 + 3")
    inner = at(base, "inner", {0, 5}, "x + 1", "x - 1")
    unit = "lib/t.ex" |> Unit.new(source, [inner, outer], 1) |> Unit.render()

    assert unit.switches == %{"outer" => 1, "inner" => 2}

    assert unit.rendered ==
             "defmodule T do\n  def f(x), do: " <>
               "(case Juggernaut.Peer.Switch.site(1, 1) do 0 -> (" <>
               "(case Juggernaut.Peer.Switch.site(2, 1) do 0 -> (x + 1); 1 -> (x - 1) end)" <>
               " + 2 + 3); 1 -> (x - 1 + 2 + 3) end)\nend\n"
  end

  test "a site that crosses an earlier one is lifted; one that only touches its end is not" do
    source = "defmodule T do\n  def f(x), do: x + 1 + 2 + 3\nend\n"
    base = sum_mutant(source)

    mutants = [
      at(base, "a", {0, 9}, "x + 1 + 2", "x - 1 + 2"),
      at(base, "b", {4, 5}, "1", "0"),
      at(base, "c", {8, 13}, "2 + 3", "2 - 3"),
      at(base, "d", {9, 13}, "3", "4")
    ]

    unit = Unit.new("lib/t.ex", source, mutants, 1)
    kinds = Map.new(unit.live, &{&1.mutant.key, &1.kind})

    assert kinds == %{"a" => :inline, "b" => :inline, "c" => {:lift, {T, :f, 1}}, "d" => :inline}
    assert unit.excluded == %{}
  end

  test "sites are switched in source order, a lifted function before the sites in it" do
    source = "defmodule T do\n  def f(x) when x > 0, do: x + 1\n  def g(y), do: y + 2\nend\n"
    unit = unit(source)
    by_switch = unit |> Unit.switched() |> Enum.sort_by(& &1.switch)
    order = Enum.map(by_switch, &{&1.function, &1.location.start})

    # f's guard lifts f; its other mutants ride in the lifted copy. g's sites follow f's.
    assert order == Enum.sort_by(order, fn {{name, _arity}, start} -> {name, start} end)
    assert [%{function: {:f, 1}} | _] = by_switch
    assert List.last(by_switch).function == {:g, 1}
  end

  describe "Lift" do
    test "helper names are valid identifiers for ? and ! names" do
      assert Lift.helper(:valid?, 0) == "__jg_0_valid_qm__"
      assert Lift.helper(:save!, 12) == "__jg_12_save_bang__"
    end

    test "rename/5 makes a clause private under its new name, and keeps an empty one empty" do
      assert Lift.rename("def f(x) when x > 0, do: x", :def, :f, "__jg_3_f__") ==
               {:ok, "defp __jg_3_f__(x) when x > 0, do: x", []}

      assert Lift.rename("def f(x, y \\\\ @d), do: x + @v + @v", :def, :f, "__jg_3_f__", "p_") ==
               {:ok, "defp __jg_3_f__(x, y), do: x + @p_v + @p_v", [:v]}

      assert Lift.rename("def f(x), do: quote(do: @v)", :def, :f, "h", "p_") ==
               {:ok, "defp h(x), do: quote(do: @v)", []}

      assert Lift.rename("  ", :def, :f, "__jg_3_f__") == {:ok, "", []}
      assert Lift.rename("def g(x), do: x", :def, :f, "__jg_3_f__") == :error
      assert Lift.rename("def f(x), do: (", :def, :f, "__jg_3_f__") == :error
    end

    test "plan/2 refuses macros" do
      source = "defmodule T do\n  defmacro m(x), do: x\nend\n"

      [%{clauses: clauses}] =
        source |> Sourceror.parse_string!() |> ModuleScan.modules()

      text = Text.new(source)
      assert Lift.plan(text, clauses) == {:error, "defmacro functions are not lifted"}
    end
  end

  describe "a lifted function, rendered" do
    defp lifted(source, pick), do: unit(source, pick.(mutate(source).mutants))

    test "a guarded block body dispatches in place, and arguments no clause matches raise as written" do
      source =
        "defmodule T do\n  def f(x) when x > 0 do\n    x\n  end\n\n  def f(y) when is_atom(y) do\n    y\n  end\nend\n"

      assert lifted(
               source,
               &(&1 |> Enum.filter(fn m -> m.operator == :clause_drop end) |> Enum.take(1))
             ).rendered == ~S"""
             defmodule T do
               def f(x = jg_a1) when x > 0 do (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> (
                 x
               ); 1 -> __jg_1_f__(jg_a1) end) end

               def f(y = jg_a1) when is_atom(y) do (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> (
                 y
               ); 1 -> __jg_1_f__(jg_a1) end) end
             def f(jg_a1), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> :erlang.error(:function_clause, [jg_a1]); 1 -> __jg_1_f__(jg_a1) end)
             defp __jg_1_f__(y) when is_atom(y) do
                 y
               end
             end
             """
    end

    test "a body with rescue keeps its try inside the 0 branch, and the copy keeps the rescue" do
      source =
        "defmodule T do\n  def g(x) when x > 1 do\n    x\n  rescue\n    _ -> :err\n  end\nend\n"

      assert lifted(
               source,
               &(&1 |> Enum.filter(fn m -> m.original == "x > 1" end) |> Enum.take(1))
             ).rendered == ~S"""
             defmodule T do
               def g(x = jg_a1) when x > 1 do (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> try do
                 x
               rescue
                 _ -> :err
                end; 1 -> __jg_1_g__(jg_a1) end) end
             def g(jg_a1), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> :erlang.error(:function_clause, [jg_a1]); 1 -> __jg_1_g__(jg_a1) end)
             defp __jg_1_g__(x) when x >= 1 do
                 x
               rescue
                 _ -> :err
               end
             end
             """
    end

    test "two mutants of a do: body are two branches and two copies" do
      source =
        "defmodule T do\n  def h(x) when x > 0, do: x\nend\n"

      assert lifted(
               source,
               &(&1 |> Enum.filter(fn m -> m.original == "x > 0" end) |> Enum.take(2))
             ).rendered == ~S"""
             defmodule T do
               def h(x = jg_a1) when x > 0, do: (case Juggernaut.Peer.Switch.site(1, 2) do 0 -> ( x); 1 -> __jg_1_h__(jg_a1); 2 -> __jg_2_h__(jg_a1) end)
             def h(jg_a1), do: (case Juggernaut.Peer.Switch.site(1, 2) do 0 -> :erlang.error(:function_clause, [jg_a1]); 1 -> __jg_1_h__(jg_a1); 2 -> __jg_2_h__(jg_a1) end)
             defp __jg_1_h__(x) when x >= 0, do: x
             defp __jg_2_h__(x) when x < 0, do: x
             end
             """
    end

    test "defaults on a clause with a body move to a header; the copies take every argument" do
      source =
        "defmodule T do\n  def k(x, y \\\\ 2) when x > 0, do: {x, y}\n  def k(x, y), do: {y, x}\nend\n"

      assert lifted(
               source,
               &(&1 |> Enum.filter(fn m -> m.operator == :clause_drop end) |> Enum.take(1))
             ).rendered == ~S"""
             defmodule T do
               def k(jg_a1, jg_a2 \\ 2); def k(x = jg_a1, y = jg_a2) when x > 0, do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( {x, y}); 1 -> __jg_1_k__(jg_a1, jg_a2) end)
               def k(x = jg_a1, y = jg_a2), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( {y, x}); 1 -> __jg_1_k__(jg_a1, jg_a2) end)
             defp __jg_1_k__(x, y), do: {y, x}
             end
             """
    end

    test "an inline site inside a default is rendered into the header" do
      source =
        "defmodule T do\n  def k(x, y \\\\ 1 + 2) when x > 0, do: {x, y}\n  def k(x, y), do: {y, x}\nend\n"

      assert lifted(source, &Enum.filter(&1, fn m -> m.original in ["1 + 2", "x > 0"] end)).rendered ==
               ~S"""
               defmodule T do
                 def k(jg_a1, jg_a2 \\ (case Juggernaut.Peer.Switch.site(5, 1) do 0 -> (1 + 2); 1 -> (1 - 2) end)); def k(x = jg_a1, y = jg_a2) when x > 0, do: (case Juggernaut.Peer.Switch.site(1, 4) do 0 -> ( {x, y}); 1 -> __jg_1_k__(jg_a1, jg_a2); 2 -> __jg_2_k__(jg_a1, jg_a2); 3 -> __jg_3_k__(jg_a1, jg_a2); 4 -> __jg_4_k__(jg_a1, jg_a2) end)
                 def k(x = jg_a1, y = jg_a2), do: (case Juggernaut.Peer.Switch.site(1, 4) do 0 -> ( {y, x}); 1 -> __jg_1_k__(jg_a1, jg_a2); 2 -> __jg_2_k__(jg_a1, jg_a2); 3 -> __jg_3_k__(jg_a1, jg_a2); 4 -> __jg_4_k__(jg_a1, jg_a2) end)
               defp __jg_1_k__(x, y) when x >= 0, do: {x, y}
               defp __jg_1_k__(x, y), do: {y, x}
               defp __jg_2_k__(x, y) when x < 0, do: {x, y}
               defp __jg_2_k__(x, y), do: {y, x}
               defp __jg_3_k__(x, y) when true, do: {x, y}
               defp __jg_3_k__(x, y), do: {y, x}
               defp __jg_4_k__(x, y) when false, do: {x, y}
               defp __jg_4_k__(x, y), do: {y, x}
               end
               """
    end

    test "an attribute a copy reads is snapshotted where its clause is" do
      source =
        "defmodule T do\n  @v 1\n  def m(x) when x > @v, do: @v\n  @v 2\n  def m(x), do: {x, @v}\nend\n"

      assert lifted(
               source,
               &(&1 |> Enum.filter(fn m -> m.operator == :clause_drop end) |> Enum.take(1))
             ).rendered == ~S"""
             defmodule T do
               @v 1
               def m(x = jg_a1) when x > @v, do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( @v); 1 -> __jg_1_m__(jg_a1) end)
               @v 2
               @jg_1_1_v @v; def m(x = jg_a1), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( {x, @v}); 1 -> __jg_1_m__(jg_a1) end)
             defp __jg_1_m__(x), do: {x, @jg_1_1_v}
             end
             """
    end

    test "an attribute read only in a dropped default is not snapshotted" do
      source =
        "defmodule T do\n  @d 3\n  def p(x, y \\\\ @d) when x > 0, do: {x, y, @d}\n  def p(x, y), do: {y, x}\nend\n"

      assert lifted(
               source,
               &(&1 |> Enum.filter(fn m -> m.operator == :clause_drop end) |> Enum.take(1))
             ).rendered == ~S"""
             defmodule T do
               @d 3
               def p(jg_a1, jg_a2 \\ @d); def p(x = jg_a1, y = jg_a2) when x > 0, do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( {x, y, @d}); 1 -> __jg_1_p__(jg_a1, jg_a2) end)
               def p(x = jg_a1, y = jg_a2), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( {y, x}); 1 -> __jg_1_p__(jg_a1, jg_a2) end)
             defp __jg_1_p__(x, y), do: {y, x}
             end
             """
    end

    test "a private function with a ? name gets a valid copy name and its own catch-all" do
      source =
        "defmodule T do\n  defp ok?(x) when is_integer(x), do: true\n  def run(x), do: ok?(x)\nend\n"

      assert lifted(source, &Enum.filter(&1, fn m -> m.operator == :guard_drop end)).rendered ==
               ~S"""
               defmodule T do
                 defp ok?(x = jg_a1) when is_integer(x), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( true); 1 -> __jg_1_ok_qm__(jg_a1) end)
               defp ok?(jg_a1), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> :erlang.error(:function_clause, [jg_a1]); 1 -> __jg_1_ok_qm__(jg_a1) end)
               defp __jg_1_ok_qm__(x), do: true
                 def run(x), do: ok?(x)
               end
               """
    end

    test "a written header is left as it is, and a last clause that matches anything needs no catch-all" do
      source =
        "defmodule T do\n  def n(x, y \\\\ 1)\n  def n(x, y) when x > y, do: x\n  def n(_x, y), do: y\nend\n"

      assert lifted(
               source,
               &(&1 |> Enum.filter(fn m -> m.operator == :clause_drop end) |> Enum.take(1))
             ).rendered == ~S"""
             defmodule T do
               def n(x, y \\ 1)
               def n(x = jg_a1, y = jg_a2) when x > y, do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( x); 1 -> __jg_1_n__(jg_a1, jg_a2) end)
               def n(_x = jg_a1, y = jg_a2), do: (case Juggernaut.Peer.Switch.site(1, 1) do 0 -> ( y); 1 -> __jg_1_n__(jg_a1, jg_a2) end)
             defp __jg_1_n__(_x, y), do: y
             end
             """
    end

    test "a clause whose last argument is a bare keyword list is not lifted" do
      unit = unit("defmodule T do\n  def q(x, a: 1) when x > 0, do: x\nend\n")

      assert Enum.any?(reasons(unit), &(&1 =~ "a clause head of q/2 is unusual"))
    end

    test "a do: body with a rescue: keyword is not lifted" do
      unit = unit("defmodule T do\n  def q(x, y) when x > 0, do: x, rescue: (_ -> y)\nend\n")

      assert Enum.any?(reasons(unit), &(&1 =~ "a clause head of q/2 is unusual"))
    end
  end
end
