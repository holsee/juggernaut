defmodule Juggernaut.Operators.Registry do
  @moduledoc """
  The operator family modules, one per name in `Juggernaut.Operators.Catalog`, in
  registry order (design notes §8.1). A family `:string_call` is the module
  `Juggernaut.Operators.StringCall`.
  """

  alias Juggernaut.Operators.Catalog

  @doc "The module implementing `family`."
  @spec module(atom()) :: module()
  def module(family) do
    Module.concat(Juggernaut.Operators, Macro.camelize(Atom.to_string(family)))
  end

  @doc "The modules of `families` (default: all), in registry order."
  @spec modules([atom()]) :: [module()]
  def modules(families \\ Catalog.families()) do
    for family <- Catalog.families(), family in families, do: module(family)
  end

  @doc "The 0-based registry position of `family`."
  @spec order(atom()) :: non_neg_integer()
  def order(family), do: Enum.find_index(Catalog.families(), &(&1 == family))

  @doc "The variant labels of `family` (`[]` for an unknown name)."
  @spec variants(atom()) :: [String.t()]
  def variants(family) do
    if family in Catalog.families(), do: module(family).variants(), else: []
  end
end
