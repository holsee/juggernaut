defmodule Juggernaut.Operators.Genserver do
  @moduledoc """
  Turns a `GenServer` callback's return into another valid one (Mutare `genserver`), in
  `handle_call/3`, `handle_cast/2`, `handle_info/2` and `handle_continue/2` of a module
  that uses or declares `GenServer`: `{:reply, r, s}` → `{:noreply, s}`;
  `{:noreply, s}` → `{:stop, :normal, s}`; `{:stop, reason, s}` → `{:noreply, s}`;
  `{:stop, reason, reply, s}` → `{:reply, reply, s}`. A trailing timeout or continue
  element is kept with `:noreply`.
  """

  use Juggernaut.Operator, name: :genserver

  alias Juggernaut.Mutator.AST

  @callbacks [handle_call: 3, handle_cast: 2, handle_info: 2, handle_continue: 2]

  @impl Juggernaut.Operator
  def mutate(node, %{genserver?: true, tail?: true, function: function}) do
    with true <- function in @callbacks,
         {:ok, [tag | rest]} <- AST.tuple_elements(node),
         {:ok, atom} <- AST.literal_value(tag),
         [_ | _] = elements <- replacement(atom, rest) do
      [{nil, AST.tuple(elements)}]
    else
      _other -> []
    end
  end

  def mutate(_node, _ctx), do: []

  defp replacement(:reply, [_reply, state | extra]), do: [AST.literal(:noreply), state | extra]

  defp replacement(:noreply, [state | _extra]),
    do: [AST.literal(:stop), AST.literal(:normal), state]

  defp replacement(:stop, [_reason, state]), do: [AST.literal(:noreply), state]
  defp replacement(:stop, [_reason, reply, state]), do: [AST.literal(:reply), reply, state]
  defp replacement(_tag, _rest), do: []
end
