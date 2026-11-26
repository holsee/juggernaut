defmodule Juggernaut.Operators.OperandSwap do
  @moduledoc """
  Reverses the first two operands of a non-commutative operation (Mutare
  `operand_swap`): `-`, `/`, `**`, `<>`, `++`, `--`, `div`, `rem`, and the order-sensitive
  calls `before?`, `after?`, `compare` and `diff` of `Date`, `Time`, `DateTime` and
  `NaiveDateTime`, `Version.compare/2`, `MapSet.difference/2` and `MapSet.subset?/2`.
  Identical operands are skipped. A piped call swaps the piped value too.
  """

  use Juggernaut.Operator, name: :operand_swap

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Operators.Helpers

  @ops [:-, :/, :**, :<>, :++, :--]
  @temporal [Date, Time, DateTime, NaiveDateTime]

  @impl Juggernaut.Operator
  # In a `match?/2` pattern, `"a" <> rest` swapped is no pattern: the mutant would not compile.
  def mutate({:<>, _meta, [_left, _right]}, %{match_pattern?: true}), do: []

  def mutate({op, meta, [left, right]}, ctx) when op in @ops do
    if Helpers.kernel_op?(op, 2, ctx) and not AST.same?(left, right),
      do: [{nil, {op, meta, [right, left]}}],
      else: []
  end

  def mutate(node, ctx) do
    with {:ok, call} <- Calls.resolve(node, ctx),
         true <- order_sensitive?(call),
         [first, second | rest] <- call.args,
         false <- AST.same?(first, second) do
      [{nil, Calls.rebuild(call, call.fun, [second, first | rest])}]
    else
      _other -> []
    end
  end

  defp order_sensitive?(%{module: Kernel, fun: fun, arity: 2}), do: fun in [:div, :rem]

  defp order_sensitive?(%{module: module, fun: fun}) when module in @temporal,
    do: fun in [:before?, :after?, :compare, :diff]

  defp order_sensitive?(%{module: Version, fun: :compare, arity: 2}), do: true
  defp order_sensitive?(%{module: MapSet, fun: fun, arity: 2}), do: fun in [:difference, :subset?]
  defp order_sensitive?(_call), do: false
end
