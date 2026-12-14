defmodule Juggernaut.View.Explain do
  @moduledoc """
  One mutant of a run in full (`mix juggernaut.explain`, see the
  [agent output guide](agent-output.md)): where it is, what changed (diff and source
  excerpt), its status and kill kind, the test that killed it (`file:line`) or the tests
  that ran and passed, why those tests were selected, the nearest miss, any ignore
  comment or triage claim, where a reused result came from, the control rerun and its
  duration.

  The agent document is `{"format": 1, "kind": "explain", "run_id": ..., "mutant": ...}`
  where `mutant` is the agent survivor object (`Juggernaut.View.Agent.survivor/4`)
  followed by the keys only an explanation has: `key`, `kill_kind`, `test_lane`, `killed_by`,
  `duration_ms`, `reused_from`, `control`, `reason`, `origin` (why an unproven mutant was
  not decided, `null` for any other status), `control_failure`, `ignore` and `triage`.

  Options: see `Juggernaut.View`.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.TestRef
  alias Juggernaut.View
  alias Juggernaut.View.Agent
  alias Juggernaut.View.JSON
  alias Juggernaut.View.Unfinished

  @label_width 11

  @doc "`mutant` of `run` in `format` (`:human` or `:agent`)."
  @spec render(:human | :agent, Run.t(), Mutant.t(), keyword() | View.options()) :: iodata()
  def render(:agent, run, mutant, opts), do: [JSON.encode!(document(run, mutant, opts)), ?\n]
  def render(:human, run, mutant, opts), do: human(run, mutant, View.options!(opts))

  @doc "The agent document (`kind: explain`)."
  @spec document(Run.t(), Mutant.t(), keyword() | View.options()) :: Jason.OrderedObject.t()
  def document(%Run{} = run, %Mutant{} = mutant, opts) do
    opts = View.options!(opts)
    result = View.result(run, mutant)
    %Jason.OrderedObject{values: base} = Agent.survivor(mutant, result, result.status, opts)

    extra = [
      {"key", mutant.key},
      {"kill_kind", result.kill_kind},
      {"test_lane", result.test_lane},
      {"killed_by", killed_by(result.killed_by)},
      {"duration_ms", result.duration_ms},
      {"reused_from", result.reused_from},
      {"control", result.control},
      {"reason", result.reason},
      {"origin", result.origin},
      {"control_failure", result.control_failure},
      {"ignore", ignore(mutant.ignore)},
      {"triage", run |> claims(mutant) |> Enum.map(&JSON.object(Enum.sort(&1)))}
    ]

    JSON.object(
      [{"format", 1}, {"kind", "explain"}, {"run_id", run.id}] ++
        Unfinished.fields(opts.unfinished_run) ++
        [{"mutant", JSON.object(base ++ extra)}]
    )
  end

  defp killed_by(nil), do: nil

  defp killed_by(%TestRef{} = test),
    do:
      JSON.object([
        {"id", test.id},
        {"name", Atom.to_string(test.name)},
        {"ms", test.duration_ms}
      ])

  defp ignore(nil), do: nil

  defp ignore(ignore) do
    JSON.object([
      {"prefix", ignore.prefix},
      {"scope", ignore.scope},
      {"filter", ignore.filter},
      {"reason", ignore.reason},
      {"line", ignore.line}
    ])
  end

  defp claims(%Run{summary: nil}, _mutant), do: []

  defp claims(%Run{summary: summary}, mutant),
    do: Enum.filter(summary.triage_claims, &(&1["id"] == mutant.id))

  defp human(run, mutant, opts) do
    result = View.result(run, mutant)
    {line, column} = mutant.location.start

    IO.ANSI.format(
      [
        :bright,
        mutant.id,
        :reset,
        "  ",
        status(result),
        if(mutant.core?, do: [:magenta, "  core", :reset], else: []),
        "  (run #{run.id})\n",
        row("where", "#{mutant.file}:#{line}:#{column} in #{Mutant.mfa(mutant)}"),
        row("operator", "#{View.family(mutant)} (#{mutant.category}, #{mutant.position})"),
        row("key", mutant.key),
        row("diff", ""),
        indent(String.split(mutant.diff, "\n", trim: true)),
        excerpt(View.excerpt(mutant, opts.sources), line, mutant.file),
        outcome(result),
        if(result.reason, do: row("reason", result.reason), else: []),
        if(result.origin, do: row("origin", Atom.to_string(result.origin)), else: []),
        row("selection", "#{result.selection}: #{View.selection_text(result.selection)}"),
        nearest_miss(result.nearest_miss),
        ignore_row(mutant.ignore),
        Enum.map(claims(run, mutant), &row("triage", claim(&1))),
        reused(result),
        control(result.control),
        row("verify", View.verify_command(mutant.id, nil))
      ],
      opts.ansi
    )
  end

  defp status(%Result{status: :killed, kill_kind: kind}),
    do: [:green, :bright, "KILLED (#{kind})", :reset]

  defp status(%Result{status: status}) when status in [:survived, :no_coverage],
    do: [:red, :bright, label(status), :reset]

  defp status(%Result{status: status}), do: [:yellow, :bright, label(status), :reset]

  defp label(status),
    do: status |> Atom.to_string() |> String.replace("_", " ") |> String.upcase()

  defp row(label, text), do: [String.pad_trailing(label, @label_width), text, ?\n]

  defp indent(lines), do: Enum.map(lines, &["    ", &1, ?\n])

  defp excerpt(nil, _line, file), do: row("source", "#{file} could not be read")

  defp excerpt(%{start_line: start, lines: lines}, line, file) do
    numbered =
      lines
      |> Enum.with_index(start)
      |> Enum.map(fn {text, n} ->
        mark = if n == line, do: ">", else: " "
        "  #{mark}#{String.pad_leading(Integer.to_string(n), 5)} | #{text}"
      end)

    [row("source", "#{file}:#{start} (as the file reads now)"), Enum.map(numbered, &[&1, ?\n])]
  end

  defp outcome(%Result{killed_by: %TestRef{} = test} = result) do
    [
      row("killed by", "#{test.id}  #{test.name}"),
      lane(result),
      row("duration", duration(result))
    ]
  end

  defp outcome(%Result{tests: []} = result),
    do: [row("tests ran", "none"), row("duration", duration(result))]

  defp outcome(%Result{tests: tests} = result) do
    passed = Enum.count(tests, &(&1.outcome == :passed))
    heading = "#{length(tests)}, #{passed} passed"
    lines = Enum.map(tests, &"#{&1.id}  #{&1.name}#{ms(&1.duration_ms)}")
    [row("tests ran", heading), indent(lines), row("duration", duration(result))]
  end

  # The test lane of a kill (`Juggernaut.TestLanes`).
  defp lane(%Result{test_lane: :integration}),
    do: row("lane", "integration only: every unit test passed with the mutant on")

  defp lane(%Result{test_lane: :unit}), do: row("lane", "unit")
  defp lane(_result), do: []

  defp ms(nil), do: ""
  defp ms(ms), do: "  " <> View.duration(ms)

  defp duration(%Result{reused_from: nil, duration_ms: ms}),
    do: View.duration(ms) <> " (measured)"

  defp duration(%Result{duration_ms: ms}),
    do: View.duration(ms) <> " (recorded by the run it was reused from)"

  defp nearest_miss(nil), do: []

  defp nearest_miss(%{test: test, site_hits: hits}),
    do:
      row(
        "nearest",
        "#{test} ran the mutated code #{View.count(hits, "time", "times")} and passed"
      )

  defp ignore_row(nil), do: []

  defp ignore_row(ignore) do
    filter = if ignore.filter == [], do: "", else: "[#{Enum.join(ignore.filter, ",")}]"

    row(
      "ignore",
      "#{ignore.prefix}#{filter} (#{ignore.scope}, line #{ignore.line}): #{ignore.reason}"
    )
  end

  defp claim(claim) do
    ack = if claim["acked"], do: "acknowledged", else: "not acknowledged"
    "equivalent claim#{if claim["core"], do: " on core", else: ""}, #{ack}"
  end

  defp reused(%Result{reused_from: nil, verified: true}),
    do: row("verified", "a cached kill, measured again by its job in this build: killed again")

  defp reused(%Result{reused_from: nil}), do: []

  defp reused(%Result{reused_from: run_id}), do: row("reused", "result cached from run #{run_id}")

  defp control(nil), do: []
  defp control(control), do: row("control", "#{control} (killing tests rerun without the mutant)")
end
