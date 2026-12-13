defmodule Juggernaut.View.InvalidMutantsTest do
  @moduledoc """
  Invalid mutants (HOL-382): a mutant whose file does not compile with it in place is
  dropped. It is not killed, not survived, not scored and not listed as undecided, and
  every view names it, with its file, line and operator, as the mutator bug it is.
  """

  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.Github
  alias Juggernaut.View.Human
  alias Juggernaut.View.Live
  alias Juggernaut.View.Markdown
  alias Juggernaut.View.MTE

  @id "Client.retry/2:integer:77ab012"
  @reason "compile error: lib/demo/client.ex:119: unsupported option :juggernaut given to for"
  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  defp run(n \\ 1), do: Fixtures.invalid_run(n, version: "0.0.0-test")
  defp text(iodata), do: IO.iodata_to_binary(iodata)
  defp decode(iodata), do: iodata |> text() |> Jason.decode!()

  @line "1 invalid mutant was dropped: the build could not include it, so it is not scored; " <>
          "it is a mutator bug to report: lib/demo/client.ex:122 integer"

  test "are the compile errors of a run, in its order" do
    assert [{%{id: @id}, %{status: :compile_error, reason: @reason}}] =
             View.invalid_mutants(run())

    assert View.invalid_mutants(Fixtures.run()) == []
  end

  test "are named in one line: the first five sites, then how many more" do
    assert View.invalid_line(run()) == @line
    assert View.invalid_line(Fixtures.run()) == nil

    line = View.invalid_line(run(7), &"`#{&1}`")
    assert line =~ ~r/^7 invalid mutants were dropped: /
    sites = line |> String.split("to report: ") |> List.last() |> String.split(", ")
    assert sites == List.duplicate("`lib/demo/client.ex:122 integer`", 5) ++ ["2 more"]
  end

  test "the human and markdown summaries warn of them" do
    assert text(Human.render(run(), @opts)) =~ "Warning   " <> @line
    refute text(Human.render(Fixtures.run(), @opts)) =~ "invalid mutant"

    assert text(Markdown.render(run(), [])) =~
             "**Warning:** 1 invalid mutant was dropped: the build could not include it, so it is " <>
               "not scored; it is a mutator bug to report: `lib/demo/client.ex:122 integer`\n\n"
  end

  test "the agent document lists them apart, never in not_scored" do
    document = decode(Agent.render(run(), @opts))

    assert document["invalid_mutants"] == [
             %{
               "id" => @id,
               "file" => "lib/demo/client.ex",
               "line" => 122,
               "function" => "Demo.Client.retry/2",
               "operator" => "integer",
               "variant" => "zero",
               "original" => "3",
               "replacement" => "0",
               "reason" => @reason
             }
           ]

    assert document["not_scored"] == []
    assert document["summary"]["counts"]["compile_error"] == 1
    assert decode(Agent.render(Fixtures.run(), @opts))["invalid_mutants"] == []
  end

  test "the JSON report leaves them out of its files and lists them in its juggernaut object" do
    report = decode(MTE.render(run(), @opts))
    ids = for {_file, %{"mutants" => ms}} <- report["files"], m <- ms, do: m["id"]

    refute @id in ids
    assert length(ids) == 5
    assert [%{"id" => @id, "operator" => "integer"}] = report["juggernaut"]["invalid_mutants"]

    assert @id in (Fixtures.run()
                   |> MTE.render(@opts)
                   |> decode()
                   |> Map.fetch!("files")
                   |> ids())
  end

  defp ids(files), do: for({_file, %{"mutants" => ms}} <- files, m <- ms, do: m["id"])

  test "stderr says so in every format: each one, the first ten, then how many more" do
    assert [{:stderr, lines}] = Live.invalid(run())

    assert text(lines) ==
             "warning: 1 invalid mutant was dropped: the build could not include it, so it is " <>
               "not scored; it is a mutator bug to report:\n" <>
               "  #{@id} at lib/demo/client.ex:122 integer: #{@reason}\n"

    assert [{:stderr, lines}] = Live.invalid(run(12))
    lines = lines |> text() |> String.split("\n", trim: true)
    assert length(lines) == 12

    assert List.last(lines) ==
             "  ... and 2 more: invalid_mutants in the agent document lists every one"

    assert Live.invalid(Fixtures.run()) == []
  end

  test "the GitHub format warns at each one's line" do
    output = text(Github.render(run(), []))

    assert output =~
             ~r"::warning file=lib/demo/client.ex,line=122,col=\d+,title=Invalid mutant Client.retry/2%3Ainteger%3A77ab012::integer:zero: "

    [mutant] = for m <- run().mutants, m.id == @id, do: m

    assert output =~
             Github.escape_data(
               "integer:zero: #{String.trim_trailing(mutant.diff)}\n" <>
                 "the build could not include this mutant, so it was dropped and not scored; " <>
                 "it is a mutator bug to report: #{@reason}"
             )

    refute text(Github.render(Fixtures.run(), [])) =~ "Invalid mutant"
  end
end
