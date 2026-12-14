defmodule Juggernaut.Examples.CharactersTest do
  @moduledoc """
  The example `characters` (`test/fixtures/examples/characters`): conditions after a name in
  Devanagari and after an emoji. With every mutant off the code must do what is written, and
  each mutant must change what its diff shows (HOL-601).
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    root = Example.copy!("characters")
    run = Example.run(Example.ctx(root), ~w(--full --workers 2 --seed 7 --no-cache))
    %{run: run, mutants: Example.mutants(root)}
  end

  test "every mutant is made and killed", %{run: run, mutants: mutants} do
    assert for({mutant, result} <- mutants, result.status != :killed, do: {mutant.diff, result}) ==
             []

    assert {run.code, run.document["summary"]["verdict"]} == {0, "pass"}

    changes = for {m, _result} <- mutants, do: {m.original, m.replacement}

    for change <- [{"!a", "a"}, {"-a", "a"}, {"-a + b", "-a - b"}, {"नाम && !a", "नाम || !a"}],
        do: assert(change in changes, inspect(changes))
  end

  test "no line is left out", %{run: run} do
    assert for(%{"code" => "unclear_column"} = event <- run.events, do: event) == []
  end
end
