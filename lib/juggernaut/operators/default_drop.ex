defmodule Juggernaut.Operators.DefaultDrop do
  @moduledoc """
  Drops a trailing optional argument so that its default applies (Mutare
  `default_drop`): `Map`, `Keyword` and `Access` `get/3`, `Map` and `Keyword` `pop/3`,
  `Enum.at/3`, `List.keyfind/4`; the `_lazy` forms become the plain ones without the
  function; `Float.round/2`, `Float.ceil/2`, `Float.floor/2`, `Integer.to_string/2`,
  `Integer.parse/2`, `Integer.digits/2`, `Enum.join/2`, `String.pad_leading/3`,
  `String.pad_trailing/3`, `String.trim/2`, `String.trim_leading/2` and
  `String.trim_trailing/2`.
  Skipped when the argument already is the default literal.
  """

  use Juggernaut.Operator, name: :default_drop

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls

  # {module, fun, arity} => {new fun, the default value or :none}
  @drops %{
    {Map, :get, 3} => {:get, nil},
    {Keyword, :get, 3} => {:get, nil},
    {Access, :get, 3} => {:get, nil},
    {Map, :pop, 3} => {:pop, nil},
    {Keyword, :pop, 3} => {:pop, nil},
    {Enum, :at, 3} => {:at, nil},
    {List, :keyfind, 4} => {:keyfind, nil},
    {Map, :get_lazy, 3} => {:get, :none},
    {Keyword, :get_lazy, 3} => {:get, :none},
    {Map, :pop_lazy, 3} => {:pop, :none},
    {Keyword, :pop_lazy, 3} => {:pop, :none},
    {Float, :round, 2} => {:round, :none},
    {Float, :ceil, 2} => {:ceil, :none},
    {Float, :floor, 2} => {:floor, :none},
    {Integer, :to_string, 2} => {:to_string, 10},
    {Integer, :parse, 2} => {:parse, 10},
    {Integer, :digits, 2} => {:digits, 10},
    {Enum, :join, 2} => {:join, ""},
    {String, :pad_leading, 3} => {:pad_leading, " "},
    {String, :pad_trailing, 3} => {:pad_trailing, " "},
    {String, :trim, 2} => {:trim, :none},
    {String, :trim_leading, 2} => {:trim_leading, :none},
    {String, :trim_trailing, 2} => {:trim_trailing, :none}
  }

  @impl Juggernaut.Operator
  def mutate(node, ctx) do
    with {:ok, call} <- Calls.resolve(node, ctx),
         {:ok, {fun, default}} <- Map.fetch(@drops, {call.module, call.fun, call.arity}),
         {kept, [last]} = Enum.split(call.args, -1),
         false <- default != :none and AST.literal_value(last) == {:ok, default} do
      [{nil, Calls.rebuild(call, fun, kept)}]
    else
      _other -> []
    end
  end
end
