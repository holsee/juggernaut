defmodule Juggernaut.Operators.StringByte do
  @moduledoc """
  `String.length(s)` → `byte_size(s)`, one way (Mutare `string_byte`): shows whether
  non-ASCII input is tested.
  """

  use Juggernaut.Operator, name: :string_byte

  alias Juggernaut.Mutator.Calls

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    case Calls.resolve(node, ctx) do
      {:ok,
       %{module: String, fun: :length, arity: 1, form: :pipe, node: {:|>, meta, [left, _right]}}} ->
        [{nil, {:|>, meta, [left, {:byte_size, [], []}]}}]

      {:ok, %{module: String, fun: :length, arity: 1, args: [string], node: {_head, meta, _args}}} ->
        [{nil, {:byte_size, meta, [string]}}]

      _other ->
        []
    end
  end
end
