defmodule Juggernaut.Schemata.UnitTest do
  # Compiles metamutants into this VM and switches them through one :persistent_term key.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  import Juggernaut.MutatorHelpers, only: [mutate: 1]

  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Peer.Switch
  alias Juggernaut.Schemata.Lift
  alias Juggernaut.Schemata.Text
  alias Juggernaut.Schemata.Unit

  setup do
    on_exit(fn -> :persistent_term.erase(Switch.key()) end)
    :ok
  end

  defp unit(source, mutants \\ nil) do
    mutants = mutants || mutate(source).mutants
    "lib/t.ex" |> Unit.new(source, mutants, 1) |> Unit.render()
  end

  defp reasons(unit), do: unit.excluded |> Map.values() |> Enum.map(& &1.reason) |> Enum.uniq()

  defp load(unit, module) do
    source = String.replace(unit.rendered, "defmodule T do", "defmodule #{inspect(module)} do")

    {[{^module, _binary}], _io} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_string(source, "t.ex") end)

    on_exit(fn -> Juggernaut.SchemataHelpers.unload([module]) end)
    module
  end

  defp run_switched(module, switch, fun, args) do
    Switch.set(switch)
    {:ok, apply(module, fun, args)}
  rescue
    error -> {:raise, error.__struct__}
  after
    Switch.set(0)
  end

  defp switch_of(unit, predicate) do
    unit |> Unit.switched() |> Enum.find(predicate) |> Map.fetch!(:switch)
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

  # notbrain's `with ... else: (_ -> nil)`: every mutant of the file was a compile error.
  test "a metamutant of keyword-form clauses compiles, every mutant in it switched" do
    unit =
      unit("""
      defmodule T do
        def keyed(va, vb) do
          va
          |> Map.keys()
          |> Enum.find_value(fn key ->
            with %MapSet{} = theirs <- vb[key],
                 true <- MapSet.disjoint?(va[key], theirs),
                 do: {key, theirs},
                 else: (_ -> nil)
          end)
        end

        def kind(x), do: case(x, do: (1 -> :one; _ -> :many))
        def sign(x), do: cond(do: (x > 0 -> :pos; true -> :other))
        def safe(f), do: try(do: f.(), rescue: (_ -> :raised))
      end
      """)

    assert unit.excluded == %{}
    assert Unit.metamutant?(unit)
    module = load(unit, KeywordFormsT)
    assert module.kind(1) == :one
    assert module.keyed(%{a: MapSet.new([1])}, %{a: MapSet.new([2])}) == {:a, MapSet.new([2])}
  end

  test "a lifted function with a default argument keeps the default in its dispatcher" do
    source = "defmodule T do\n  def f(x, y \\\\ 1 + 2) when x > 0, do: x + y\nend\n"
    unit = unit(source)
    module = load(unit, T.Defaults)

    assert unit.rendered =~ "def f(jg_a1, jg_a2 \\\\ (case Juggernaut.Peer.Switch.site("
    assert module.f(1) == 4
    assert {:raise, FunctionClauseError} = run_switched(module, 0, :f, [0])

    guard = switch_of(unit, &(&1.position == :guard and &1.replacement == "x >= 0"))
    assert run_switched(module, guard, :f, [0]) == {:ok, 3}

    default = switch_of(unit, &(&1.original == "1 + 2" and &1.replacement == "1 - 2"))
    assert run_switched(module, default, :f, [1]) == {:ok, 0}
    assert run_switched(module, default, :f, [1, 5]) == {:ok, 6}
  end

  test "at switch 0 a lifted function runs under its own name" do
    source = """
    defmodule T do
      def fname(x) when x > 0, do: elem(__ENV__.function, 0)
    end
    """

    unit = unit(source)
    assert Enum.any?(unit.live, &match?({:lift, _}, &1.kind))
    module = load(unit, T.Identity)

    assert run_switched(module, 0, :fname, [1]) == {:ok, :fname}

    error =
      try do
        Switch.set(0)
        module.fname(0)
      rescue
        error in FunctionClauseError -> error
      end

    assert %FunctionClauseError{module: T.Identity, function: :fname, arity: 1} = error
    assert Exception.message(error) =~ "no function clause matching in T.Identity.fname/1"

    guard = switch_of(unit, &(&1.position == :guard and &1.replacement == "x >= 0"))
    assert {:ok, _name} = run_switched(module, guard, :fname, [0])
  end

  test "a lifted copy reads a module attribute as its clause does" do
    source = """
    defmodule T do
      @v 1
      def tagged(:a), do: @v
      @v 2
      def tagged(:b), do: @v
    end
    """

    unit = unit(source)
    module = load(unit, T.Attributes)
    drop_b = switch_of(unit, &(&1.operator == :clause_drop and &1.original =~ ":b"))

    assert run_switched(module, 0, :tagged, [:a]) == {:ok, 1}
    assert run_switched(module, 0, :tagged, [:b]) == {:ok, 2}
    assert run_switched(module, drop_b, :tagged, [:a]) == {:ok, 1}
    assert {:raise, FunctionClauseError} = run_switched(module, drop_b, :tagged, [:b])
  end

  test "a lifted body with rescue keeps it around the original only" do
    source = """
    defmodule T do
      def r(f, x) when x > 0 do
        f.(x)
      rescue
        ArgumentError -> :rescued
      else
        value -> {:ok, value}
      end
    end
    """

    unit = unit(source)
    module = load(unit, T.Rescue)
    guard = switch_of(unit, &(&1.position == :guard and &1.replacement == "x >= 0"))

    assert run_switched(module, 0, :r, [fn x -> x end, 1]) == {:ok, {:ok, 1}}
    assert run_switched(module, 0, :r, [fn _ -> raise ArgumentError end, 1]) == {:ok, :rescued}
    # The copy's own `else` runs once: the original's `try` does not wrap the copy.
    assert run_switched(module, guard, :r, [fn x -> x end, 0]) == {:ok, {:ok, 0}}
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

  test "sites a case cannot stand in for are lifted: pipe stages, match? patterns, uniq:" do
    source = """
    defmodule T do
      def p(x), do: x |> abs() |> max(1)
      def m(x), do: match?({:ok, [_ | _]}, x)
      def u(xs), do: for(x <- xs, uniq: true, do: x)
    end
    """

    unit = unit(source)
    kind = fn original -> Enum.find(unit.live, &(&1.mutant.original == original)).kind end

    assert {:lift, {T, :m, 1}} = kind.("{:ok, [_ | _]}")
    assert {:lift, {T, :m, 1}} = kind.("[_ | _]")
    assert {:lift, {T, :u, 1}} = kind.("true")
    assert {:lift, {T, :p, 1}} = kind.("max(1)")
    assert kind.("1") == :inline
    assert unit.excluded == %{}

    module = load(unit, T.Lifted)
    assert module.m({:ok, [1]})
    assert module.u([1, 1]) == [1]
    assert module.p(-3) == 3
  end

  test "a rescue spec is lifted, a cond condition stays inline" do
    source = """
    defmodule T do
      def r(f) do
        f.()
      rescue
        _error in [ArgumentError] -> :rescued
      end

      def c(x) do
        cond do
          x > 1 -> :big
          true -> :small
        end
      end
    end
    """

    unit = unit(source)
    kinds = Enum.map(unit.live, &{&1.mutant.original, &1.mutant.function, &1.kind})

    assert Enum.any?(kinds, &match?({"_error in [ArgumentError]", {:r, 1}, {:lift, _}}, &1))
    assert Enum.any?(kinds, &match?({"x > 1", {:c, 1}, :inline}, &1))
    assert unit.excluded == %{}

    # The walk offers `not in`, `true` and `false` for the spec, which never compile (the
    # sandbox build isolates them); the rest of the unit compiles and runs.
    spec = for %{mutant: m, kind: {:lift, _}} <- unit.live, do: m.key
    unit = unit |> Unit.exclude(spec, "does not compile") |> Unit.render()
    module = load(unit, T.Heads)
    assert module.r(fn -> raise ArgumentError end) == :rescued
    assert module.c(2) == :big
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
end
