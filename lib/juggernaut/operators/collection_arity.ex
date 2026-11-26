defmodule Juggernaut.Operators.CollectionArity do
  @moduledoc """
  Replaces a collection call with a related call of another arity (Mutare
  `collection_arity`): `Enum.sort/1,2` and `Enum.sort_by/2,3` → `Enum.reverse/1`,
  `Enum.reverse/1` → `Enum.sort/1`, `Enum.count/2` → `Enum.count/1`,
  `Enum.count_until/3` → `Enum.count_until/2`, `Access.get_and_update/3` → `Access.get/2`.
  """

  use Juggernaut.Operator, name: :collection_arity

  alias Juggernaut.Mutator.Calls

  # {module, fun, arity} => {new fun, the argument positions kept}
  @rules %{
    {Enum, :sort, 1} => {:reverse, [0]},
    {Enum, :sort, 2} => {:reverse, [0]},
    {Enum, :sort_by, 2} => {:reverse, [0]},
    {Enum, :sort_by, 3} => {:reverse, [0]},
    {Enum, :reverse, 1} => {:sort, [0]},
    {Enum, :count, 2} => {:count, [0]},
    {Enum, :count_until, 3} => {:count_until, [0, 2]},
    {Access, :get_and_update, 3} => {:get, [0, 1]}
  }

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    with {:ok, call} <- Calls.resolve(node, ctx),
         {:ok, {fun, kept}} <- Map.fetch(@rules, {call.module, call.fun, call.arity}) do
      [{nil, Calls.rebuild(call, fun, Enum.map(kept, &Enum.at(call.args, &1)))}]
    else
      _other -> []
    end
  end
end
