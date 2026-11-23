defmodule Juggernaut.Mutator.Tails do
  @moduledoc """
  Return paths of a function body, for the `return_value` family.

  The tail of a block is its last expression; the tail of `if`, `unless`, `case`, `cond`,
  `receive`, `with` and `try` is the tail of each branch (a `try`'s `after` is not a
  return path; an `if` without `else` returns `nil`; an `else`-less `with` returns its
  unmatched value, which is no literal). A function is *unit-returning* when every
  return path of every clause is literally `:ok` or `nil`, or raises.
  """

  alias Juggernaut.Mutator.AST

  @control [:if, :unless, :case, :cond, :receive, :with, :try]
  @raising [:raise, :reraise, :throw, :exit]

  @doc "Whether `node` is a control form whose branches are the return paths."
  @spec control?(Macro.t()) :: boolean()
  def control?({form, _meta, args}) when form in @control and is_list(args), do: true
  def control?(_node), do: false

  @doc "The return paths of `body`."
  @spec tails(Macro.t()) :: [Macro.t()]
  def tails({:__block__, _meta, [_ | _] = exprs} = node), do: block_tails(node, exprs)

  def tails({form, _meta, [_c, opts]}) when form in [:if, :unless] and is_list(opts),
    do: if_tails(opts)

  def tails({:case, _meta, [_subject, opts]}) when is_list(opts), do: clause_tails(opts, [:do])

  def tails({form, _meta, [opts]}) when form in [:cond, :receive, :try] and is_list(opts),
    do: form_tails(form, opts)

  def tails({:with, _meta, [_ | _] = args} = node), do: with_tails(node, List.last(args))
  def tails(node), do: [node]

  # An expression block returns its last expression; a literal block is itself.
  defp block_tails(node, exprs) do
    if AST.literal_value(node) == :error and Enum.all?(exprs, &is_tuple/1) and
         not match?([{_, _}], exprs),
       do: tails(List.last(exprs)),
       else: [node]
  end

  # An `if` without `else` returns `nil` when the condition fails.
  defp if_tails(opts) do
    branches =
      case values(opts, :else) do
        [] -> [AST.literal(nil)]
        other -> other
      end

    Enum.flat_map(values(opts, :do) ++ branches, &tails/1)
  end

  defp form_tails(:cond, opts), do: clause_tails(opts, [:do])
  defp form_tails(:receive, opts), do: clause_tails(opts, [:do, :after])

  # A `try` with `else` returns from its `else` clauses, not its body.
  defp form_tails(:try, opts) do
    body = if values(opts, :else) == [], do: values(opts, :do), else: []
    Enum.flat_map(body, &tails/1) ++ clause_tails(opts, [:else, :rescue, :catch])
  end

  # A `with` without `else` also returns the first value that does not match.
  defp with_tails(node, opts) do
    body = Enum.flat_map(values(opts, :do), &tails/1)

    case values(opts, :else) do
      [] -> body ++ [node]
      _else -> body ++ clause_tails(opts, [:else])
    end
  end

  defp clause_tails(opts, keys) do
    for key <- keys,
        value <- values(opts, key),
        {:->, _meta, [_args, body]} <- List.wrap(value),
        tail <- tails(body),
        do: tail
  end

  @doc "The values of `key` in a do-block keyword list."
  @spec values(term(), atom()) :: [Macro.t()]
  def values(opts, key) when is_list(opts) do
    for {k, value} <- opts, AST.literal_value(k) == {:ok, key}, do: value
  end

  def values(_opts, _key), do: []

  @doc "Whether every return path of `bodies` is `:ok`, `nil` or a raise."
  @spec unit?([Macro.t()]) :: boolean()
  def unit?([]), do: false
  def unit?(bodies), do: bodies |> Enum.flat_map(&tails/1) |> Enum.all?(&unit_tail?/1)

  defp unit_tail?(node) do
    AST.literal_value(node) in [{:ok, :ok}, {:ok, nil}] or raising?(node)
  end

  defp raising?({fun, _meta, args}) when fun in @raising and is_list(args), do: true

  defp raising?({{:., _dot, [target, fun]}, _meta, _args}) when fun in [:error | @raising],
    do: AST.literal_value(target) == {:ok, :erlang}

  defp raising?(_node), do: false
end
