defmodule Juggernaut.Schemata.Poison do
  @moduledoc """
  Poison isolation (design notes §10.4): after a failed sandbox compile, finds the
  mutants that broke it and takes them out, so one bad mutant never blocks the run.

  Only error diagnostics are read. Each error in a metamutant file is mapped through the
  file's span map (`Juggernaut.Schemata.Text.blame/2`) to the switches whose code is at
  that position; those mutants become compile errors, and the file is rendered again
  without them. A file gets at most `rounds` such rounds; after that, or when an error
  maps to no mutant, its mutants are bisected (`Juggernaut.Schemata.Bisect`): compiled in
  groups until each poisoned one is found, so the rest stay switched. A file that fails
  with none of its mutants is compiled as written, every mutant in it a compile error
  naming the diagnostic. Errors in files without mutants are ignored while
  a metamutant file still has errors (a broken module also fails the modules that need
  it); when nothing can be taken out, the compile failed outside the mutants, which is an
  infrastructure error (exit 3).
  """

  alias Juggernaut.Error
  alias Juggernaut.Schemata.Bisect
  alias Juggernaut.Schemata.Compile
  alias Juggernaut.Schemata.Text
  alias Juggernaut.Schemata.Unit

  @doc """
  The units after one round of isolation for `errors` (`Compile` diagnostics of severity
  `:error`, none after a compile that passed), or an infrastructure error when no unit
  can change. A unit whose errors cannot be traced within `rounds` rounds is bisected
  (`Juggernaut.Schemata.Bisect`), for at most `bisect.function` compiles of each
  function in its file and `bisect.file` of the file.

  A bisected unit's group is proven only by a compile that passed: Mix reports nothing
  for a file it never compiled (one that requires a module that failed), so a failed
  compile without an error in the unit's file proves nothing and the unit waits for the
  next. It fails when its file has an error, or when no other unit can act on the errors
  (the first waiting unit then takes them, as the likeliest cause).
  """
  @spec isolate([Unit.t()], [Compile.diagnostic()], pos_integer(), Bisect.budget()) ::
          {:ok, [Unit.t()]} | {:error, Error.t()}
  def isolate(units, errors, rounds, bisect) do
    context = %{
      by_file: Enum.group_by(errors, & &1.file),
      passed?: errors == [],
      rounds: rounds,
      bisect: bisect
    }

    {units, changed?} =
      Enum.map_reduce(units, false, fn unit, changed? ->
        case visit(unit, context) do
          {:changed, unit} -> {unit, true}
          :same -> {unit, changed?}
        end
      end)

    cond do
      changed? -> {:ok, units}
      Enum.any?(units, &Bisect.active?/1) -> {:ok, fail_first_waiting(units, errors)}
      true -> {:error, outside(errors)}
    end
  end

  defp visit(unit, context) do
    found = Map.get(context.by_file, unit.file, [])

    cond do
      Bisect.active?(unit) -> bisect_step(unit, found, context.passed?)
      found != [] and not unit.verbatim? -> {:changed, round(unit, found, context)}
      true -> :same
    end
  end

  defp bisect_step(unit, _found, true), do: {:changed, Bisect.step(unit, nil)}
  defp bisect_step(_unit, [], false), do: :same
  defp bisect_step(unit, found, false), do: {:changed, Bisect.step(unit, first_error(found))}

  defp fail_first_waiting(units, errors) do
    index = Enum.find_index(units, &Bisect.active?/1)
    List.update_at(units, index, &Bisect.step(&1, first_error(errors)))
  end

  defp first_error(errors), do: errors |> without_summaries() |> hd() |> describe()

  defp round(unit, errors, %{rounds: rounds, bisect: bisect}) do
    errors = without_summaries(errors)

    # Unit.lift_or_exclude/3 takes the switches as a set, so repeats do no harm.
    blamed = for error <- errors, switch <- blame(unit, error), do: {switch, error}

    cond do
      unit.live == [] ->
        Unit.verbatim(unit, "compile error outside its mutants: " <> describe(hd(errors)))

      blamed == [] or unit.rounds >= rounds ->
        Bisect.start(unit, describe(hd(errors)), bisect)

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
      site_call()
      |> Regex.scan(message, capture: :all_but_first)
      |> Enum.flat_map(fn [first, count] ->
        first = String.to_integer(first)
        Enum.to_list(first..(first + String.to_integer(count) - 1)//1)
      end)

    # A helper's number is its switch; `__jg_0_` names none, as no mutant has switch 0.
    helpers =
      for [n] <- Regex.scan(helper_name(), message, capture: :all_but_first),
          do: String.to_integer(n)

    known = MapSet.new(Map.values(unit.switches))
    # juggernaut:ignore[operand_swap] the switches are taken as a set, so the order is moot
    Enum.filter(sites ++ helpers, &MapSet.member?(known, &1))
  end

  # juggernaut:ignore[regex:laziness] a lazy count before a literal matches the same text
  defp site_call, do: ~r/Juggernaut\.Peer\.Switch\.site\((\d+), (\d+)\)/

  # juggernaut:ignore[regex:laziness] a lazy count before a literal matches the same text
  defp helper_name, do: ~r/__jg_(\d+)_/

  defp outside(errors) do
    lines = errors |> Enum.take(10) |> Enum.map_join("\n", &describe/1)

    Error.infrastructure("the sandbox compile failed outside the mutants:\n" <> lines, %{
      category: "compile",
      retry: false,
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
