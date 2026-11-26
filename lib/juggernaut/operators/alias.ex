defmodule Juggernaut.Operators.Alias do
  @moduledoc """
  A module alias used as a value → `Juggernaut.Sentinel`, a module that does not exist
  (Mutare `alias`). Never a call target, a struct name, a directive argument or a
  `rescue` type (the walk does not offer those).
  """

  use Juggernaut.Operator, name: :alias

  @impl Juggernaut.Operator
  def mutate(_node, %{rescue?: true}), do: []

  def mutate({:__aliases__, _meta, segments}, _ctx) when segments != [:Juggernaut, :Sentinel],
    do: [{nil, {:__aliases__, [], [:Juggernaut, :Sentinel]}}]

  def mutate(_node, _ctx), do: []
end
