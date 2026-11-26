defmodule Juggernaut.Operators.ModeSwap do
  @moduledoc """
  Swaps a mode or unit atom argument of a standard-library call for its neighbours in
  an ordered set (Mutare `mode_swap`, a reduced set): time units (`:second`,
  `:millisecond`, `:microsecond`, `:nanosecond`) in `System` clocks and conversions,
  `DateTime`/`NaiveDateTime`/`Time` `add`, `diff`, `truncate`, `to_unix`, `from_unix`
  and `utc_now`, and `:asc`↔`:desc` in `Enum.sort/2` and `Enum.sort_by/3`. At most two
  replacements per argument (the neighbours).

  Not made (Mutare makes them): `String` case and normalisation modes, ISO 8601
  formats, `URI` encodings, `Base` and `Regex` options, shift keys, week starts.
  """

  use Juggernaut.Operator, name: :mode_swap

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls

  @units [:second, :millisecond, :microsecond, :nanosecond]
  @orders [:asc, :desc]

  # {module, fun, arity} => [{argument index, ordered set}]
  @positions %{
    {System, :monotonic_time, 1} => [{0, @units}],
    {System, :system_time, 1} => [{0, @units}],
    {System, :os_time, 1} => [{0, @units}],
    {System, :convert_time_unit, 3} => [{1, @units}, {2, @units}],
    {DateTime, :add, 3} => [{2, @units}],
    {NaiveDateTime, :add, 3} => [{2, @units}],
    {Time, :add, 3} => [{2, @units}],
    {DateTime, :diff, 3} => [{2, @units}],
    {NaiveDateTime, :diff, 3} => [{2, @units}],
    {Time, :diff, 3} => [{2, @units}],
    {DateTime, :truncate, 2} => [{1, @units}],
    {NaiveDateTime, :truncate, 2} => [{1, @units}],
    {Time, :truncate, 2} => [{1, @units}],
    {DateTime, :to_unix, 2} => [{1, @units}],
    {DateTime, :from_unix, 2} => [{1, @units}],
    {DateTime, :utc_now, 1} => [{0, @units}],
    {Enum, :sort, 2} => [{1, @orders}],
    {Enum, :sort_by, 3} => [{2, @orders}]
  }

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    with {:ok, call} <- Calls.resolve(node, ctx),
         {:ok, positions} <- Map.fetch(@positions, {call.module, call.fun, call.arity}) do
      for {index, set} <- positions,
          new <- neighbours(Enum.at(call.args, index), set),
          do: {nil, Calls.rebuild(call, call.fun, List.replace_at(call.args, index, new))}
    else
      _other -> []
    end
  end

  defp neighbours(arg, set) do
    with {:ok, atom} <- AST.literal_value(arg),
         index when is_integer(index) <- Enum.find_index(set, &(&1 == atom)) do
      [index - 1, index + 1]
      |> Enum.filter(&(&1 >= 0 and &1 < length(set)))
      |> Enum.map(&AST.literal(Enum.at(set, &1)))
    else
      _other -> []
    end
  end
end
