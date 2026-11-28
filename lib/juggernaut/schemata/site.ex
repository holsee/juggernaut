defmodule Juggernaut.Schemata.Site do
  @moduledoc """
  Decides how each mutant is switched in its metamutant (design notes §10.3):

    * `:inline` - the site is an expression in runtime position: it becomes a `case` on
      the switch, with the original first and one branch per mutant;
    * `:lift` - anything else (a pattern, a guard, a dropped clause, a removed or
      narrowed pipe stage, a keyword key, an expression whose original binds a variable,
      an operand that a `case` cannot stand in for): the function is lifted and the
      mutant gets its own copy of the function's clauses (`Juggernaut.Schemata.Lift`);
    * `{:excluded, reason}` - the mutant cannot be switched at run time (it is in a
      macro, whose body runs at compile time). It is reported as a compile error with
      the reason, never run.

  An inline site's original text must parse on its own in parentheses (as the `case`
  branch writes it; a bare keyword list does not) and bind no variable (bindings made
  inside a `case` branch do not reach the code after it); its replacement must parse
  the same way and not be empty. Its parent, found by following the mutant's path from
  the clause node with `Sourceror.Zipper` (literal wrappers skipped), must accept any
  expression in its place: not the right side of `|>`, the value of a comprehension's
  `uniq:`, nor the operand of `&`, `.`, `@`, `::`, `^`, `when`, `unquote` or an alias.
  Nor may any ancestor make it part of a pattern the walk calls runtime: the pattern of
  `match?/2`, or the head of a clause (a `rescue` spec such as `e in [A, B]`), though a
  `cond` condition is an expression.
  """

  alias Juggernaut.Mutant
  alias Sourceror.Zipper

  @macro "a mutant in a macro body runs at compile time, so no run-time switch can turn it on"
  @fixed_parents [:&, :., :@, :"::", :^, :when, :__aliases__] ++
                   [:unquote, :unquote_splicing, :quote, :fn]

  @type kind :: :inline | :lift | {:excluded, String.t()}

  @doc "How `mutant`, in `clause` (a `Juggernaut.Mutator.ModuleScan` clause), is switched."
  @spec classify(Mutant.t(), map() | nil) :: kind()
  def classify(%Mutant{}, nil), do: {:excluded, "its function clause is not in the file"}

  def classify(%Mutant{}, %{kind: kind}) when kind in [:defmacro, :defmacrop],
    do: {:excluded, @macro}

  def classify(%Mutant{} = mutant, %{node: node}) do
    if inline?(mutant, node), do: :inline, else: :lift
  end

  defp inline?(%Mutant{position: :runtime, path: [_ | _]} = mutant, node) do
    mutant.replacement != "" and expression?(mutant.original, false) and
      expression?(mutant.replacement, true) and parent_accepts?(node, mutant.path)
  end

  defp inline?(_mutant, _node), do: false

  defp expression?(text, binds_ok?) do
    case Code.string_to_quoted("(" <> text <> ")", emit_warnings: false) do
      {:ok, quoted} -> binds_ok? or not binds?(quoted)
      {:error, _reason} -> false
    end
  end

  defp binds?(quoted) do
    quoted
    |> Macro.prewalk(false, fn
      {:=, _meta, [_left, _right]} = node, _found -> {node, true}
      node, found -> {node, found}
    end)
    |> elem(1)
  end

  defp parent_accepts?(node, path) do
    case node |> Zipper.zip() |> Zipper.follow_path(path) do
      nil -> false
      zipper -> accepts?(parent(zipper, List.last(path))) and not in_head?(zipper)
    end
  end

  # Inside, however deep, the pattern of a `match?/2` or the head of a clause (`->`
  # arguments: patterns, guards, `rescue` and `catch` specs), except a `cond` condition.
  defp in_head?(zipper) do
    case Zipper.up(zipper) do
      nil -> false
      up -> head_of?(Zipper.node(up), up, zipper_index(zipper)) or in_head?(up)
    end
  end

  defp head_of?({:match?, _meta, [_pattern, _value]}, _up, 0), do: true
  defp head_of?({:->, _meta, [_args, _body]}, up, 0), do: owner(up) != :cond
  defp head_of?(_node, _up, _index), do: false

  # The call a `->` clause belongs to (`case`, `cond`, `fn`, ...).
  defp owner(zipper) do
    case Zipper.up(zipper) do
      nil -> nil
      up -> owner_form(Zipper.node(up), up)
    end
  end

  defp owner_form({form, _meta, args}, _up)
       when is_atom(form) and is_list(args) and form != :__block__,
       do: form

  defp owner_form(_node, up), do: owner(up)

  # The parent node and the site's index in it, past literal wrappers.
  defp parent(zipper, index) do
    case Zipper.up(zipper) do
      nil -> nil
      up -> skip_wrapper(up, index)
    end
  end

  defp skip_wrapper(zipper, index) do
    case Zipper.node(zipper) do
      {:__block__, _meta, [_one]} -> parent(zipper, zipper_index(zipper)) || {zipper, index}
      _other -> {zipper, index}
    end
  end

  # The node's position among its siblings: how many lie to its left. Counted through
  # Zipper's API, as its path is opaque and may change between Sourceror versions.
  defp zipper_index(zipper), do: lefts(Zipper.left(zipper), 0)

  defp lefts(nil, count), do: count
  defp lefts(zipper, count), do: lefts(Zipper.left(zipper), count + 1)

  defp accepts?(nil), do: false

  defp accepts?({zipper, index}) do
    case Zipper.node(zipper) do
      {:|>, _meta, [_left, _right]} -> index == 0
      # A pattern: `match?(pattern, value)`.
      {:match?, _meta, [_pattern, _value]} -> index == 1
      # A comprehension's `uniq:` must be a literal boolean.
      {{:__block__, _meta, [:uniq]}, _value} -> false
      {form, _meta, _args} when form in @fixed_parents -> false
      _other -> true
    end
  end
end
