defmodule Juggernaut.Gates.CrapVerdict do
  @moduledoc """
  Decides a CRAP report: fails above the maximum, and reports what is above the ideal.

  A score is checked strictly: exactly the maximum passes. A row without a numeric
  score is a failure, because a score that was not computed proves nothing.
  """

  @type row :: %{
          required(:file) => String.t(),
          required(:module) => module(),
          required(:function) => atom(),
          required(:arity) => non_neg_integer(),
          required(:score) => number() | nil,
          optional(any()) => any()
        }

  @type verdict :: %{failures: [row()], above_ideal: [row()]}

  @doc "Splits rows into those above `max` (failures) and those above `ideal` (report only)."
  @spec decide([row()], number(), number()) :: verdict()
  def decide(rows, max, ideal) do
    %{
      failures: Enum.filter(rows, &over?(&1, max)),
      above_ideal: Enum.filter(rows, &(numeric?(&1) and &1.score > ideal))
    }
  end

  defp over?(%{score: score}, max) when is_number(score), do: score > max
  defp over?(_row, _max), do: true

  defp numeric?(%{score: score}), do: is_number(score)

  @doc "One line identifying a row."
  @spec describe(row()) :: String.t()
  def describe(row) do
    "#{row.file} #{inspect(row.module)}.#{row.function}/#{row.arity} score=#{row.score}"
  end
end
