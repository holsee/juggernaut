defmodule Juggernaut.Schemata.PoisonTest do
  # Builds compile into this VM (Kernel.ParallelCompiler), which is global state.
  use Juggernaut.UnitCase, async: false

  import Juggernaut.MutatorHelpers, only: [mutate: 1]

  alias Juggernaut.Error
  alias Juggernaut.Schemata
  alias Juggernaut.Schemata.Bisect
  alias Juggernaut.Schemata.Poison
  alias Juggernaut.Schemata.Text
  alias Juggernaut.Schemata.Unit
  alias Juggernaut.SchemataHelpers

  # The compile budgets of a bisection: per function, and a file cap that does not bind.
  @budget %{function: 32, file: 1_000}

  @source """
  defmodule PoisonT do
    def a(x), do: x + 1
    def b(x), do: x * 2
    def c(x) when x > 0, do: x - 3
  end
  """

  defp unit(source \\ @source) do
    source = String.replace(source, "PoisonT", "T")

    [unit] =
      Schemata.units([%{file: "lib/t.ex", source: source, mutants: mutate(source).mutants}])

    unit
  end

  defp error_at(position, file \\ "lib/t.ex"),
    do: %{
      file: file,
      position: position,
      message: "undefined variable \"y\"\nmore",
      severity: :error
    }

  # The position of the first branch of `switch`'s site.
  defp branch_position(unit, switch) do
    %{start: start} = Enum.find(unit.spans, &(&1.owner == {:branch, [switch]}))
    start
  end

  # A bisected unit whose first group (no mutant) has compiled, so a group is on trial.
  defp on_trial(file \\ "lib/t.ex") do
    {:ok, [started]} = Poison.isolate([unit()], [error_at({1, 1})], 5, @budget)
    {:ok, [stepped]} = Poison.isolate([started], [], 5, @budget)
    %{stepped | file: file}
  end

  # The compiles a bisection counted, over the functions of the unit.
  defp spent(unit), do: unit.bisected |> Map.values() |> Enum.sum()

  # The functions of the group on trial: its compile counts once for each.
  defp on_trial_functions(%{bisect: %{queue: [group | _rest]}}),
    do: group |> Enum.map(&{&1.mutant.module, &1.mutant.function}) |> Enum.uniq() |> length()

  # The keys a round acted on: taken out, or moved from inline to lifted.
  defp isolated(before, after_round) do
    kinds = Map.new(after_round.live, &{&1.mutant.key, &1.kind})

    moved =
      for %{kind: :inline, mutant: %{key: key}} <- before.live,
          match?({:lift, _}, kinds[key]),
          do: key

    (Map.keys(after_round.excluded) -- Map.keys(before.excluded))
    |> Enum.concat(moved)
    |> Enum.sort()
  end

  describe "isolate/4" do
    test "an inline mutant in error is lifted first, and taken out when its copy fails too" do
      unit = unit()
      [key] = Unit.keys(unit, [2])
      {:ok, [lifted]} = Poison.isolate([unit], [error_at(branch_position(unit, 2))], 5, @budget)

      assert isolated(unit, lifted) == [key]
      assert lifted.excluded == %{}
      assert lifted.rounds == 1

      lifted = Unit.render(lifted)
      switch = lifted.switches[key]

      {:ok, [out]} =
        Poison.isolate([lifted], [error_at(branch_position(lifted, switch))], 5, @budget)

      assert out.excluded[key].reason ==
               ~s(compile error: lib/t.ex:#{elem(branch_position(lifted, switch), 0)}: undefined variable "y")

      assert length(out.live) == length(unit.live) - 1
      assert out.rounds == 2
      refute out.verbatim?
    end

    test "an error not traced to a mutant is bisected, and with no mutant left the file " <>
           "is compiled as written" do
      unit = unit()
      {:ok, [after_round]} = Poison.isolate([unit], [error_at({1, 1})], 5, @budget)

      # The bisection compiles the file with no mutant first.
      assert Bisect.active?(after_round)
      assert after_round.live == []
      refute after_round.verbatim?

      {:ok, [as_written]} = Poison.isolate([after_round], [error_at({1, 1})], 5, @budget)

      refute Bisect.active?(as_written)
      assert as_written.verbatim?
      assert as_written.live == []
      assert map_size(as_written.excluded) == length(unit.live)

      assert Enum.all?(
               Map.values(as_written.excluded),
               &(&1.reason =~ "compile error outside its mutants: lib/t.ex:1:" and
                   &1.status == :unproven)
             )

      assert {:error, %Error{}} = Poison.isolate([as_written], [error_at({1, 1})], 5, @budget)
    end

    test "a bisected unit takes a step after a compile that passed" do
      {:ok, [started]} = Poison.isolate([unit()], [error_at({1, 1})], 5, @budget)
      {:ok, [stepped]} = Poison.isolate([started], [], 5, @budget)

      assert Bisect.active?(stepped)
      assert stepped.live != []
      # The file as written (no mutant) is proven and counts for no function.
      assert length(stepped.bisect.queue) == length(started.bisect.queue) - 1
      assert spent(stepped) == 0
    end

    test "a failed compile that reports only another file proves nothing: the unit waits" do
      waiting = on_trial()
      failing = on_trial("lib/u.ex")

      {:ok, [after_a, after_b]} =
        Poison.isolate([waiting, failing], [error_at({1, 1}, "lib/u.ex")], 5, @budget)

      # Mix gives no diagnostic to a file it never compiled, so the group stays on trial.
      assert after_a == waiting
      assert after_b.live != failing.live
      assert spent(after_b) == spent(failing) + on_trial_functions(failing)
    end

    test "errors no unit can act on fail the first waiting unit's group" do
      first = on_trial()
      second = on_trial("lib/u.ex")

      {:ok, [after_first, after_second]} =
        Poison.isolate([first, second], [error_at({2, 1}, "lib/other.ex")], 5, @budget)

      assert after_first.live != first.live
      assert spent(after_first) == spent(first) + on_trial_functions(first)
      assert after_second == second
    end

    test "an error away from its cause is traced by the sites its message prints" do
      unit = unit()
      [first, second | _] = unit.sites |> Map.keys() |> Enum.sort()
      count = length(unit.sites[first])

      message =
        "unsupported option: case Juggernaut.Peer.Switch.site(#{first}, #{count}) do ... " <>
          "and __jg_#{second}_c__ and __jg_0_c__"

      error = %{error_at({1, 1}) | message: message}
      {:ok, [after_round]} = Poison.isolate([unit], [error], 5, @budget)

      assert isolated(unit, after_round) ==
               Enum.sort(Unit.keys(unit, unit.sites[first] ++ [second]))

      refute after_round.verbatim?
    end

    test "the sites a message names come before the group at the error's position" do
      unit = unit()

      %{start: group_at, owner: {:group, group}} =
        Enum.find(unit.spans, &match?(%{owner: {:group, [_, _ | _]}}, &1))

      [named | _] = Enum.reject(Map.values(unit.switches) |> Enum.sort(), &(&1 in group))
      error = %{error_at(group_at) | message: "bad: __jg_#{named}_c__"}

      {:ok, [after_round]} = Poison.isolate([unit], [error], 5, @budget)
      assert isolated(unit, after_round) == Unit.keys(unit, [named])

      {:ok, [by_group]} = Poison.isolate([unit], [error_at(group_at)], 5, @budget)
      assert isolated(unit, by_group) == Enum.sort(Unit.keys(unit, group))
    end

    test "Mix's summary diagnostic is ignored next to the errors it repeats" do
      unit = unit()

      summary = %{
        error_at({1, 1})
        | message: "** (CompileError) lib/t.ex: cannot compile module T (errors have been logged)"
      }

      {:ok, [after_round]} =
        Poison.isolate([unit], [summary, error_at(branch_position(unit, 2))], 5, @budget)

      assert isolated(unit, after_round) == Unit.keys(unit, [2])
      {:ok, [alone]} = Poison.isolate([unit], [summary], 5, @budget)
      assert Bisect.active?(alone)
    end

    test "an error without a position is not traced to a mutant" do
      {:ok, [after_round]} = Poison.isolate([unit()], [error_at(nil)], 5, @budget)
      assert Bisect.active?(after_round)
    end

    test "after the last round the file's mutants are bisected" do
      unit = %{unit() | rounds: 2}

      {:ok, [after_round]} =
        Poison.isolate([unit], [error_at(branch_position(unit, 1))], 2, %{
          function: 7,
          file: 1_000
        })

      assert Bisect.active?(after_round)
      assert after_round.bisect.max == %{function: 7, file: 1_000}
      assert after_round.live == []
    end

    test "errors only outside the metamutants are an infrastructure error" do
      unit = unit()

      assert {:error, %Error{type: :infrastructure, message: message}} =
               Poison.isolate([unit], [error_at({2, 1}, "lib/other.ex")], 5, @budget)

      assert message =~ "failed outside the mutants:\nlib/other.ex:2: undefined variable"

      verbatim = Unit.verbatim(unit, "test")
      assert {:error, %Error{}} = Poison.isolate([verbatim], [error_at({2, 1})], 5, @budget)
    end
  end

  describe "build/3 with a compile in this VM" do
    @describetag :tmp
    # Its metamutants call the switch this VM runs on: in a mutation worker the job's own
    # mutant number turns one of them on, and a test fails for no fault of the code under
    # test (HOL-157: a Server.stop/1 mutant was "killed" by `PoisonT.a(1) == 2`). So the
    # self-run leaves these out, as it does every test that sets what a worker runs on.
    @describetag :harness

    setup %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/t.ex"), @source)
      File.write!(Path.join(root, "mix.exs"), "# no project\n")
      on_exit(fn -> SchemataHelpers.unload([PoisonT]) end)

      %{
        root: root,
        opts: [sandbox: Path.join(root, "_build/sb"), compile: SchemataHelpers.vm_compile()]
      }
    end

    defp inputs(poison) do
      mutants = Enum.map(mutate(@source).mutants, &poisoned(&1, poison))
      [%{file: "lib/t.ex", source: @source, mutants: mutants}]
    end

    # The mutant with the replacement of the first `{pick, text}` that picks it.
    defp poisoned(mutant, poison) do
      case Enum.find(poison, fn {pick, _text} -> pick.(mutant) end) do
        {_pick, text} -> %{mutant | replacement: text}
        nil -> mutant
      end
    end

    test "inline and lifted poisoned mutants are isolated; the rest compile", %{
      root: root,
      opts: opts
    } do
      inline = &(&1.original == "x * 2" and &1.replacement == "x / 2")
      lifted = &(&1.position == :guard and &1.replacement == "x >= 0")
      inputs = inputs([{inline, "y * 2"}, {lifted, "x >= y"}])

      assert {:ok, result} = Schemata.build(root, inputs, opts)

      assert result.excluded |> Enum.map(& &1.mutant.replacement) |> Enum.sort() == [
               "x >= y",
               "y * 2"
             ]

      assert Enum.all?(
               result.excluded,
               &(&1.status == :compile_error and &1.reason =~ "undefined variable")
             )

      assert length(result.mutants) == length(hd(inputs).mutants) - 2
      assert [%{status: :error} | rest] = result.compiles
      assert %{status: :ok} = List.last(rest)
      assert result.files == ["lib/t.ex"]
      assert Module.concat(["PoisonT"]).a(1) == 2
    end

    test "a poisoned mutant left after the last round is found by bisection; the rest compile",
         %{root: root, opts: opts} do
      inline = &(&1.original == "x * 2" and &1.replacement == "x / 2")
      inputs = inputs([{inline, "y * 2"}])

      # One round lifts the poisoned mutant; its copy fails too, so the file is bisected.
      assert {:ok, result} = Schemata.build(root, inputs, [rounds: 1] ++ opts)

      assert [%{mutant: %{replacement: "y * 2"}, status: :compile_error, reason: reason}] =
               result.excluded

      assert reason =~ ~r/^compile error: lib\/t.ex:\d+: undefined variable "y"/
      assert length(result.mutants) == length(hd(inputs).mutants) - 1
      assert Enum.all?(result.mutants, &is_integer(&1.switch))
      assert %{status: :ok} = List.last(result.compiles)
      assert length(result.compiles) > 3
      assert Module.concat(["PoisonT"]).b(3) == 6
    end

    test "a compile that fails with no error diagnostic is an infrastructure error", %{
      root: root,
      opts: opts
    } do
      compile = fn _sandbox, _opts ->
        {:ok, %{status: :error, diagnostics: [], verification?: false, output: "it broke", ms: 1}}
      end

      assert {:error, %Error{type: :infrastructure, message: message}} =
               Schemata.build(root, inputs([]), Keyword.put(opts, :compile, compile))

      assert message =~ "without an error diagnostic:\nit broke"
    end

    test "a sync or compile error is returned as it is", %{root: root, opts: opts} do
      assert {:error, %Error{type: :usage}} =
               Schemata.build(root, inputs([]), Keyword.put(opts, :sandbox, root))

      failing = fn _sandbox, _opts -> {:error, Error.infrastructure("no elixir")} end

      assert {:error, %Error{message: "no elixir"}} =
               Schemata.build(root, inputs([]), Keyword.put(opts, :compile, failing))
    end
  end

  test "describe/1 names the file, line and first line of the message" do
    assert Poison.describe(error_at({3, 4})) == ~s(lib/t.ex:3: undefined variable "y")
    assert Poison.describe(error_at(7)) == ~s(lib/t.ex:7: undefined variable "y")
    assert Poison.describe(error_at(nil)) == ~s(lib/t.ex: undefined variable "y")
    assert Text.blame([], 1) == []
  end

  describe "isolate/4, what each error says (HOL-146)" do
    defp named(message), do: %{error_at({1, 1}) | message: message}
    defp switches(unit), do: unit.switches |> Map.values() |> Enum.sort()

    test "with a unit on trial, errors none can act on go to it even beside one that waits" do
      waiting = on_trial()
      idle = %{unit() | file: "lib/u.ex"}

      assert {:ok, [failed, ^idle]} =
               Poison.isolate([waiting, idle], [error_at({2, 1}, "lib/other.ex")], 5, @budget)

      assert spent(failed) == spent(waiting) + on_trial_functions(waiting)
    end

    test "the same error twice acts as once" do
      unit = unit()
      error = error_at(branch_position(unit, 2))
      {:ok, [once]} = Poison.isolate([unit], [error], 5, @budget)

      assert Poison.isolate([unit], [error, error], 5, @budget) == {:ok, [once]}
    end

    test "a unit with no live mutant left is compiled as written, naming the error" do
      unit = %{unit() | live: []}
      {:ok, [as_written]} = Poison.isolate([unit], [error_at({4, 2})], 5, @budget)

      assert as_written.verbatim?
      refute Bisect.active?(as_written)
    end

    test "a summary diagnostic on a mutant's code is not blamed on it" do
      unit = unit()

      summary = %{
        error_at(branch_position(unit, 3))
        | message: "cannot compile file (errors have been logged)"
      }

      {:ok, [after_round]} =
        Poison.isolate([unit], [summary, error_at(branch_position(unit, 2))], 5, @budget)

      assert isolated(unit, after_round) == Unit.keys(unit, [2])
    end

    test "the mutant whose code is at the error comes before the sites the message names" do
      unit = unit()
      error = %{error_at(branch_position(unit, 2)) | message: "bad: __jg_3_c__"}

      {:ok, [after_round]} = Poison.isolate([unit], [error], 5, @budget)
      assert isolated(unit, after_round) == Unit.keys(unit, [2])
    end

    test "a site call names its first switch and the count after it, with many digits" do
      unit = unit()
      known = switches(unit)
      assert length(known) >= 12

      {:ok, [two]} =
        Poison.isolate([unit], [named("Juggernaut.Peer.Switch.site(1, 2)")], 5, @budget)

      assert isolated(unit, two) == Enum.sort(Unit.keys(unit, [1, 2]))

      {:ok, [wide]} =
        Poison.isolate([unit], [named("Juggernaut.Peer.Switch.site(10, 2)")], 5, @budget)

      assert isolated(unit, wide) == Enum.sort(Unit.keys(unit, [10, 11]))

      {:ok, [long]} =
        Poison.isolate([unit], [named("Juggernaut.Peer.Switch.site(1, 10)")], 5, @budget)

      assert isolated(unit, long) == Enum.sort(Unit.keys(unit, Enum.to_list(1..10)))
    end

    test "only the switch module's site call names sites, and a helper names its switch" do
      unit = unit()

      for message <- [
            "JuggernautXPeer.Switch.site(1, 2)",
            "Juggernaut.PeerXSwitch.site(1, 2)",
            "Juggernaut.Peer.SwitchXsite(1, 2)",
            "Juggernaut.Peer.Switch.site(, 2) and __jg__c__"
          ] do
        {:ok, [after_round]} = Poison.isolate([unit], [named(message)], 5, @budget)
        assert Bisect.active?(after_round), message
      end

      {:ok, [helper]} = Poison.isolate([unit], [named("in __jg_11_c__/1")], 5, @budget)
      assert isolated(unit, helper) == Unit.keys(unit, [11])
    end

    test "a failure outside the mutants lists its first ten errors, one a line" do
      errors = for line <- 1..12, do: error_at({line, 1}, "lib/other.ex")

      assert {:error, error} = Poison.isolate([unit()], errors, 5, @budget)

      lines = for line <- 1..10, do: ~s(lib/other.ex:#{line}: undefined variable "y")

      assert error.message ==
               "the sandbox compile failed outside the mutants:\n" <> Enum.join(lines, "\n")

      assert {error.category, error.retry, error.details} ==
               {"compile", false, %{phase: "compile"}}
    end
  end

  test "describe/1 takes the first line of the message after its leading blank lines" do
    error = %{error_at(5) | message: "\n  undefined function f/0\n  more"}
    assert Poison.describe(error) == "lib/t.ex:5: undefined function f/0"
  end
end
