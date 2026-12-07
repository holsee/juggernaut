defmodule Juggernaut.Mutator.WalkCorpusTest do
  @moduledoc """
  Every mutant the walk offers in `test/fixtures/walk/corpus.ex`, one form of each kind
  the walk tells apart, pinned in the golden file `walk_corpus.txt`: where it is, in which
  position, by which operator, at which path, and its text before and after. A change to
  how any form is walked shows up there line by line (`JUGGERNAUT_UPDATE_GOLDEN=1`
  rewrites it, for a change that means to).

  Unlike the corpus of `lib/` (`Juggernaut.Schemata.CorpusTest`), this one is read from
  the test tree, so it is the same in Juggernaut's own mutation workers.
  """
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.Mutator

  @corpus Path.expand("../../fixtures/walk/corpus.ex", __DIR__)

  defp line(m) do
    {{l1, c1}, {l2, c2}} = {m.location.start, m.location.end}
    {name, arity} = m.function

    Enum.join(
      [
        "#{l1}:#{c1}-#{l2}:#{c2}",
        "#{name}/#{arity}##{m.clause}",
        m.position,
        "#{m.operator}:#{m.variant}",
        Enum.join(m.path, "."),
        inspect(m.original) <> " -> " <> inspect(m.replacement)
      ],
      " "
    ) <> "\n"
  end

  test "the walk offers the corpus's mutants, each where and as the golden file says" do
    source = File.read!(@corpus)
    {:ok, result} = Mutator.mutate("lib/corpus.ex", source, Mutator.default_opts())
    header = "compile-time sites: #{result.compile_time}\n"
    assert_golden("walk_corpus.txt", [header | Enum.map(result.mutants, &line/1)])
  end
end
