defmodule Juggernaut.Gates.LanesTest do
  use Juggernaut.UnitCase, async: true

  alias Mix.Tasks.Gates.Test, as: GatesTest

  # The CRAP gate scores the coverage of the run before it. From the unit lane alone,
  # code that only the :fixture tests run reads as uncovered and scores as untested.
  test "the alias that runs the CRAP gate covers the whole suite; the precommit runs the unit lane" do
    aliases = Mix.Project.config()[:aliases]
    gated = for {name, steps} <- aliases, is_list(steps), "gates.crap" in steps, do: name

    assert gated == [:gates]

    assert [test] = Enum.filter(aliases[:gates], &(&1 =~ ~r/^(gates\.)?test\b/))
    assert test == "gates.test --cover"
    refute test =~ "--exclude"
    refute test =~ "--only"

    assert "test --exclude fixture" in aliases[:precommit]
    assert aliases[:"test.integration"] == ["gates.test --only fixture"]
  end

  defp file(path, db? \\ false), do: %{path: path, db?: db?}

  test "the suite runs as the unit lane and the integration partitions that have files" do
    files = [file("test/a_test.exs"), file("test/b_test.exs")]

    assert [
             %{name: "u", args: ["--exclude", "fixture"]},
             %{name: "p1", args: ["--only", "fixture", "test/a_test.exs"]},
             %{name: "p2", args: ["--only", "fixture", "test/b_test.exs"]}
           ] = GatesTest.jobs(files, 3, false)

    assert [%{name: "p1"}, %{name: "p2"}] = GatesTest.jobs(files, 3, true)
    assert [%{name: "p1", args: ["--only", "fixture", _, _]}] = GatesTest.jobs(files, 1, true)
  end

  test "the database modules share a partition, and the split is the same every time" do
    files =
      [file("test/db1_test.exs", true), file("test/db2_test.exs", true)] ++
        for(n <- 1..4, do: file("test/m#{n}_test.exs"))

    split = GatesTest.split(files, 3)
    assert split == GatesTest.split(Enum.reverse(files), 3)
    assert Enum.count(split, &("test/db1_test.exs" in &1)) == 1
    assert Enum.find(split, &("test/db1_test.exs" in &1)) |> Enum.member?("test/db2_test.exs")
    assert split |> List.flatten() |> Enum.sort() == files |> Enum.map(& &1.path) |> Enum.sort()
    assert length(split) == 3 and Enum.all?(split, &(&1 != []))
  end
end
