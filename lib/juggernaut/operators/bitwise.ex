defmodule Juggernaut.Operators.Bitwise do
  @moduledoc """
  `&&&`↔`|||` (`band`↔`bor`), `<<<`↔`>>>` (`bsl`↔`bsr`) and `~~~x`→`x` (`bnot`)
  (Mutare `bitwise`). A shift by a literal `0` is left alone. Variants name the new
  operator in its symbolic form.
  """

  use Juggernaut.Operator,
    name: :bitwise,
    positions: [:runtime, :guard],
    variants: ~w(&&& ||| <<< >>>)

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls

  @swaps %{
    &&&: :|||,
    |||: :&&&,
    <<<: :>>>,
    >>>: :<<<,
    band: :bor,
    bor: :band,
    bsl: :bsr,
    bsr: :bsl
  }
  @labels %{band: "&&&", bor: "|||", bsl: "<<<", bsr: ">>>"}
  @shifts [:<<<, :>>>, :bsl, :bsr]

  @impl Juggernaut.Operator
  def mutate({op, _meta, [operand]} = node, ctx) when op in [:"~~~", :bnot] do
    if bitwise?(node, ctx), do: [{nil, operand}], else: []
  end

  def mutate({op, meta, [left, right]} = node, ctx) when is_map_key(@swaps, op) do
    shift_by_zero? = op in @shifts and AST.literal_value(right) == {:ok, 0}

    if bitwise?(node, ctx) and not shift_by_zero? do
      new = Map.fetch!(@swaps, op)
      [{Map.get(@labels, new, Atom.to_string(new)), {new, meta, [left, right]}}]
    else
      []
    end
  end

  def mutate(_node, _ctx), do: []

  # The symbolic operators are Bitwise's whatever the import; `band` and friends only
  # when they resolve to Bitwise (imported) rather than a local function.
  defp bitwise?({op, _meta, _args}, _ctx) when op in [:"~~~", :&&&, :|||, :<<<, :>>>], do: true

  defp bitwise?(node, ctx) do
    case Calls.resolve(node, ctx) do
      {:ok, %{module: Bitwise}} -> true
      _other -> false
    end
  end
end
