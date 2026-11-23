defmodule Juggernaut.Operators.Math do
  @moduledoc """
  Erlang `:math` swaps (Mutare `math`): `pi()` → `3.0`, `tau()` → `6.0`, `sin`↔`cos`,
  `asin`↔`acos`, `sinh`↔`cosh`, `asinh`↔`acosh`, and `log`, `log2`, `log10` to each of
  the other two.
  """

  use Juggernaut.Operator, name: :math

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Operators.Helpers

  @table Map.merge(
           Helpers.pairs([{[:math], [sin: :cos, asin: :acos, sinh: :cosh, asinh: :acosh]}]),
           %{
             {:math, :log} => [:log2, :log10],
             {:math, :log2} => [:log, :log10],
             {:math, :log10} => [:log, :log2]
           }
         )

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    case Calls.resolve(node, ctx) do
      {:ok, %{module: :math, fun: :pi, arity: 0}} -> [{nil, AST.literal(3.0)}]
      {:ok, %{module: :math, fun: :tau, arity: 0}} -> [{nil, AST.literal(6.0)}]
      _other -> Helpers.rename(node, ctx, @table)
    end
  end
end
