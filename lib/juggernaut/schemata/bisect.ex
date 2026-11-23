defmodule Juggernaut.Schemata.Bisect do
  @moduledoc """
  Poison isolation's fallback (`DESIGN.md` §10.4): when the span map cannot pin a
  file's errors on mutants within its rounds, the file's mutants are compiled in
  groups until each poisoned one is found, so the mutants that compile stay switched.

  The file is first compiled with no mutant (an error there is outside the mutants:
  the file is compiled as written). Then each group is compiled with the mutants
  already proven: a group that compiles is proven; a failing group with inline
  mutants has them moved into lifted copies and is compiled again (a place inside a
  macro's argument that cannot take a `case` is the usual cause); a failing group of
  lifted mutants is split in two; a failing single lifted mutant is a compile error.
  After `max` compiles the mutants not yet proven are compile errors with that reason,
  and the proven ones stay.
  """

  alias Juggernaut.Schemata.Unit

  @type state :: %{
          proven: [Unit.entry()],
          queue: [[Unit.entry()]],
          order: %{String.t() => non_neg_integer()},
          compiles: non_neg_integer(),
          max: pos_integer()
        }

  @doc """
  Starts bisecting `unit`, whose live mutants failed to compile with `error` (described),
  for at most `max` compiles. The failure of all of them counts as the first group's.
  """
  @spec start(Unit.t(), String.t(), pos_integer()) :: Unit.t()
  def start(%Unit{live: live} = unit, error, max) do
    order = live |> Enum.with_index() |> Map.new(fn {entry, i} -> {entry.mutant.key, i} end)
    {unit, groups} = failed(unit, live, "compile error: " <> error)
    state = %{proven: [], queue: [[] | groups], order: order, compiles: 0, max: max}
    activate(%{unit | bisect: state})
  end

  @doc "Whether `unit` is being bisected."
  @spec active?(Unit.t()) :: boolean()
  def active?(%Unit{bisect: state}), do: state != nil

  @doc """
  One step after a compile: `error` is `nil` when the unit's file compiled, else the
  description of its first error.
  """
  @spec step(Unit.t(), String.t() | nil) :: Unit.t()
  def step(%Unit{bisect: %{queue: [group | rest]} = state} = unit, nil),
    do: advance(unit, %{state | proven: state.proven ++ group, queue: rest}, nil)

  def step(%Unit{bisect: %{queue: [[] | rest]} = state} = unit, error) do
    unit = %{unit | live: state.proven ++ List.flatten(rest), bisect: nil}
    Unit.verbatim(unit, "compile error outside its mutants: " <> error)
  end

  def step(%Unit{bisect: %{queue: [group | rest]} = state} = unit, error) do
    {unit, groups} = failed(unit, group, "compile error: " <> error)
    advance(unit, %{unit.bisect | queue: groups ++ rest, proven: state.proven}, error)
  end

  # A failed group: lift its inline mutants and try it again; else split it; a single
  # lifted mutant is taken out.
  defp failed(unit, group, reason) do
    keys = Enum.map(group, & &1.mutant.key)

    case Enum.filter(group, &(&1.kind == :inline)) do
      [_ | _] = inline ->
        unit = Unit.lift_or_exclude(unit, Enum.map(inline, & &1.mutant.key), reason)
        {unit, non_empty([current(unit, keys)])}

      [] when length(group) == 1 ->
        {Unit.lift_or_exclude(unit, keys, reason), []}

      [] ->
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

  defp advance(unit, %{queue: []} = state, _error),
    do: %{unit | live: sorted(state.proven, state), bisect: nil, rendered: nil}

  defp advance(unit, %{compiles: compiles, max: max} = state, error) when compiles + 1 >= max do
    parked = List.flatten(state.queue)
    unit = %{unit | live: sorted(state.proven ++ parked, state), bisect: nil}
    last = if error, do: ": " <> error, else: ""

    Unit.exclude(
      unit,
      Enum.map(parked, & &1.mutant.key),
      "poison isolation stopped after #{max} compiles of the file's mutants#{last}"
    )
  end

  defp advance(unit, state, _error),
    do: activate(%{unit | bisect: %{state | compiles: state.compiles + 1}})

  # The proven mutants and the next group are live; the rest wait.
  defp activate(%Unit{bisect: %{queue: [group | _rest]} = state} = unit),
    do: %{unit | live: sorted(state.proven ++ group, state), rendered: nil}

  defp sorted(entries, state), do: Enum.sort_by(entries, &Map.fetch!(state.order, &1.mutant.key))
end
