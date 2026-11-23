defmodule Juggernaut.Schemata do
  @moduledoc """
  Metamutant schemata (`DESIGN.md` §10.3): every mutant of a run compiled once, each
  turned on by its switch (`Juggernaut.Peer.Switch`).

  `units/1` renders one metamutant per file with mutants (`Juggernaut.Schemata.Unit`).
  Switch `0` runs every file as written.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Schemata.Unit

  @type input :: %{file: String.t(), source: String.t(), mutants: [Mutant.t()]}

  @doc """
  The rendered units of `inputs`: each file gets a block of switches, in input order,
  starting at 1.
  """
  @spec units([input()]) :: [Unit.t()]
  def units(inputs) do
    inputs
    |> Enum.map_reduce(1, fn input, base ->
      unit = Unit.new(input.file, input.source, input.mutants, base)
      {Unit.render(unit), base + unit.size}
    end)
    |> elem(0)
  end
end
