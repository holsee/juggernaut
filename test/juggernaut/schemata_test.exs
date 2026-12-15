defmodule Juggernaut.SchemataTest do
  # Metamutants are compiled into this VM and switched through one :persistent_term key.
  use Juggernaut.UnitCase, async: false

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Diff
  alias Juggernaut.Peer.Recorder
  alias Juggernaut.Peer.Switch
  alias Juggernaut.Schemata
  alias Juggernaut.Schemata.Unit
  alias Juggernaut.SchemataHelpers

  @fixture Path.expand("../fixtures/plain_lib", __DIR__)
  @files ~w(lib/plain_lib/query.ex lib/plain_lib/core.ex lib/plain_lib/text.ex lib/plain_lib/lookup.ex)
  @config [raw_calls: [{PlainLib.Query, :where}]]

  # The calls each fixture module is judged by.
  @calls %{
    "Core" => [
      clamp: [5, 0, 10],
      clamp: [-1, 0, 10],
      clamp: [11, 0, 10],
      clamp: [1, 5, 0],
      sign: [0],
      sign: [3],
      sign: [-3],
      limit: []
    ],
    "Text" => [
      shout: ["hi"],
      suffix: ["a"],
      words: ["a b  c"],
      short?: ["abc"],
      short?: ["abcdef"],
      greet: [""],
      greet: ["bob"]
    ],
    "Lookup" => [adults: [], minors: [17], minors: [18]]
  }

  setup_all do
    inputs = SchemataHelpers.inputs(@fixture, @files, @config)
    units = Schemata.units(inputs)
    Code.put_compiler_option(:ignore_module_conflict, true)

    {modules, _warnings} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        for unit <- units,
            {module, _binary} <- Code.compile_string(unit.rendered, unit.file),
            do: module
      end)

    on_exit(fn ->
      Code.put_compiler_option(:ignore_module_conflict, false)
      :persistent_term.erase(Switch.key())
      SchemataHelpers.unload(modules)
    end)

    %{inputs: inputs, units: units}
  end

  setup do
    :persistent_term.erase(Switch.key())
    :ok
  end

  defp outcomes(prefix) do
    for {name, calls} <- Enum.sort(@calls), {fun, args} <- calls, into: %{} do
      module = Module.concat([prefix, "PlainLib", name])

      outcome =
        try do
          {:ok, apply(module, fun, args)}
        rescue
          error -> {:raise, error.__struct__}
        end

      {{name, fun, args}, outcome}
    end
  end

  # The mutant's file patched with it alone, compiled as Oracle.PlainLib.*.
  defp oracle(inputs, mutant) do
    for input <- inputs, input.file != "lib/plain_lib/query.ex" do
      lines = String.split(input.source, "\n")

      source =
        if input.file == mutant.file,
          do: lines |> Diff.patch(mutant.location, mutant.replacement) |> Enum.join("\n"),
          else: input.source

      source
      |> String.replace("defmodule PlainLib.", "defmodule Oracle.PlainLib.")
      |> then(&ExUnit.CaptureIO.with_io(:stderr, fn -> Code.compile_string(&1, "oracle.ex") end))
    end

    outcomes("Oracle")
  end

  test "every live mutant of the fixture is switched; none is left out", %{units: units} do
    mutants = Enum.flat_map(units, &Unit.switched/1)
    assert length(mutants) == 69
    assert Enum.all?(units, &(&1.excluded == %{}))

    # Each file numbers its own from the start of its block, and no two blocks meet.
    for unit <- units do
      switches = unit |> Unit.switched() |> Enum.map(& &1.switch) |> Enum.sort()
      assert switches == Enum.to_list(unit.base..(unit.base + length(switches) - 1)//1)
    end

    assert mutants |> Enum.uniq_by(& &1.switch) |> length() == 69
  end

  test "switch 0 behaves as the code as written", %{inputs: inputs} do
    original = oracle(inputs, %{file: nil})
    assert outcomes("Elixir") == original
    Switch.set(0)
    assert outcomes("Elixir") == original
  end

  test "each switch turns exactly its own mutant on", %{inputs: inputs, units: units} do
    original = oracle(inputs, %{file: nil})

    changed =
      for unit <- units, mutant <- Unit.switched(unit) do
        expected = oracle(inputs, mutant)
        Switch.set(mutant.switch)
        assert {mutant.id, outcomes("Elixir")} == {mutant.id, expected}
        Switch.set(0)
        expected != original
      end

    # Most mutants change some outcome, so the comparison is not vacuous.
    assert Enum.count(changed, & &1) >= 50
  end

  test "exports are those of the code as written", %{inputs: inputs} do
    oracle(inputs, %{file: nil})

    for name <- ~w(Core Text Lookup) do
      assert Module.concat(["PlainLib", name]).__info__(:functions) ==
               Module.concat(["Oracle", "PlainLib", name]).__info__(:functions)
    end
  end

  test "lifted functions keep their clauses and add private copies", %{units: units} do
    core = Enum.find(units, &(&1.file == "lib/plain_lib/core.ex"))
    assert core.rendered =~ "def sign(0 = jg_a1), do: (case Juggernaut.Peer.Switch.site("
    # The first of sign's own copies, after the eight mutants of clamp.
    copy = "__jg_#{core.base + 8}_sign__"
    assert core.rendered =~ "\ndefp #{copy}(n) when n > 0, do: :positive\n"
    refute core.rendered =~ "__jg_0_"
    exports = Module.concat(["PlainLib", "Core"]).__info__(:functions)
    assert {:sign, 1} in exports
    refute {String.to_atom(copy), 1} in exports
  end

  test "in probe mode sites record their hits and run the code as written",
       %{inputs: inputs, units: units} do
    original = oracle(inputs, %{file: nil})
    on_exit(&Recorder.disarm/0)
    Recorder.start_job(self(), [])
    Switch.set(Switch.probe())

    assert outcomes("Elixir") == original
    sites = units |> Enum.map(& &1.sites) |> Enum.reduce(%{}, &Map.merge/2)
    hits = Recorder.finish_job() |> Map.new(fn {site, _label} -> {site, true} end)

    assert map_size(hits) > 0
    assert Enum.all?(Map.keys(hits), &Map.has_key?(sites, &1))
    # Every function of the fixture is called, so every outermost site runs.
    sign = Enum.find(units, &(&1.file == "lib/plain_lib/core.ex")).rendered

    [first] =
      Regex.run(~r/def sign\(0 = jg_a1\), do: \(case Juggernaut.Peer.Switch.site\((\d+),/, sign,
        capture: :all_but_first
      )

    assert Map.has_key?(hits, String.to_integer(first))
  end

  test "ignored mutants are not compiled", %{inputs: inputs, units: units} do
    ignored = for input <- inputs, m <- input.mutants, m.ignore, do: m.key
    assert length(ignored) == 3
    switched = units |> Enum.flat_map(&Map.keys(&1.switches)) |> MapSet.new()
    refute Enum.any?(ignored, &MapSet.member?(switched, &1))
  end
end
