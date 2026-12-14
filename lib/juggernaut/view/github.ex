defmodule Juggernaut.View.Github do
  @moduledoc """
  The GitHub Actions format (`--format github`, design notes §5.4): one workflow-command
  annotation per survivor, then the run summary as one annotation.

      ::error file=lib/a.ex,line=41,col=5,title=Survived mutant Grant.check/2%3Arelational%3A4be1c09::relational:>=: @@ -41 +41 @@%0A-a > b%0A+a >= b

  A survivor on core, or in a file that failed its threshold (or in any file when the run
  as a whole failed `per: :run`), is an `::error`; others are `::warning`. The summary is an
  `::error` unless the gate passed (`::notice`). After it, each mutant killed only by
  integration tests (it counts as killed) is a `::notice` at its line, so a reviewer sees
  where no unit test catches the change, and each mutant the compiler rejected (an invalid
  mutant, HOL-382: not scored; a mutator bug, or a macro to list in `raw_calls`) is a
  `::warning` at its line; those the build cannot include by design are one `Note` line
  of the summary. Last, each new ignore comment (HOL-597) is a `::notice` at its line, so a
  reviewer sees what a change stopped testing. Values are escaped as the Actions toolkit does: `%`, CR and LF in
  messages, and also `:` and `,` in properties.
  Every survivor is printed; GitHub itself shows only a limited number of annotations per
  step, so the summary repeats the counts.

  Options: see `Juggernaut.View`.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.View
  alias Juggernaut.View.Human

  @doc "The annotations of `run`, one per line."
  @spec render(Run.t(), keyword() | View.options()) :: iodata()
  def render(%Run{} = run, opts) do
    ignores = if run.summary, do: run.summary.new_ignores, else: []
    [mutants(run, opts), Enum.map(ignores, &ignore_notice/1)]
  end

  @doc "The annotations of `run`'s mutants and its summary, without its new ignore comments."
  @spec mutants(Run.t(), keyword() | View.options()) :: iodata()
  def mutants(%Run{} = run, opts) do
    opts = opts |> View.options!() |> Map.put(:ansi, false)
    summary = run.summary || %Summary{verdict: nil, exit_code: nil}
    failing = failing(summary)

    [
      Enum.map(View.survivors(run, opts), &annotation(&1, failing)),
      verdict(run, summary, opts),
      Enum.map(View.integration_only(run, opts), &integration_notice/1),
      Enum.map(View.rejected_mutants(run), &invalid_warning/1)
    ]
  end

  defp failing(summary) do
    Enum.reduce(summary.failures, MapSet.new(), fn
      %{rule: :changed, file: nil}, acc -> MapSet.put(acc, :run)
      %{file: file}, acc when is_binary(file) -> MapSet.put(acc, file)
      _failure, acc -> acc
    end)
  end

  defp annotation({%Mutant{} = mutant, result, status}, failing) do
    {line, column} = mutant.location.start

    level =
      if mutant.core? or MapSet.member?(failing, mutant.file) or MapSet.member?(failing, :run),
        do: "error",
        else: "warning"

    message = "#{family(mutant)}: #{String.trim_trailing(mutant.diff)}\n" <> tests(result)

    command(
      level,
      [file: mutant.file, line: line, col: column, title: "#{title(status)} #{mutant.id}"],
      message
    )
  end

  # A kill only an integration test made: no unit test catches this change.
  defp integration_notice({%Mutant{} = mutant, result}) do
    {line, column} = mutant.location.start
    killer = if result.killed_by, do: result.killed_by.id, else: "an integration test"

    message =
      "#{family(mutant)}: #{String.trim_trailing(mutant.diff)}\n" <>
        "every unit test passed with this mutant on; killed by #{killer}"

    command(
      "notice",
      [
        file: mutant.file,
        line: line,
        col: column,
        title: "Killed only by integration #{mutant.id}"
      ],
      message
    )
  end

  # A mutant the compiler rejected (HOL-382): not scored; a mutator bug, or a macro whose
  # own language was mutated, to list in `raw_calls`.
  defp invalid_warning({%Mutant{} = mutant, result}) do
    {line, column} = mutant.location.start

    message =
      "#{family(mutant)}: #{String.trim_trailing(mutant.diff)}\n" <>
        "the compiler rejected this mutant, so it was dropped and not scored; " <>
        "if it is in a macro's own language (an Ecto query), list the macro in raw_calls, " <>
        "otherwise it is a mutator bug to report: #{result.reason}"

    command(
      "warning",
      [file: mutant.file, line: line, col: column, title: "Invalid mutant #{mutant.id}"],
      message
    )
  end

  defp ignore_notice(ignore) do
    {_place, comment, reason} = View.new_ignore(ignore)

    command(
      "notice",
      [file: ignore["file"], line: ignore["line"], title: "New ignore comment"],
      "#{comment} #{reason}\nthe mutants it covers are not tested: check the reason"
    )
  end

  defp title(:survived), do: "Survived mutant"
  defp title(:no_coverage), do: "Mutant without coverage"
  defp title(:timeout), do: "Timeout scored as survived"

  defp family(%Mutant{operator: operator, variant: nil}), do: "#{operator}"
  defp family(%Mutant{operator: operator, variant: variant}), do: "#{operator}:#{variant}"

  defp tests(%{tests: []}), do: "no test executes this code"
  defp tests(%{tests: tests}), do: "tests ran: " <> Enum.map_join(tests, ", ", & &1.id)

  defp verdict(run, summary, opts) do
    level = if summary.verdict == :pass, do: "notice", else: "error"
    title = "Juggernaut gate: #{summary.verdict || "no verdict"}"
    command(level, [title: title], IO.iodata_to_binary(Human.summary(run, opts)))
  end

  defp command(level, properties, message) do
    props =
      Enum.map_join(properties, ",", fn {key, value} -> "#{key}=#{escape_property(value)}" end)

    ["::", level, " ", props, "::", escape_data(String.trim_trailing(message)), ?\n]
  end

  @doc "Escapes a workflow-command message (`%`, CR, LF)."
  @spec escape_data(String.t()) :: String.t()
  def escape_data(text) do
    text
    |> String.replace("%", "%25")
    |> String.replace("\r", "%0D")
    |> String.replace("\n", "%0A")
  end

  @doc "Escapes a workflow-command property value (as `escape_data/1`, plus `:` and `,`)."
  @spec escape_property(term()) :: String.t()
  def escape_property(value) do
    value
    |> to_string()
    |> escape_data()
    |> String.replace(":", "%3A")
    |> String.replace(",", "%2C")
  end
end
