defmodule Juggernaut.View.InvalidMutantsTest do
  @moduledoc """
  Invalid mutants (HOL-382): the mutants the build could not include (`compile_error`).
  None is killed, survived or scored. Each stays where 0.5.2 put it (the agent document's
  `not_scored`, the JSON report's `files` as `CompileError`) and is also listed in
  `invalid_mutants` with its cause. One the compiler rejected is a mutator bug, and every
  view names it with its file, line and operator. One the build cannot include by design
  (in a macro body, say) is a known limit: one note says how many and where to look.
  """

  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.Result
  alias Juggernaut.Schemata.Unit
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.Github
  alias Juggernaut.View.Human
  alias Juggernaut.View.Live
  alias Juggernaut.View.Markdown
  alias Juggernaut.View.MTE

  @id "Client.retry/2:integer:77ab012"
  @limit_ids ["Client.retry/2:integer:20000c2", "Client.retry/2:integer:30000c3"]
  @reason "compile error: lib/demo/client.ex:119: unsupported option :juggernaut given to for"
  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  # One mutant the compiler rejected; with `limits`, the last ones are known limits.
  defp run(n \\ 1, limits \\ 0),
    do: Fixtures.invalid_run(n, version: "0.0.0-test", limits: limits)

  # One rejected mutant and two in a macro body; and the two alone.
  defp mixed, do: run(3, 2)
  defp limits_only, do: run(2, 2)

  defp text(iodata), do: IO.iodata_to_binary(iodata)
  defp decode(iodata), do: iodata |> text() |> Jason.decode!()

  @line "1 invalid mutant was dropped: the compiler rejected it, so it is not scored; " <>
          "if it is in a macro's own language (an Ecto query), list the macro in raw_calls, " <>
          "otherwise it is a mutator bug to report: lib/demo/client.ex:122 integer"

  @note "2 mutants were left out, not scored: the build cannot include them by design " <>
          "(a macro body, a default argument of a lifted function, or code it cannot " <>
          "place), a known limit; invalid_mutants in the agent document lists each with " <>
          "its reason"

  test "the build's limits are told from the mutants the compiler rejected" do
    assert Unit.limit?(Fixtures.limit_reason())
    refute Unit.limit?(@reason)
    refute Unit.limit?(nil)

    for reason <- [
          "a mutant in a default argument of a lifted function is never reached",
          "the file does not parse",
          "its location is not in the file",
          "its function clause is not in the file"
        ] do
      assert Unit.limit?(reason), reason
    end

    assert View.invalid_cause(%Result{mutant_id: "a", status: :compile_error, reason: @reason}) ==
             "rejected"
  end

  test "are the compile errors of a run, in its order, the rejected ones apart" do
    assert [{%{id: @id}, %{status: :compile_error, reason: @reason}} | limits] =
             View.invalid_mutants(mixed())

    assert Enum.map(limits, fn {m, _r} -> m.id end) == @limit_ids
    assert [{%{id: @id}, _result}] = View.rejected_mutants(mixed())
    assert View.rejected_mutants(limits_only()) == []
    assert View.invalid_mutants(Fixtures.run()) == []
  end

  test "the rejected ones are named in one line: the first five sites, then how many more" do
    assert View.invalid_line(run()) == @line
    assert View.invalid_line(mixed()) == @line
    assert View.invalid_line(limits_only()) == nil
    assert View.invalid_line(Fixtures.run()) == nil

    line = View.invalid_line(run(7), &"`#{&1}`")
    assert line =~ ~r/^7 invalid mutants were dropped: the compiler rejected them/
    sites = line |> String.split("to report: ") |> List.last() |> String.split(", ")
    assert sites == List.duplicate("`lib/demo/client.ex:122 integer`", 5) ++ ["2 more"]
  end

  test "the known limits are one note, never called a bug" do
    assert View.limit_line(mixed()) == @note
    assert View.limit_line(limits_only()) == @note

    assert View.limit_line(run(1, 1)) ==
             "1 mutant was left out, not scored: the build cannot include it by design " <>
               "(a macro body, a default argument of a lifted function, or code it cannot " <>
               "place), a known limit; invalid_mutants in the agent document lists each " <>
               "with its reason"

    assert View.limit_line(run()) == nil
    assert View.limit_line(Fixtures.run()) == nil
  end

  test "the human and markdown summaries warn of the rejected ones and note the limits" do
    human = text(Human.render(mixed(), @opts))
    assert human =~ "Warning   " <> @line
    assert human =~ "Note      " <> @note

    limits = text(Human.render(limits_only(), @opts))
    assert limits =~ "Note      " <> @note
    refute limits =~ "mutator bug"
    refute text(Human.render(Fixtures.run(), @opts)) =~ ~r/invalid mutant|left out, not scored/

    markdown = text(Markdown.render(mixed(), []))

    assert markdown =~
             "**Warning:** 1 invalid mutant was dropped: the compiler rejected it, so it is " <>
               "not scored; if it is in a macro's own language (an Ecto query), list the macro in " <>
               "raw_calls, otherwise it is a mutator bug to report: `lib/demo/client.ex:122 integer`\n\n"

    assert markdown =~ "**Note:** " <> @note <> "\n\n"
    refute text(Markdown.render(limits_only(), [])) =~ "mutator bug"
  end

  test "the agent document keeps them in not_scored, and lists each with its cause" do
    document = decode(Agent.render(mixed(), @opts))

    assert [
             %{
               "id" => @id,
               "file" => "lib/demo/client.ex",
               "line" => 122,
               "function" => "Demo.Client.retry/2",
               "operator" => "integer",
               "variant" => "zero",
               "original" => "3",
               "replacement" => "0",
               "cause" => "rejected",
               "reason" => @reason
             }
             | limits
           ] = document["invalid_mutants"]

    assert Enum.map(limits, &{&1["id"], &1["cause"], &1["reason"]}) ==
             Enum.map(@limit_ids, &{&1, "limit", Fixtures.limit_reason()})

    assert Enum.map(document["not_scored"], &{&1["id"], &1["status"]}) ==
             Enum.map([@id | @limit_ids], &{&1, "compile_error"})

    assert document["summary"]["counts"]["compile_error"] == 3
    assert decode(Agent.render(Fixtures.run(), @opts))["invalid_mutants"] == []
  end

  test "the JSON report keeps them in its files as CompileError, and lists them too" do
    report = decode(MTE.render(mixed(), @opts))

    mutants =
      for {_file, %{"mutants" => ms}} <- report["files"], m <- ms, into: %{}, do: {m["id"], m}

    for id <- [@id | @limit_ids] do
      assert %{"status" => "CompileError", "statusReason" => _reason} = mutants[id]
    end

    assert mutants[@id]["statusReason"] == @reason

    assert Enum.map(report["juggernaut"]["invalid_mutants"], &{&1["id"], &1["cause"]}) ==
             [{@id, "rejected"} | Enum.map(@limit_ids, &{&1, "limit"})]

    assert MTE.status(%Result{mutant_id: @id, status: :compile_error}) == "CompileError"
  end

  test "stderr names each rejected one in every format, then notes the limits" do
    assert [{:stderr, lines}] = Live.invalid(mixed())

    assert text(lines) ==
             "warning: 1 invalid mutant was dropped: the compiler rejected it, so it is " <>
               "not scored; if it is in a macro's own language (an Ecto query), list the macro in " <>
               "raw_calls, otherwise it is a mutator bug to report:\n" <>
               "  #{@id} at lib/demo/client.ex:122 integer: #{@reason}\n" <>
               "note: " <> @note <> "\n"

    assert [{:stderr, lines}] = Live.invalid(limits_only())
    assert text(lines) == "note: " <> @note <> "\n"

    assert [{:stderr, lines}] = Live.invalid(run(12))
    lines = lines |> text() |> String.split("\n", trim: true)
    assert length(lines) == 12

    assert List.last(lines) ==
             "  ... and 2 more: invalid_mutants in the agent document lists every one"

    assert Live.invalid(Fixtures.run()) == []
  end

  test "the GitHub format warns at each rejected one's line, and notes the limits once" do
    output = text(Github.render(mixed(), []))

    assert output =~
             ~r"::warning file=lib/demo/client.ex,line=122,col=\d+,title=Invalid mutant Client.retry/2%3Ainteger%3A77ab012::integer:zero: "

    [mutant] = for m <- mixed().mutants, m.id == @id, do: m

    assert output =~
             Github.escape_data(
               "integer:zero: #{String.trim_trailing(mutant.diff)}\n" <>
                 "the compiler rejected this mutant, so it was dropped and not scored; " <>
                 "if it is in a macro's own language (an Ecto query), list the macro in raw_calls, " <>
                 "otherwise it is a mutator bug to report: #{@reason}"
             )

    for id <- @limit_ids, do: refute(output =~ "Invalid mutant " <> Github.escape_property(id))
    assert length(String.split(output, "left out, not scored")) == 2

    limits = text(Github.render(limits_only(), []))
    refute limits =~ "Invalid mutant"
    assert limits =~ "Note      " <> Github.escape_data(@note)
    refute text(Github.render(Fixtures.run(), [])) =~ "Invalid mutant"
  end
end
