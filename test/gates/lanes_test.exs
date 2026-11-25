defmodule Juggernaut.Gates.LanesTest do
  use Juggernaut.UnitCase, async: true

  # The CRAP gate scores the coverage of the run before it. From the unit lane alone,
  # code that only the :fixture tests run reads as uncovered and scores as untested.
  test "the alias that runs the CRAP gate covers the whole suite; the precommit runs the unit lane" do
    aliases = Mix.Project.config()[:aliases]
    gated = for {name, steps} <- aliases, is_list(steps), "gates.crap" in steps, do: name

    assert gated == [:gates]

    assert [test] = Enum.filter(aliases[:gates], &String.starts_with?(&1, "test"))
    assert test =~ "--cover"
    refute test =~ "--exclude"
    refute test =~ "--only"

    assert "test --exclude fixture" in aliases[:precommit]
  end
end
