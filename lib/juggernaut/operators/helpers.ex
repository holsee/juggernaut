defmodule Juggernaut.Operators.Helpers do
  @moduledoc """
  Building blocks shared by the operator families: operator swaps, table-driven call
  renames and literal replacements.
  """

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Mutator.Context

  @doc """
  Swaps a binary operator for each operator `table` lists for it; the variant is the new
  operator. Operators the module defines itself are left alone.
  """
  @spec swap(Macro.t(), Context.t(), %{atom() => [atom()]}) :: [{String.t(), Macro.t()}]
  def swap({op, meta, [left, right]}, ctx, table) when is_atom(op) do
    if kernel_op?(op, 2, ctx) do
      for new <- Map.get(table, op, []), do: {Atom.to_string(new), {new, meta, [left, right]}}
    else
      []
    end
  end

  def swap(_node, _ctx, _table), do: []

  @doc "Whether `op/arity` at a site means Kernel's operator (the module does not define it)."
  @spec kernel_op?(atom(), arity(), Context.t()) :: boolean()
  def kernel_op?(op, arity, ctx), do: not MapSet.member?(ctx.locals, {op, arity})

  @doc """
  Renames a resolved call per `table`: keys are `{module, fun}` (any arity) or
  `{module, fun, arity}`, values the new function names. Arguments and the written form
  are kept.
  """
  @spec rename(Macro.t(), Context.t(), map()) :: [{nil, Macro.t()}]
  def rename(node, ctx, table) do
    case Calls.resolve(node, ctx) do
      {:ok, call} ->
        targets =
          Map.get(table, {call.module, call.fun, call.arity}) ||
            Map.get(table, {call.module, call.fun}, [])

        for new <- targets, do: {nil, Calls.rebuild(call, new, call.args)}

      :error ->
        []
    end
  end

  @doc """
  A rename table of symmetric pairs: for each `{modules, pairs}` group, each name maps to
  the other on every module listed.
  """
  @spec pairs([{[module()], [{atom(), atom()}]}]) :: %{{module(), atom()} => [atom()]}
  def pairs(groups), do: groups |> Enum.flat_map(&group_pairs/1) |> Map.new()

  defp group_pairs({modules, pairs}) do
    Enum.flat_map(modules, fn module ->
      Enum.flat_map(pairs, fn {a, b} -> [{{module, a}, [b]}, {{module, b}, [a]}] end)
    end)
  end

  @doc """
  The numeric literal replacements `value + step`, `value - step` and `zero`, without
  duplicates or the value itself; variants `zero`, `succ`, `pred`. With `negated?` the
  literal is the operand of a unary minus, so the variants name what happens to the
  written value: `-3` → `-4` is `pred`.
  """
  @spec numeric(number(), number(), number(), boolean()) :: [{String.t(), Macro.t()}]
  def numeric(value, step, zero, negated?) do
    # A step that lands on zero is the `zero` mutant, as Mutare labels it (`1` → `0` is
    # `integer:zero`).
    {up, down} = if negated?, do: {"pred", "succ"}, else: {"succ", "pred"}

    [{up, value + step}, {down, value - step}, {"zero", zero}]
    |> Enum.reject(fn {variant, new} -> new === value or (variant != "zero" and new === zero) end)
    |> Enum.map(fn {variant, new} -> {variant, AST.literal(new)} end)
  end

  @doc "A string literal node."
  @spec string(String.t()) :: Macro.t()
  def string(text), do: {:__block__, [delimiter: "\""], [text]}

  @doc "A sigil node with a delimiter that does not occur in `content`."
  @spec sigil(atom(), String.t(), charlist()) :: Macro.t()
  def sigil(name, content, modifiers) do
    {name, [delimiter: delimiter(name, content)], [{:<<>>, [], [content]}, modifiers]}
  end

  @delimiters [
    {"\"", "\""},
    {"/", "/"},
    {"|", "|"},
    {"'", "'"},
    {"(", ")"},
    {"[", "]"},
    {"{", "}"},
    {"<", ">"}
  ]

  # The first delimiter (`/` first for regexes, `"` for others) that `content` does not
  # contain, so the rendered sigil needs no escapes.
  defp delimiter(name, content) do
    order = if name == :sigil_r, do: [{"/", "/"} | @delimiters], else: @delimiters

    {open, _close} =
      Enum.find(order, {"\"", "\""}, fn {open, close} ->
        not String.contains?(content, [open, close])
      end)

    open
  end

  @doc "The content of a non-interpolated sigil, or `:error`."
  @spec sigil_content(Macro.t()) :: {:ok, atom(), String.t(), charlist()} | :error
  def sigil_content({name, _meta, [{:<<>>, _m, parts}, modifiers]}) when is_atom(name) do
    if Enum.all?(parts, &is_binary/1) and String.starts_with?(Atom.to_string(name), "sigil_"),
      do: {:ok, name, Enum.join(parts), modifiers},
      else: :error
  end

  def sigil_content(_node), do: :error

  @doc "The sentinel string replacements use."
  @spec sentinel() :: String.t()
  def sentinel, do: "juggernaut"
end
