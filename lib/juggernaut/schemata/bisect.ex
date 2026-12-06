defmodule Juggernaut.Schemata.Bisect do
  @moduledoc """
  Poison isolation's fallback (design notes §10.4): when the span map cannot pin a
  file's errors on mutants within its rounds, the file's mutants are compiled in
  groups until each poisoned one is found, so the mutants that compile stay switched.

  The file is first compiled with no mutant (an error there is outside the mutants:
  the file is compiled as written). Then each group is compiled with the mutants
  already proven: a group that compiles is proven; a failing group of several functions
  is split in two between functions, so each function's mutants are tried apart from the
  others'; a failing group of one function with inline mutants has them moved into
  lifted copies and is compiled again (a place inside a macro's argument that cannot
  take a `case` is the usual cause); a failing group of lifted mutants is split in two;
  a failing single lifted mutant is a compile error.

  The budget is each function's, as Stryker.NET's Safe Mode scope is the method: a
  function takes part in at most `max` compiles, after which its mutants not yet proven
  are `unproven` with that reason (the budget ran out before they were proven to
  compile or not). A query whose grammar is mutated so cannot spend the compiles of
  the other functions in its file, whose mutants are still proven. The compiles are
  counted across bisections (`Unit.bisected`): a file whose proven mutants fail again
  later is bisected again with the compiles each function has left, and a file whose
  functions have none left is compiled as written, its mutants `unproven`.

  The file has a cap too, `file` compiles of its bisections in all (`Unit.bisect_compiles`),
  so a file of many such functions cannot take the build hostage: past it, the mutants
  not yet proven are `unproven` with the file's reason, never dropped, and a file with
  none left is compiled as written.
  """

  alias Juggernaut.Schemata.Unit

  @typedoc "The compile budgets: each function's, and the file's cap over all of them."
  @type budget :: %{function: pos_integer(), file: pos_integer()}

  @type state :: %{
          proven: [Unit.entry()],
          queue: [[Unit.entry()]],
          order: %{String.t() => non_neg_integer()},
          max: budget()
        }

  @doc """
  Starts bisecting `unit`, whose live mutants failed to compile with `error` (described),
  for at most `max.function` compiles of each function and `max.file` of the file,
  counting those earlier bisections of it spent. The failure of all of them counts as the
  first group's. A function with no compiles left has its mutants `unproven` at once; a
  file with none left, or whose functions have none, is compiled as written.
  """
  @spec start(Unit.t(), String.t(), budget()) :: Unit.t()
  def start(%Unit{live: live} = unit, error, max) do
    {done, left} = Enum.split_with(live, &out?(unit, &1, max))
    unit = stop(unit, done, max, error)

    case left do
      [] ->
        %{unit | verbatim?: true}

      _left ->
        order = left |> Enum.with_index() |> Map.new(fn {entry, i} -> {entry.mutant.key, i} end)
        {unit, groups} = failed(unit, left, "compile error: " <> error)
        activate(%{unit | bisect: %{proven: [], queue: [[] | groups], order: order, max: max}})
    end
  end

  # Whether `entry` may take part in no more compiles: its function's budget or the
  # file's cap is spent.
  defp out?(unit, entry, max),
    do: spent(unit, entry) >= max.function or unit.bisect_compiles >= max.file

  # Takes out `entries` as unproven, each with its reason: its function's budget when
  # that is spent, else the file's cap.
  defp stop(unit, entries, max, error) do
    entries
    |> Enum.group_by(&stopped(unit, &1, max, error), & &1.mutant.key)
    |> Enum.reduce(unit, fn {reason, keys}, unit ->
      Unit.exclude(unit, keys, reason, :unproven)
    end)
  end

  defp stopped(unit, entry, max, error) do
    budget =
      if spent(unit, entry) >= max.function do
        {module, name, arity} = function(entry)

        "poison isolation stopped after #{max.function} compiles of the function's mutants " <>
          "(#{inspect(module)}.#{name}/#{arity}'s bisect budget)"
      else
        "poison isolation stopped after #{max.file} compiles of the file's mutants " <>
          "(#{unit.file}'s bisect_file budget)"
      end

    if error, do: budget <> ": " <> error, else: budget
  end

  defp function(%{mutant: %{module: module, function: {name, arity}}}), do: {module, name, arity}

  # juggernaut:ignore[integer:pred] a function not yet compiled has spent nothing: -1 and 0 are
  # both below every budget, which is a positive integer
  defp spent(unit, entry), do: Map.get(unit.bisected, function(entry), 0)

  @doc "Whether `unit` is being bisected."
  @spec active?(Unit.t()) :: boolean()
  def active?(%Unit{bisect: state}), do: state != nil

  @doc """
  One step after a compile: `error` is `nil` when the compile passed (the current group
  is proven), else the description of the error the group is failed with.
  """
  @spec step(Unit.t(), String.t() | nil) :: Unit.t()
  def step(%Unit{bisect: %{queue: [group | rest]} = state} = unit, nil) do
    # juggernaut:ignore[operand_swap] order only: the proven mutants are sorted when made live
    proven = state.proven ++ group
    unit |> charge(group) |> advance(%{state | proven: proven, queue: rest}, nil)
  end

  def step(%Unit{bisect: %{queue: [[] | rest]} = state} = unit, error) do
    unit = %{unit | live: state.proven ++ List.flatten(rest), bisect: nil}
    Unit.verbatim(unit, "compile error outside its mutants: " <> error, :unproven)
  end

  def step(%Unit{bisect: %{queue: [group | rest]} = state} = unit, error) do
    {unit, groups} = unit |> charge(group) |> failed(group, "compile error: " <> error)
    advance(unit, %{unit.bisect | queue: groups ++ rest, proven: state.proven}, error)
  end

  # The compile of `group` counts once for each function in it, and once for the file.
  defp charge(unit, group) do
    bisected =
      group
      |> Enum.map(&function/1)
      |> Enum.uniq()
      |> Enum.reduce(unit.bisected, fn function, acc ->
        Map.update(acc, function, 1, &(&1 + 1))
      end)

    %{unit | bisected: bisected, bisect_compiles: unit.bisect_compiles + 1}
  end

  # A failed group: split it between its functions when it has several; else lift its
  # inline mutants and try it again; else split it; a single lifted mutant is taken out.
  defp failed(unit, group, reason) do
    keys = Enum.map(group, & &1.mutant.key)

    case {group |> Enum.map(&function/1) |> Enum.uniq(),
          Enum.filter(group, &(&1.kind == :inline))} do
      {[_, _ | _] = functions, _inline} ->
        {first, _second} = Enum.split(functions, div(length(functions), 2))
        {ones, others} = Enum.split_with(group, &(function(&1) in first))
        {unit, [ones, others]}

      {_one, [_ | _] = inline} ->
        unit = Unit.lift_or_exclude(unit, Enum.map(inline, & &1.mutant.key), reason)
        {unit, non_empty([current(unit, keys)])}

      {_one, []} when length(group) == 1 ->
        {Unit.lift_or_exclude(unit, keys, reason), []}

      {_one, []} ->
        {first, second} = Enum.split(group, div(length(group), 2))
        {unit, [first, second]}
    end
  end

  # The live entries (as moved by a lift) of `keys`.
  defp current(unit, keys) do
    wanted = MapSet.new(keys)
    Enum.filter(unit.live, &MapSet.member?(wanted, &1.mutant.key))
  end

  defp non_empty(groups), do: Enum.reject(groups, &(&1 == []))

  # The mutants of functions with no compiles left, or of a file past its cap, wait no
  # more: they are unproven.
  defp advance(unit, state, error) do
    out? = &out?(unit, &1, state.max)
    done = for group <- state.queue, entry <- group, out?.(entry), do: entry
    queue = for group <- state.queue, kept = Enum.reject(group, out?), kept != [], do: kept

    # juggernaut:ignore[operand_swap] order only: Unit.exclude/4 takes the done ones out of
    # the live ones, which are sorted again below
    unit = %{unit | live: state.proven ++ done, bisect: %{state | queue: queue}}
    unit = stop(unit, done, state.max, error)

    case queue do
      [] -> %{unit | live: sorted(state.proven, state), bisect: nil, rendered: nil}
      _queue -> activate(unit)
    end
  end

  # The proven mutants and the next group are live; the rest wait.
  defp activate(%Unit{bisect: %{queue: [group | _rest]} = state} = unit),
    do: %{unit | live: sorted(state.proven ++ group, state), rendered: nil}

  defp sorted(entries, state), do: Enum.sort_by(entries, &Map.fetch!(state.order, &1.mutant.key))
end
