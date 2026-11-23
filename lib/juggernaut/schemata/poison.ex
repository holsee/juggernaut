defmodule Juggernaut.Schemata.Poison do
  @moduledoc """
  Poison isolation (`DESIGN.md` §10.4): after a failed sandbox compile, finds the
  mutants that broke it and takes them out, so one bad mutant never blocks the run.

  Only error diagnostics are read. Each error in a metamutant file is mapped through the
  file's span map (`Juggernaut.Schemata.Text.blame/2`) to the switches whose code is at
  that position; those mutants become compile errors, and the file is rendered again
  without them. A file gets at most `rounds` such rounds; after that, or when an error
  maps to no mutant, the file is compiled as written and every mutant left in it is a
  compile error naming the diagnostic. Errors in files without mutants are ignored while
  a metamutant file still has errors (a broken module also fails the modules that need
  it); when nothing can be taken out, the compile failed outside the mutants, which is an
  infrastructure error (exit 3).
  """

  alias Juggernaut.Error
  alias Juggernaut.Schemata.Compile
  alias Juggernaut.Schemata.Text
  alias Juggernaut.Schemata.Unit

  @doc """
  The units after one round of isolation for `errors` (`Compile` diagnostics of severity
  `:error`), or an infrastructure error when no unit can change.
  """
  @spec isolate([Unit.t()], [Compile.diagnostic()], pos_integer()) ::
          {:ok, [Unit.t()]} | {:error, Error.t()}
  def isolate(units, errors, rounds) do
    by_file = Enum.group_by(errors, & &1.file)

    {units, changed?} =
      Enum.map_reduce(units, false, fn unit, changed? ->
        case Map.get(by_file, unit.file) do
          [_ | _] = found when not unit.verbatim? -> {round(unit, found, rounds), true}
          _none -> {unit, changed?}
        end
      end)

    if changed?, do: {:ok, units}, else: {:error, outside(errors)}
  end

  defp round(unit, errors, rounds) do
    errors = without_summaries(errors)

    blamed =
      for error <- errors,
          switch <- blame(unit, error),
          uniq: true,
          do: {switch, error}

    cond do
      blamed == [] ->
        Unit.verbatim(unit, "compile error not traced to one mutant: " <> describe(hd(errors)))

      unit.rounds >= rounds ->
        Unit.verbatim(
          unit,
          "poison isolation stopped after #{rounds} rounds: " <> describe(hd(errors))
        )

      true ->
        blamed
        |> Enum.group_by(fn {_switch, error} -> error end, fn {switch, _error} -> switch end)
        |> Enum.reduce(%{unit | rounds: unit.rounds + 1}, fn {error, switches}, unit ->
          Unit.lift_or_exclude(
            unit,
            Unit.keys(unit, switches),
            "compile error: " <> describe(error)
          )
        end)
    end
  end

  # "cannot compile file (errors have been logged)" repeats the errors before it.
  defp without_summaries(errors) do
    case Enum.reject(errors, &summary?/1) do
      [] -> errors
      specific -> specific
    end
  end

  defp summary?(%{message: message}), do: message =~ "errors have been logged"

  # A mutant's own code at the error's position first. An error reported away from its
  # cause (at the start of a comprehension, or in a macro given generated code) often
  # prints that code, which names its sites. Last, the site or lifted function whose
  # wrapping is at the position.
  defp blame(unit, %{position: position, message: message}) do
    with nil <- branch_at(unit.spans, position),
         [] <- named(unit, message) do
      if position, do: Text.blame(unit.spans, position), else: []
    end
  end

  defp branch_at(spans, position) do
    case Text.owner_at(spans, position) do
      {:branch, switches} -> switches
      _group_or_none -> nil
    end
  end

  defp named(unit, message) do
    sites =
      ~r/Juggernaut\.Peer\.Switch\.site\((\d+), (\d+)\)/
      |> Regex.scan(message, capture: :all_but_first)
      |> Enum.flat_map(fn [first, count] ->
        first = String.to_integer(first)
        Enum.to_list(first..(first + String.to_integer(count) - 1)//1)
      end)

    helpers =
      for [n] <- Regex.scan(~r/__jg_(\d+)_/, message, capture: :all_but_first),
          n != "0",
          do: String.to_integer(n)

    known = MapSet.new(Map.values(unit.switches))
    (sites ++ helpers) |> Enum.uniq() |> Enum.filter(&MapSet.member?(known, &1)) |> Enum.sort()
  end

  defp outside(errors) do
    lines = errors |> Enum.take(10) |> Enum.map_join("\n", &describe/1)

    Error.infrastructure("the sandbox compile failed outside the mutants:\n" <> lines, %{
      phase: "compile"
    })
  end

  @doc "`file:line: first line of the message`."
  @spec describe(Compile.diagnostic()) :: String.t()
  def describe(%{file: file, position: position, message: message}) do
    first = message |> String.trim() |> String.split("\n") |> hd()
    "#{file}#{at(position)}: #{first}"
  end

  defp at({line, _column}), do: ":#{line}"
  defp at(line) when is_integer(line), do: ":#{line}"
  defp at(nil), do: ""
end
