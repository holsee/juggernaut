defmodule Juggernaut.Operators.PatternSwap do
  @moduledoc """
  Exchanges two variables of different names inside a pattern container (Mutare
  `pattern_swap`): the elements of a tuple or list, or the values of a map or keyword
  list. One mutant per pair. `_` and `_name` variables are not moved, nor are pinned
  ones; keys stay in place. A whole argument list is not a container.

  Bitstring segment values are not swapped (Mutare swaps them when no other segment uses
  one as a size).
  """

  use Juggernaut.Operator, name: :pattern_swap, positions: [:pattern]

  alias Juggernaut.Mutator.AST

  @impl Juggernaut.Operator
  def mutate(node, _ctx) do
    case slots(node) do
      {:ok, slots, rebuild} -> swaps(slots, rebuild)
      :error -> []
    end
  end

  # The swappable slots of a container and a function that rebuilds it from new slots.
  defp slots({:__block__, meta, [{left, right}]}),
    do: {:ok, [left, right], fn [l, r] -> {:__block__, meta, [{l, r}]} end}

  defp slots({:{}, meta, elements}), do: {:ok, elements, &{:{}, meta, &1}}

  defp slots({:__block__, meta, [list]}) when is_list(list) do
    if Enum.all?(list, &match?({_key, _value}, &1)),
      do: pairs(list, &{:__block__, meta, [&1]}),
      else: {:ok, list, &{:__block__, meta, [&1]}}
  end

  defp slots({:%{}, meta, items}) when is_list(items), do: pairs(items, &{:%{}, meta, &1})
  defp slots(_node), do: :error

  defp pairs(items, wrap) do
    if Enum.all?(items, &match?({_key, _value}, &1)) do
      keys = Enum.map(items, &elem(&1, 0))
      {:ok, Enum.map(items, &elem(&1, 1)), &wrap.(Enum.zip(keys, &1))}
    else
      :error
    end
  end

  defp swaps(slots, rebuild) do
    vars = for {slot, i} <- Enum.with_index(slots), AST.named_var?(slot), do: {name(slot), i}

    for {{a, i}, n} <- Enum.with_index(vars),
        {b, j} <- Enum.drop(vars, n + 1),
        a != b do
      swapped =
        slots |> List.replace_at(i, Enum.at(slots, j)) |> List.replace_at(j, Enum.at(slots, i))

      {nil, rebuild.(swapped)}
    end
  end

  defp name({name, _meta, _context}), do: name
end
