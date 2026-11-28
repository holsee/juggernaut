defmodule Juggernaut.Operator do
  @moduledoc """
  The behaviour of an operator family (design notes §8.1).

  A family is offered every site the walk reaches in one of its `c:positions/0` and
  returns the replacements it makes there, each with its variant label (or `nil` for a
  family without labels). Replacements are Sourceror AST; they reuse the original
  operands so that the rendered mutant stays small.

  `use Juggernaut.Operator, name: :relational, positions: [:runtime, :guard], variants: [...]`
  defines `name/0`, `category/0` (from `Juggernaut.Operators.Catalog`), `positions/0` and
  `variants/0`; the module implements `c:mutate/2`.
  """

  alias Juggernaut.Mutator.Context
  alias Juggernaut.Operators.Catalog

  @type position :: :runtime | :pattern | :guard
  @type replacement :: {String.t() | nil, Macro.t()}

  @doc "The family name, as `Juggernaut.Operators.Catalog` lists it."
  @callback name() :: atom()

  @doc "The family's category."
  @callback category() :: atom()

  @doc "The variant labels an ignore filter may name (`family:label`)."
  @callback variants() :: [String.t()]

  @doc "The positions this family mutates."
  @callback positions() :: [position()]

  @doc "The replacements this family makes at `node`, or `[]`."
  @callback mutate(node :: Macro.t(), ctx :: Context.t()) :: [replacement()]

  @doc false
  defmacro __using__(opts) do
    name = Keyword.fetch!(opts, :name)
    positions = Keyword.get(opts, :positions, [:runtime])
    variants = Keyword.get(opts, :variants, [])
    category = Catalog.category(name)

    quote do
      @behaviour Juggernaut.Operator

      @impl Juggernaut.Operator
      def name, do: unquote(name)

      @impl Juggernaut.Operator
      def category, do: unquote(category)

      @impl Juggernaut.Operator
      def positions, do: unquote(positions)

      @impl Juggernaut.Operator
      def variants, do: unquote(variants)
    end
  end
end
