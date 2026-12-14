defmodule Juggernaut.Examples.LibraryTest do
  @moduledoc """
  The example `library` (`test/fixtures/examples/library`): a plain library with a fully
  tested decision core and a weakly tested file. Its runs end with each exit code a gate
  run gives: 0 on the core, 1 on the whole project, 2 on a bad flag and on a `--core` run
  whose core pattern names no file (F8), and 3 when a test fails with no mutant on. A
  `--files` run with that pattern passes, but names it in `unmatched_core` (F8). A change
  that passes by ignoring the weak file is named by every report (HOL-597).
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Acceptance
  alias Juggernaut.Example
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs
  alias Juggernaut.View
  alias Mix.Tasks.Juggernaut.Report

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  @flags ~w(--workers 2 --seed 7 --no-cache)
  @core ~w(--files lib/library/calc.ex)

  setup_all do
    ctx = Example.ctx(Example.copy!("library"))

    typo =
      Example.ctx(
        Example.copy!("library",
          as: "library_typo",
          files: [{".juggernaut.exs", ~s([core: ["lib/libary/calc.ex"]]\n)}]
        )
      )

    typo_warn =
      Example.ctx(
        Example.copy!("library",
          as: "library_typo_warn",
          files: [
            {".juggernaut.exs", ~s([core: ["lib/libary/calc.ex"], unmatched_core: :warn]\n)}
          ]
        )
      )

    broken =
      Example.ctx(
        Example.copy!("library",
          as: "library_broken",
          files: [
            {"test/library/broken_test.exs",
             """
             defmodule Library.BrokenTest do
               use ExUnit.Case, async: true
               test "fails whatever the code", do: assert(Library.Calc.sign(1) == :zero)
             end
             """}
          ]
        )
      )

    ignoring = Example.copy!("library", as: "library_ignoring")
    FixtureProject.git!(ignoring, ~w(checkout -q -b work))
    text = File.read!(Path.join(ignoring, "lib/library/text.ex"))
    ignore = "# juggernaut:ignore-file only text\n"
    Example.write!(ignoring, "lib/library/text.ex", ignore <> text)
    Example.commit!(ignoring, "ignore the weak file")

    %{
      ignoring: Example.run(Example.ctx(ignoring), ~w(--changed) ++ @flags),
      ignoring_root: ignoring,
      core: Example.run(ctx, @core ++ @flags),
      full: Example.run(ctx, ~w(--full) ++ @flags),
      usage: Example.run(ctx, ~w(--nope)),
      typo_files: Example.run(typo, @core ++ @flags),
      typo_core: Example.run(typo, ~w(--core) ++ @flags),
      typo_warn_files: Example.run(typo_warn, @core ++ @flags),
      typo_warn_core: Example.run(typo_warn, ~w(--core) ++ @flags),
      broken: Example.run(broken, @core ++ @flags)
    }
  end

  defp counts(
         run,
         keys \\ ~w(mutants killed survived no_coverage compile_error unproven harness_error)
       ),
       do: Map.take(run.document["summary"]["counts"], keys)

  test "the core passes with every mutant killed (exit 0)", %{core: run} do
    assert run.code == 0
    assert run.document["summary"]["verdict"] == "pass"

    assert counts(run) == %{
             "mutants" => 29,
             "killed" => 29,
             "survived" => 0,
             "no_coverage" => 0,
             "compile_error" => 0,
             "unproven" => 0,
             "harness_error" => 0
           }

    assert run.document["summary"]["score"]["core"] == 100.0
  end

  test "the whole project fails on the weak file alone (exit 1)", %{full: run} do
    summary = run.document["summary"]
    assert run.code == 1 and summary["verdict"] == "fail"

    assert counts(run, ~w(mutants killed survived)) == %{
             "mutants" => 36,
             "killed" => 29,
             "survived" => 7
           }

    assert Enum.map(summary["failures"], &{&1["rule"], &1["file"], &1["score"]}) == [
             {"changed", "lib/library/text.ex", 0.0}
           ]

    assert run.document["survivors"] |> Enum.map(& &1["file"]) |> Enum.uniq() == [
             "lib/library/text.ex"
           ]
  end

  test "a change that only ignores the weak file passes, and every report says so", c do
    assert c.ignoring.code == 0
    summary = c.ignoring.document["summary"]
    assert counts(c.ignoring, ~w(killed survived)) == %{"killed" => 0, "survived" => 0}

    assert summary["new_ignores"] == [
             %{
               "file" => "lib/library/text.ex",
               "line" => 1,
               "prefix" => "juggernaut:ignore",
               "filter" => nil,
               "reason" => "only text"
             }
           ]

    base = c.ignoring_root |> FixtureProject.git!(~w(rev-parse --short=7 main)) |> String.trim()
    assert summary["new_ignores_since"] == %{"commit" => base, "basis" => "base", "run_id" => nil}

    # As recorded: what `--format` and `mix juggernaut.report` render.
    {:ok, run} = Runs.load(Store.root(c.ignoring_root), {:latest, 0})
    html = Path.join(c.ignoring_root, "_build/report.html")
    Mix.shell(Mix.Shell.Process)

    {0, _out, _err} =
      Acceptance.run(Report, ["--output", html], Example.ctx(c.ignoring_root))

    documents =
      for view <- [View.Human, View.Markdown, View.Github, View.Agent, View.MTE],
          do: IO.iodata_to_binary(view.render(run, []))

    for document <- [File.read!(html) | documents],
        do: assert(document =~ "only text" and document =~ base)
  after
    Mix.shell(Mix.Shell.IO)
  end

  test "a bad flag is a usage error (exit 2)", %{usage: run} do
    assert run.code == 2

    assert %{
             "kind" => "error",
             "exit_code" => 2,
             "error" => %{"category" => "usage", "retry" => false}
           } = run.document
  end

  test "a core pattern naming no file is a config error in any scope (exit 2)", c do
    assert c.typo_files.code == 2

    assert %{
             "kind" => "error",
             "exit_code" => 2,
             "error" => %{
               "category" => "config",
               "file" => ".juggernaut.exs",
               "patterns" => ["lib/libary/calc.ex"]
             }
           } = c.typo_files.document

    assert c.typo_core.code == 2
    assert c.typo_core.document["error"]["category"] == "usage"
    assert c.typo_core.document["error"]["message"] =~ ~s(core pattern "lib/libary/calc.ex")
  end

  test "under unmatched_core: :warn it is named, and --core refuses it (exit 2)", c do
    assert c.typo_warn_files.code == 0
    scope = c.typo_warn_files.document["summary"]["scope"]
    assert scope["unmatched_core"] == ["lib/libary/calc.ex"]
    assert c.typo_warn_files.document["summary"]["score"]["core"] == nil

    assert c.typo_warn_core.code == 2
    assert c.typo_warn_core.document["error"]["category"] == "usage"
  end

  test "a test failing with no mutant on is exit 3, never a verdict", %{broken: run} do
    assert run.code == 3

    assert %{
             "kind" => "error",
             "exit_code" => 3,
             "error" => %{"category" => "probe", "retry" => false}
           } =
             run.document

    assert run.document["error"]["file"] == "test/library/broken_test.exs"

    assert List.last(run.stderr) ==
             "category: probe; a retry will not help until the cause is fixed"
  end
end
