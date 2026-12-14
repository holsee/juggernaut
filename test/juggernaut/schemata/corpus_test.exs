defmodule Juggernaut.Schemata.CorpusTest do
  @moduledoc """
  Metamutants of a corpus (Juggernaut's own sources and the fixture project): each one
  parses, defines the same modules, and switches every mutant it does not leave out for a
  stated reason.
  """
  use Juggernaut.UnitCase, async: true

  # Reads the project's own sources: in a mutation worker those are metamutants.
  @moduletag :source_corpus

  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Schemata
  alias Juggernaut.Schemata.Unit
  alias Juggernaut.SchemataHelpers

  @root Path.expand("../../..", __DIR__)

  setup_all do
    files =
      Path.wildcard(Path.join(@root, "lib/**/*.ex")) ++
        Path.wildcard(Path.join(@root, "test/fixtures/*/lib/**/*.ex"))

    files = files |> Enum.map(&Path.relative_to(&1, @root)) |> Enum.sort()
    %{units: @root |> SchemataHelpers.inputs(files) |> Schemata.units()}
  end

  defp modules(source) do
    source |> Sourceror.parse_string!() |> ModuleScan.modules() |> Enum.map(& &1.module)
  end

  # All of lib/ is parsed twice. Alone on two cores that takes 14 s, but 74 s beside the
  # mutants of MutatorPropertyTest, which parse as much and more on the same cores.
  @tag timeout: 300_000
  test "every metamutant parses and defines the modules of its file", %{units: units} do
    # A unit per scheduler at once: each metamutant is parsed twice.
    failures =
      units
      |> Task.async_stream(
        fn unit ->
          result = Code.string_to_quoted(unit.rendered, file: unit.file)

          if not match?({:ok, _}, result) or modules(unit.rendered) != modules(unit.text.source),
            do: [{unit.file, result}],
            else: []
        end,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, failures} -> failures end)

    assert failures == []
    assert Enum.count(units, &Unit.metamutant?/1) > 50
  end

  test "mutants are left out only for a stated reason, and most are switched", %{units: units} do
    excluded = for unit <- units, {_key, entry} <- unit.excluded, do: entry.reason
    switched = Enum.sum(Enum.map(units, &map_size(&1.switches)))

    reasons = excluded |> Enum.map(&(String.split(&1, ":") |> hd())) |> Enum.frequencies()

    assert Enum.all?(Map.keys(reasons), &(&1 in known_reasons())), inspect(reasons)
    assert switched > 20 * length(excluded)
  end

  test "switches are unique across the run and consecutive within each site", %{units: units} do
    all = Enum.flat_map(units, &Map.values(&1.switches))
    assert length(all) == length(Enum.uniq(all))

    for unit <- units, {first, switches} <- unit.sites do
      assert switches == Enum.to_list(first..(first + length(switches) - 1)//1)
    end
  end

  defp known_reasons do
    [
      "a mutant in a macro body runs at compile time, so no run-time switch can turn it on",
      "a mutant in a default argument of a lifted function is never reached",
      "its function cannot be lifted"
    ]
  end
end
