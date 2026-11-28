defmodule Juggernaut.View.Compare do
  @moduledoc """
  A comparison (`Juggernaut.Compare`) for people, agents and pull requests
  (`mix juggernaut.compare`, design notes §3): how the sides were paired, the blocking
  class first (killed in A, not killed in B, on core), every other status change, the
  counts, both score formulas, and the time each side took: measured wall and phase
  clocks, and the recorded per-mutant durations of the mutants both sides ran.

  Every status change and every unpaired mutant is listed. Only the per-mutant duration
  changes are limited, to the largest ten, and the output says so.

  Statuses are shown as recorded; a timeout kill that the configuration scores as
  survived is shown so (`timeouts: :survived`), and the output says how timeouts were
  scored.

  The JSON document is `{"format": 1, "kind": "compare", "timeouts", "a", "b", "pairing",
  "paired", "near", "blocking", "changes", "lane_changes", "only_a", "only_b", "doubtful",
  "phases", "durations"}`; `near` counts the pairs made at a nearby place
  (`Juggernaut.Compare`). Each side has `integration_only` (its kills only an integration
  test made) after `timeouts`, each entry `test_lane` after `kill_kind`, and
  `lane_changes` lists the pairs killed on both sides by a different test lane (`to`:
  B's lane), which the human and Markdown output show only when there are some.
  """

  alias Juggernaut.Compare
  alias Juggernaut.Result
  alias Juggernaut.View
  alias Juggernaut.View.JSON

  @stryker "Stryker: killed / (killed + survived + no coverage); Juggernaut's formula"
  @mutare "Mutare: killed / (killed + survived); no coverage left out"

  @doc "The comparison in `format` (`:human`, `:json` or `:markdown`)."
  @spec render(:human | :json | :markdown, Compare.t()) :: iodata()
  def render(:json, comparison), do: [JSON.encode!(document(comparison)), ?\n]
  def render(:human, comparison), do: human(comparison)
  def render(:markdown, comparison), do: markdown(comparison)

  defp document(c) do
    JSON.object([
      {"format", 1},
      {"kind", "compare"},
      {"timeouts", c.timeouts},
      {"a", side(c.a)},
      {"b", side(c.b)},
      {"pairing", c.pairing},
      {"paired", c.paired},
      {"near", c.near},
      {"blocking", c.blocking},
      {"changes", Enum.map(c.changes, &change_object/1)},
      {"lane_changes", Enum.map(c.lane_changes, &lane_change_object/1)},
      {"only_a", Enum.map(c.only_a, &entry_object/1)},
      {"only_b", Enum.map(c.only_b, &entry_object/1)},
      {"doubtful", c.doubtful},
      {"phases",
       Enum.map(
         c.phases,
         &JSON.object([{"name", &1.name}, {"a", &1.a}, {"b", &1.b}, {"delta", &1.delta}])
       )},
      {"durations", durations_object(c.durations)}
    ])
  end

  defp side(s) do
    JSON.object([
      {"kind", s.kind},
      {"label", s.label},
      {"mutants", s.mutants},
      {"counts", JSON.object(Enum.map(Result.statuses(), &{Atom.to_string(&1), s.counts[&1]}))},
      {"timeouts", s.timeouts},
      {"integration_only", s.integration_only},
      {"score", JSON.object([{"stryker", s.stryker}, {"mutare", s.mutare}])},
      {"wall_ms", s.wall_ms}
    ])
  end

  defp change_object(change) do
    JSON.object([
      {"blocking", change.blocking},
      {"core", change.core},
      {"a", entry_object(change.a)},
      {"b", entry_object(change.b)}
    ])
  end

  defp lane_change_object(change) do
    JSON.object([
      {"to", change.to},
      {"core", change.core},
      {"a", entry_object(change.a)},
      {"b", entry_object(change.b)}
    ])
  end

  defp entry_object(e) do
    JSON.object([
      {"id", e.id},
      {"file", e.file},
      {"line", e.line},
      {"column", e.column},
      {"operator", e.operator},
      {"variant", e.variant},
      {"replacement", e.replacement},
      {"status", e.status},
      {"scored", e.scored},
      {"kill_kind", e.kill_kind},
      {"test_lane", e.test_lane},
      {"duration_ms", e.duration_ms},
      {"in_doubt", e.doubt?}
    ])
  end

  defp durations_object(d) do
    JSON.object([
      {"basis",
       "recorded per-mutant durations of the pairs both sides ran, reused results excluded"},
      {"pairs", d.pairs},
      {"a_ms", d.a_ms},
      {"b_ms", d.b_ms},
      {"changed", d.changed},
      {"largest",
       Enum.map(
         d.largest,
         &JSON.object([
           {"a", &1.a.id},
           {"b", &1.b.id},
           {"a_ms", &1.a.duration_ms},
           {"b_ms", &1.b.duration_ms},
           {"delta", &1.delta}
         ])
       )}
    ])
  end

  defp human(c) do
    [
      "Compare A #{name(c.a)} with B #{name(c.b)}\n",
      "Paired #{View.count(c.paired, "mutant", "mutants")} #{pairing(c.pairing)}; only in A: #{length(c.only_a)}, only in B: #{length(c.only_b)}\n",
      near(c.near),
      timeouts(c.timeouts),
      doubtful(c.doubtful),
      section(
        "BLOCKING: killed in A, not killed in B, on core (#{c.blocking})",
        c.changes |> Enum.filter(& &1.blocking) |> Enum.map(&change_line/1),
        "none"
      ),
      section(
        "Other status changes (#{length(c.changes) - c.blocking})",
        c.changes |> Enum.reject(& &1.blocking) |> Enum.map(&change_line/1),
        "none"
      ),
      lane_section(c.lane_changes),
      section("Counts", View.columns(count_cells(c)), nil),
      section("Score", View.columns(score_cells(c)), nil),
      section("Time", View.columns(time_cells(c)) ++ per_mutant(c.durations), nil),
      section("Only in A (#{length(c.only_a)})", Enum.map(c.only_a, &entry_line/1), "none"),
      section("Only in B (#{length(c.only_b)})", Enum.map(c.only_b, &entry_line/1), "none")
    ]
  end

  defp name(%{kind: :run, label: label, mutants: n}), do: "run #{label} (#{n} mutants)"
  defp name(%{kind: :report, label: label, mutants: n}), do: "report #{label} (#{n} mutants)"

  defp pairing(:key), do: "by stable key"
  defp pairing(:location), do: "by file, location, operator family and replacement"

  defp near(0), do: []

  defp near(n) do
    "Of these, #{n} paired at a nearby place (the same line and family, or the one mutant " <>
      "of a family moved at most 3 lines), where the two tools place a mutant differently
"
  end

  defp timeouts(:killed), do: []

  defp timeouts(:survived),
    do: "Timeout kills are scored as survived (configuration: timeouts: :survived)\n"

  # A note line in markdown is its own paragraph.
  defp md_note([]), do: []
  defp md_note(line), do: [line, ?\n]

  defp doubtful(0), do: []

  defp doubtful(n),
    do:
      "#{View.count(n, "kill", "kills")} in A flagged in doubt (statusReason: its partition failed with no mutant active)\n"

  defp section(title, [], empty) when is_binary(empty), do: ["\n", title, "\n  ", empty, "\n"]
  defp section(title, rows, _empty), do: ["\n", title, "\n", Enum.map(rows, &["  ", &1, "\n"])]

  defp change_line(change) do
    core = if change.core, do: "  core", else: ""
    doubt = if change.a.doubt?, do: "  in doubt", else: ""

    "#{ids(change.a, change.b)}  #{change.a.file}:#{change.a.line}  #{status(change.a)} → #{status(change.b)}#{core}#{doubt}"
  end

  # Kills on both sides whose test lane changed (`Juggernaut.Compare`): shown only when
  # there are some, since a project without integration tests has none.
  defp lane_section([]), do: []

  defp lane_section(changes) do
    section(
      "Test lane changes: killed on both sides, by a different lane (#{length(changes)})",
      Enum.map(changes, &lane_line/1),
      nil
    )
  end

  defp lane_line(change) do
    core = if change.core, do: "  core", else: ""

    "#{ids(change.a, change.b)}  #{change.a.file}:#{change.a.line}  " <>
      "#{lane(change.a.test_lane)} → #{lane(change.b.test_lane)}#{core}"
  end

  defp lane(:unit), do: "killed by a unit test"
  defp lane(:integration), do: "killed only by integration tests"

  defp ids(%{id: same}, %{id: same}), do: same
  defp ids(a, b), do: "#{a.id} / #{b.id}"

  defp status(%{status: :killed, kill_kind: :timeout, scored: :survived}),
    do: "killed (timeout), scored as survived"

  defp status(%{status: :killed, kill_kind: kind}) when not is_nil(kind), do: "killed (#{kind})"
  defp status(%{status: status}), do: Atom.to_string(status)

  defp entry_line(e), do: "#{e.id}  #{e.file}:#{e.line}:#{e.column}  #{e.operator}  #{status(e)}"

  defp count_cells(c) do
    rows =
      for status <- Result.statuses(), c.a.counts[status] + c.b.counts[status] > 0 do
        [
          Atom.to_string(status),
          to_string(c.a.counts[status]),
          to_string(c.b.counts[status]),
          signed(c.b.counts[status] - c.a.counts[status])
        ]
      end

    [
      ["", "A", "B", "Δ"],
      [
        "mutants",
        to_string(c.a.mutants),
        to_string(c.b.mutants),
        signed(c.b.mutants - c.a.mutants)
      ]
      | rows ++ integration_cells(c.a.integration_only, c.b.integration_only)
    ]
  end

  # Of the kills, those only an integration test made; a row only when a side has some.
  defp integration_cells(0, 0), do: []

  defp integration_cells(a, b),
    do: [["killed only by integration", to_string(a), to_string(b), signed(b - a)]]

  defp score_cells(c) do
    [
      ["", "A", "B", "Δ", ""],
      [
        "stryker",
        View.percent(c.a.stryker),
        View.percent(c.b.stryker),
        points(c.a.stryker, c.b.stryker),
        @stryker
      ],
      [
        "mutare",
        View.percent(c.a.mutare),
        View.percent(c.b.mutare),
        points(c.a.mutare, c.b.mutare),
        @mutare
      ]
    ]
  end

  defp points(a, b) when is_number(a) and is_number(b) do
    text = :erlang.float_to_binary(Float.round((b - a) / 1, 1), decimals: 1)
    if b > a, do: "+" <> text, else: text
  end

  defp points(_a, _b), do: "-"

  defp signed(0), do: "0"
  defp signed(n) when n > 0, do: "+#{n}"
  defp signed(n), do: "#{n}"

  defp time_cells(c) do
    wall_delta = c.a.wall_ms && c.b.wall_ms && c.b.wall_ms - c.a.wall_ms
    wall = ["wall", maybe(c.a.wall_ms), maybe(c.b.wall_ms), delta(wall_delta)]
    phases = Enum.map(c.phases, fn p -> [p.name, maybe(p.a), maybe(p.b), delta(p.delta)] end)
    [["measured", "A", "B", "Δ"], wall | phases]
  end

  defp per_mutant(d) do
    [
      "per-mutant time recorded for the #{View.count(d.pairs, "pair", "pairs")} both sides ran " <>
        "(reused excluded): #{View.duration(d.a_ms)} → #{View.duration(d.b_ms)} " <>
        "(#{delta(d.b_ms - d.a_ms)})"
      | largest(d)
    ]
  end

  defp largest(%{largest: []}), do: []

  defp largest(%{largest: largest} = d) do
    [largest_title(d) | Enum.map(largest, &"  #{ids(&1.a, &1.b)}  #{duration_change(&1)}")]
  end

  defp largest_title(%{largest: largest, changed: changed}),
    do: "largest changes (#{length(largest)} of #{changed} that changed):"

  defp duration_change(pair),
    do:
      "#{View.duration(pair.a.duration_ms)} → #{View.duration(pair.b.duration_ms)} (#{delta(pair.delta)})"

  defp maybe(nil), do: "-"
  defp maybe(ms), do: View.duration(ms)

  defp delta(nil), do: "-"
  defp delta(0), do: "0 ms"
  defp delta(ms) when ms < 0, do: "-" <> View.duration(-ms)
  defp delta(ms), do: "+" <> View.duration(ms)

  defp markdown(c) do
    blocking = Enum.filter(c.changes, & &1.blocking)
    other = Enum.reject(c.changes, & &1.blocking)

    [
      "## Juggernaut comparison\n\n",
      "A: #{name(c.a)} · B: #{name(c.b)} · paired #{c.paired} #{pairing(c.pairing)}; only in A: #{length(c.only_a)}, only in B: #{length(c.only_b)}\n\n",
      md_note(near(c.near)),
      md_note(timeouts(c.timeouts)),
      md_note(doubtful(c.doubtful)),
      md_changes("Blocking: killed in A, not killed in B, on core", blocking),
      md_changes("Other status changes", other),
      md_lanes(c.lane_changes),
      "### Counts\n\n",
      md_table(count_cells(c)),
      "\n### Score\n\n",
      md_table(score_cells(c)),
      "\n### Time\n\n",
      md_table(time_cells(c)),
      "\n",
      c.durations |> per_mutant() |> hd(),
      ".\n",
      md_largest(c.durations),
      md_unpaired("Only in A", c.only_a),
      md_unpaired("Only in B", c.only_b)
    ]
  end

  defp md_lanes([]), do: []

  defp md_lanes(changes) do
    rows =
      Enum.map(
        changes,
        &"| `#{ids(&1.a, &1.b)}` | `#{&1.a.file}:#{&1.a.line}` | #{lane(&1.a.test_lane)} | #{lane(&1.b.test_lane)} |\n"
      )

    [
      "### Test lane changes: killed on both sides, by a different lane (#{length(changes)})\n\n",
      "| Mutant | Where | A | B |\n| --- | --- | --- | --- |\n",
      rows,
      ?\n
    ]
  end

  defp md_largest(%{largest: []}), do: []

  defp md_largest(%{largest: largest} = d) do
    [
      ?\n,
      String.capitalize(largest_title(d)),
      "\n\n",
      Enum.map(largest, &"- `#{ids(&1.a, &1.b)}` #{duration_change(&1)}\n")
    ]
  end

  defp md_unpaired(title, []), do: "\n### #{title} (0)\n\nNone.\n"

  defp md_unpaired(title, entries) do
    rows =
      Enum.map(
        entries,
        &"| `#{&1.id}` | `#{&1.file}:#{&1.line}:#{&1.column}` | #{String.replace(to_string(&1.operator), "|", "\\|")} | #{status(&1)} |\n"
      )

    [
      "\n### #{title} (#{length(entries)})\n\n",
      "| Mutant | Where | Operator | Status |\n| --- | --- | --- | --- |\n",
      rows
    ]
  end

  defp md_changes(title, []), do: "### #{title} (0)\n\nNone.\n\n"

  defp md_changes(title, changes) do
    rows =
      Enum.map(
        changes,
        &"| `#{ids(&1.a, &1.b)}` | `#{&1.a.file}:#{&1.a.line}` | #{status(&1.a)} | #{status(&1.b)} |\n"
      )

    [
      "### #{title} (#{length(changes)})\n\n",
      "| Mutant | Where | A | B |\n| --- | --- | --- | --- |\n",
      rows,
      ?\n
    ]
  end

  defp md_table([header | rows]) do
    line = fn cells ->
      ["| ", Enum.map_join(cells, " | ", &String.replace(&1, "|", "\\|")), " |\n"]
    end

    [line.(header), "|", String.duplicate(" --- |", length(header)), "\n", Enum.map(rows, line)]
  end
end
