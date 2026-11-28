defmodule Juggernaut.Compare do
  @moduledoc """
  Compares two sides mutant by mutant (`mix juggernaut.compare`, design notes §3): two
  recorded runs, or an imported report (`Juggernaut.Import.MTE`, the baseline A) and a run
  (B).

  Pairing: two runs pair by canonical mutant key. A report's ids are run-local, so a
  report pairs by location: first by file, start, end, operator family and replacement
  (whitespace ignored, and the tool's own name, `mutare` or `juggernaut`, read as one),
  then, for what is left, by file, start, end and family where exactly one mutant on each
  side remains. Then, where the tools place a mutant differently (B7), the near passes:
  the same family on the same line, as many on each side, paired in column order (a
  convention column one apart, pattern_wildcard at the clause start or at each
  variable); then the one mutant of a family left in a file on each side, at most three
  lines apart (a pipe's call_removal). `near` counts these. The rest is listed as
  unpaired on each side.

  Statuses are compared as scored: with `timeouts: :survived` (the configuration's
  `timeouts`, design notes §16) a timeout kill, on either side and from a run or a report,
  is scored as survived; with `:killed` (the default) it is a kill. Each entry keeps its
  recorded status and kill kind and gains a `scored` status.

  A status change is a pair whose scored statuses differ. The blocking class is a pair
  scored killed in A and not killed in B, whatever B's status (survived, a timeout scored
  as survived, not covered, pending, ignored, equivalent, a compile or harness error), on
  core code (core on either side): the baseline caught it, the new side did not, and a
  side that never ran the mutant has not caught it. It is listed first.

  Scores, from the scored statuses, are given under both formulas: Stryker's (killed /
  (killed + survived + no coverage), which Juggernaut uses) and Mutare's (no coverage left
  out). Times: the wall and phase clocks each run measured, and the per-mutant durations
  of the pairs both sides ran (not reused), as recorded.

  Test lanes (E1): each entry keeps its kill's `test_lane` (`nil` for an imported report
  but one Juggernaut exported, whose `juggernaut.test_lane` is read). Each side counts its
  kills, as scored, that only an integration test made (`integration_only`), and
  `lane_changes` lists the pairs killed on both sides whose lanes differ, both known: a
  mutant a unit test killed in A and only an integration test in B (`to: :integration`)
  is a unit test that no longer catches it, though the gate still counts it killed.
  """

  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.View

  @typedoc "One mutant on one side. `compare/3` adds `scored`, its status as scored."
  @type entry :: %{
          id: String.t(),
          key: String.t() | nil,
          file: String.t(),
          line: pos_integer(),
          column: pos_integer(),
          end: {pos_integer(), pos_integer()},
          operator: String.t(),
          variant: String.t() | nil,
          replacement: String.t(),
          status: Result.status(),
          kill_kind: Result.kill_kind() | nil,
          test_lane: Result.test_lane() | nil,
          duration_ms: non_neg_integer(),
          reused?: boolean(),
          core?: boolean(),
          doubt?: boolean()
        }

  @typedoc "One side: a run or an imported report."
  @type side :: %{
          kind: :run | :report,
          label: String.t(),
          entries: [entry()],
          phases: [{String.t(), non_neg_integer()}],
          wall_ms: non_neg_integer() | nil
        }

  @type t :: map()

  @top 10
  @moved_lines 3
  @ran [:killed, :survived]

  @doc "The comparison side of a run."
  @spec side(Run.t()) :: side()
  def side(%Run{} = run) do
    %{
      kind: :run,
      label: run.id,
      entries: Enum.map(run.mutants, &entry(&1, View.result(run, &1))),
      phases: View.phases(run),
      wall_ms: run.summary && run.summary.wall_ms
    }
  end

  defp entry(mutant, result) do
    {line, column} = mutant.location.start

    %{
      id: mutant.id,
      key: mutant.key,
      file: mutant.file,
      line: line,
      column: column,
      end: mutant.location.end,
      operator: Atom.to_string(mutant.operator),
      variant: mutant.variant,
      replacement: mutant.replacement,
      status: result.status,
      kill_kind: result.kill_kind,
      test_lane: result.test_lane,
      duration_ms: result.duration_ms,
      reused?: not is_nil(result.reused_from),
      core?: mutant.core?,
      doubt?: false
    }
  end

  @doc """
  Compares side `a` (the baseline) with side `b`. `opts`: `timeouts` (`:killed`, the
  default, or `:survived`), how timeout kills are scored on both sides.
  """
  @spec compare(side(), side(), timeouts: :killed | :survived) :: t()
  def compare(a, b, opts \\ []) do
    timeouts = Keyword.get(opts, :timeouts, :killed)
    a = scored(a, timeouts)
    b = scored(b, timeouts)
    pairing = if a.kind == :run and b.kind == :run, do: :key, else: :location
    {pairs, near, only_a, only_b} = pair(pairing, a.entries, b.entries)
    changes = pairs |> Enum.filter(fn {x, y} -> x.scored != y.scored end) |> Enum.map(&change/1)

    %{
      a: summary(a),
      b: summary(b),
      timeouts: timeouts,
      pairing: pairing,
      paired: length(pairs),
      near: near,
      changes: Enum.sort_by(changes, &{not &1.blocking, &1.a.file, &1.a.line, &1.a.id}),
      blocking: Enum.count(changes, & &1.blocking),
      lane_changes: lane_changes(pairs),
      only_a: only_a,
      only_b: only_b,
      doubtful: Enum.count(pairs, fn {x, _} -> x.doubt? end),
      phases: phases(a.phases, b.phases),
      durations: durations(pairs)
    }
  end

  defp scored(side, timeouts),
    do: %{
      side
      | entries: Enum.map(side.entries, &Map.put(&1, :scored, scored_status(&1, timeouts)))
    }

  defp scored_status(%{status: :killed, kill_kind: :timeout}, :survived), do: :survived
  defp scored_status(%{status: status}, _timeouts), do: status

  defp pair(:key, as, bs) do
    by_key = Map.new(bs, &{&1.key, &1})

    {pairs, only_a} =
      Enum.reduce(as, {[], []}, fn x, {pairs, only} ->
        case Map.fetch(by_key, x.key) do
          {:ok, y} -> {[{x, y} | pairs], only}
          :error -> {pairs, [x | only]}
        end
      end)

    paired = MapSet.new(pairs, fn {_x, y} -> y.key end)

    {Enum.reverse(pairs), 0, Enum.reverse(only_a),
     Enum.reject(bs, &MapSet.member?(paired, &1.key))}
  end

  defp pair(:location, as, bs) do
    {exact, as, bs} = match(as, bs, &{place(&1), normalise(&1.replacement)}, false)
    {loose, as, bs} = match(as, bs, &place/1, true)
    {line, as, bs} = same_line(as, bs)
    {moved, as, bs} = moved(as, bs)
    near = line ++ moved
    {exact ++ loose ++ near, length(near), as, bs}
  end

  # Near pairs (B7: Mutare 0.5.1 and Juggernaut place some mutants differently): the same
  # family on the same line, as many on each side, at distinct columns on at least one
  # side, paired in column order (a side whose mutants share a column keeps its own
  # order): a convention mutant one column apart; pattern_wildcard at the clause start
  # on one side and at each variable on the other. Mutants that share a column on both
  # sides cannot be told apart and stay unpaired.
  defp same_line(as, bs) do
    groups_b = Enum.group_by(bs, &line_key/1)

    pairs =
      for {key, xs} <- Enum.group_by(as, &line_key/1),
          ys = Map.get(groups_b, key, []),
          length(xs) == length(ys),
          xs = Enum.sort_by(xs, & &1.column),
          ys = Enum.sort_by(ys, & &1.column),
          distinct_columns?(xs) or distinct_columns?(ys),
          pair <- Enum.zip(xs, ys),
          do: pair

    take(pairs, as, bs)
  end

  defp line_key(entry), do: {entry.file, entry.line, entry.operator}

  defp distinct_columns?(entries),
    do: entries |> Enum.map(& &1.column) |> Enum.uniq() |> length() == length(entries)

  # The one mutant of a family left in a file on each side, at most `@moved_lines`
  # lines apart (a pipe's call_removal on the pipe's first line or on the call's own).
  defp moved(as, bs) do
    groups_b = Enum.group_by(bs, &{&1.file, &1.operator})

    pairs =
      for {key, [x]} <- Enum.group_by(as, &{&1.file, &1.operator}),
          [y] <- [Map.get(groups_b, key, [])],
          abs(x.line - y.line) <= @moved_lines,
          do: {x, y}

    take(pairs, as, bs)
  end

  defp take(pairs, as, bs) do
    {xs, ys} = Enum.unzip(pairs)
    {Enum.sort_by(pairs, fn {x, _} -> {x.file, x.line, x.column, x.id} end), as -- xs, bs -- ys}
  end

  defp place(entry), do: {entry.file, entry.line, entry.column, entry.end, entry.operator}

  # Whitespace aside, and each tool's own name (the sentinel it writes into a mutated atom
  # or string) read as one.
  defp normalise(text),
    do: text |> String.replace(~r/\s+/, "") |> String.replace("mutare", "juggernaut")

  # Pairs entries with equal `key_fun` values in order; with `unique?`, only keys held by
  # exactly one entry on each side.
  defp match(as, bs, key_fun, unique?) do
    groups_a = Enum.group_by(as, key_fun)
    groups_b = Enum.group_by(bs, key_fun)

    pairs =
      for {key, xs} <- groups_a,
          ys = Map.get(groups_b, key, []),
          not unique? or (length(xs) == 1 and length(ys) == 1),
          pair <- Enum.zip(xs, ys),
          do: pair

    {xs, ys} = Enum.unzip(pairs)
    pairs = Enum.sort_by(pairs, fn {x, _} -> {x.file, x.line, x.column, x.id} end)
    {pairs, as -- xs, bs -- ys}
  end

  defp change({x, y}) do
    blocking =
      x.scored == :killed and y.scored != :killed and (x.core? or y.core?)

    %{a: x, b: y, blocking: blocking, core: x.core? or y.core?}
  end

  # Pairs killed (as scored) on both sides whose known test lanes differ: `to` is B's lane.
  defp lane_changes(pairs) do
    for {x, y} <- pairs,
        x.scored == :killed and y.scored == :killed,
        x.test_lane != nil and y.test_lane != nil and x.test_lane != y.test_lane,
        do: %{a: x, b: y, to: y.test_lane, core: x.core? or y.core?}
  end

  defp integration_only(entries),
    do: Enum.count(entries, &(&1.scored == :killed and &1.test_lane == :integration))

  defp summary(side) do
    counts = Enum.frequencies_by(side.entries, & &1.status)
    scored = Enum.frequencies_by(side.entries, & &1.scored)
    killed = Map.get(scored, :killed, 0)
    survived = Map.get(scored, :survived, 0)
    no_coverage = Map.get(scored, :no_coverage, 0)

    %{
      kind: side.kind,
      label: side.label,
      mutants: length(side.entries),
      counts: Map.new(Result.statuses(), &{&1, Map.get(counts, &1, 0)}),
      timeouts: Enum.count(side.entries, &(&1.kill_kind == :timeout)),
      integration_only: integration_only(side.entries),
      stryker: score(killed, killed + survived + no_coverage),
      mutare: score(killed, killed + survived),
      wall_ms: side.wall_ms
    }
  end

  defp score(_killed, 0), do: nil
  defp score(killed, total), do: Float.round(killed * 100 / total, 1)

  defp phases(a, b) do
    names = Enum.uniq(Enum.map(a, &elem(&1, 0)) ++ Enum.map(b, &elem(&1, 0)))

    Enum.map(names, fn name ->
      x = List.keyfind(a, name, 0) |> ms()
      y = List.keyfind(b, name, 0) |> ms()
      %{name: name, a: x, b: y, delta: x && y && y - x}
    end)
  end

  defp ms(nil), do: nil
  defp ms({_name, ms}), do: ms

  defp durations(pairs) do
    ran =
      Enum.filter(pairs, fn {x, y} ->
        x.status in @ran and y.status in @ran and not x.reused? and not y.reused?
      end)

    deltas =
      ran
      |> Enum.map(fn {x, y} -> %{a: x, b: y, delta: y.duration_ms - x.duration_ms} end)
      |> Enum.reject(&(&1.delta == 0))
      |> Enum.sort_by(&{-abs(&1.delta), &1.a.id})

    %{
      pairs: length(ran),
      a_ms: ran |> Enum.map(fn {x, _} -> x.duration_ms end) |> Enum.sum(),
      b_ms: ran |> Enum.map(fn {_, y} -> y.duration_ms end) |> Enum.sum(),
      changed: length(deltas),
      largest: Enum.take(deltas, @top)
    }
  end
end
