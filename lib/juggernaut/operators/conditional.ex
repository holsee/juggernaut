defmodule Juggernaut.Operators.Conditional do
  @moduledoc """
  A boolean-valued comparison, membership or connective expression → `true` and `false`
  (Mutare `conditional`). Not a `rescue` clause's `e in Alias`, a pattern (HOL-382); a
  condition whose match binds a variable used later is left whole by `Juggernaut.Mutator`.
  """

  use Juggernaut.Operator,
    name: :conditional,
    positions: [:runtime, :guard],
    variants: ~w(true false)

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Context
  alias Juggernaut.Operators.Helpers

  @boolean_ops [:>, :>=, :<, :<=, :==, :!=, :===, :!==, :in, :and, :or, :&&, :||, :not, :!]

  @impl Juggernaut.Operator
  def mutate(_node, %{rescue?: true}), do: []

  def mutate(node, ctx) do
    if boolean?(node, ctx),
      do: [{"true", AST.literal(true)}, {"false", AST.literal(false)}],
      else: []
  end

  @doc "Whether `node` is one of Kernel's boolean operators."
  @spec boolean?(Macro.t(), Context.t()) :: boolean()
  def boolean?({op, _meta, args}, ctx) when op in @boolean_ops and is_list(args),
    do: Helpers.kernel_op?(op, length(args), ctx)

  def boolean?(_node, _ctx), do: false
end
