defmodule Juggernaut.Mutator.Scope do
  @moduledoc """
  Which variables a function clause reads where none of their bindings is in scope
  (HOL-382). A mutant that drops a match (`(c = f(x)) < 3` made `true`) is made only if,
  with it in place, the clause reads none of the variables the match bound unbound: so a
  binding a later read needs keeps the node whole, and one that never leaves its scope, is
  shadowed or rebound first, does not.

  A reading of Elixir's scoping rules, on Sourceror's AST:

    * a match binds its pattern's variables, but not a pinned one nor `_`; a block, the
      arguments of a call and the condition of an `if`, `unless` or `case` pass their
      bindings on;
    * a `fn` clause, a `case`, `receive`, `try` and `with` `else` clause, a `cond` clause,
      a `do`/`else`/`after` block and a whole `for` or `with` keep theirs: a clause sees
      its patterns', a `for` its generators' and filters' (a `<<>>` whose last segment is a
      `<-` is a generator, whatever its segment count), and a `with` its clauses';
    * a `quote` reads only what it unquotes; a module attribute and a capture by name
      (`&name/1`) read nothing; a bitstring segment's type and size are reads, in a
      pattern too.

  Where it is unsure it errs toward reading a variable unbound, which keeps a node whole.
  In four shapes it errs the other way, toward dropping a binding a later read needs: a
  match on the right of `and`, `or`, `&&` or `||` that rebinds the name (its bindings do
  not leave that side); arguments, elements or operands beside each other, where it
  reads a match in one as binding for the next (`{(c = 3), c}`, `max((c = 3), c)`,
  `(c = 3) + c`), though Elixir binds it only after them all; a capture `&(...)` that
  rebinds the name; and `quote`'s own options (`bind_quoted:`, `line:`), which it does
  not read. A mutant made there may not compile: the build drops it and names it as
  `rejected` (`invalid_mutants`).
  """

  alias Sourceror.Zipper

  @block_keys [:do, :else, :after, :rescue, :catch]

  @doc "Whether `clause` (a `def`-like node) reads any of `names` unbound."
  @spec reads_unbound?(Macro.t(), MapSet.t(atom())) :: boolean()
  def reads_unbound?({_kind, _meta, [head | body]}, names) do
    {env, reads} = head(head, MapSet.new(), MapSet.new())
    reads = Enum.reduce(body, reads, &blocks(&1, env, &2))
    not MapSet.disjoint?(reads, names)
  end

  def reads_unbound?(_not_a_clause, _names), do: false

  @doc "`clause` with the node at `path` (`Sourceror.Zipper` child indices) replaced."
  @spec replace(Macro.t(), [non_neg_integer()], Macro.t()) :: Macro.t()
  def replace(clause, path, node) do
    clause |> Zipper.zip() |> Zipper.follow_path(path) |> Zipper.replace(node) |> Zipper.root()
  end

  # A variable's node, not a call (whose third element is its arguments).
  defguardp var?(name, context) when is_atom(name) and is_atom(context)

  # Heads ---------------------------------------------------------------------------------

  defp head({:when, _meta, [call, guard]}, env, reads) do
    {env, reads} = head(call, env, reads)
    {_env, reads} = expr(guard, env, reads)
    {env, reads}
  end

  defp head({_name, _meta, args}, env, reads) when is_list(args) do
    Enum.reduce(args, {env, reads}, fn
      # A default sees none of the parameters.
      {:\\, _meta, [pattern, default]}, {env, reads} ->
        {_env, reads} = expr(default, MapSet.new(), reads)
        pattern(pattern, env, reads)

      pattern, {env, reads} ->
        pattern(pattern, env, reads)
    end)
  end

  defp head(_name, env, reads), do: {env, reads}

  # Expressions: each returns the bindings after it and the unbound reads so far ----------

  defp expr({name, _meta, context}, env, reads) when var?(name, context),
    do: {env, read(name, env, reads)}

  defp expr({form, _meta, args}, env, reads) when is_atom(form) and is_list(args),
    do: form(form, args, env, reads)

  # A call of a call: a remote call (`Mod.f(x)`) or an anonymous one (`f.(x)`).
  defp expr({callee, _meta, args}, env, reads) when is_list(args) do
    {env, reads} = expr(callee, env, reads)
    arguments(args, env, reads)
  end

  defp expr({left, right}, env, reads) do
    {env, reads} = expr(left, env, reads)
    expr(right, env, reads)
  end

  defp expr(list, env, reads) when is_list(list),
    do: Enum.reduce(list, {env, reads}, fn item, {env, reads} -> expr(item, env, reads) end)

  defp expr(_literal, env, reads), do: {env, reads}

  # A local call or special form by name. Those that scope their bindings are `scoping/4`.
  @scoping [:fn, :quote, :cond, :receive, :for, :with]

  defp form(form, args, env, reads) when form in @scoping,
    do: {env, scoping(form, args, env, reads)}

  defp form(:=, [left, right], env, reads) do
    {env, reads} = expr(right, env, reads)
    pattern(left, env, reads)
  end

  defp form(:match?, [pattern, value], env, reads) do
    {env, reads} = expr(value, env, reads)
    {_env, reads} = clause_head([pattern], env, reads)
    {env, reads}
  end

  defp form(:@, _attribute, env, reads), do: {env, reads}

  # A capture by name (`&name/1`): the name is a function's, not a variable's.
  defp form(:&, [{:/, _m, [{_name, _n, nil}, _arity]}], env, reads), do: {env, reads}

  defp form(_form, args, env, reads), do: arguments(args, env, reads)

  # The forms whose bindings never leave them: each returns only the reads.
  defp scoping(:fn, clauses, env, reads), do: clauses(clauses, env, reads)
  defp scoping(:quote, args, env, reads), do: unquotes(args, env, reads)

  # A `cond` clause is read as an expression, `->` as a call: its condition's bindings
  # reach its body, as a call's first argument's reach the next.
  defp scoping(:cond, args, env, reads),
    do:
      Enum.reduce(blocks_in(args), reads, fn {_key, value}, reads -> each(value, env, reads) end)

  # So is a clause of `receive`'s `after`: its timeout is an expression, not a pattern.
  defp scoping(:receive, args, env, reads) do
    Enum.reduce(blocks_in(args), reads, fn {key, value}, reads ->
      if keyword(key) == :after, do: each(value, env, reads), else: scoped(value, env, reads)
    end)
  end

  defp scoping(_for_or_with, args, env, reads), do: comprehension(args, env, env, reads)

  defp blocks_in(args), do: for({_key, _value} = block <- List.flatten(args), do: block)

  # Each of `value`'s items (or `value` alone) as an expression in `env`.
  defp each(value, env, reads),
    do:
      Enum.reduce(List.wrap(value), reads, fn item, reads ->
        item |> expr(env, reads) |> elem(1)
      end)

  # A call's arguments, in order; a keyword list of blocks (`do`, `else`, ...) is blocks.
  defp arguments(args, env, reads) do
    Enum.reduce(args, {env, reads}, fn arg, {env, reads} ->
      if blocks?(arg), do: {env, blocks(arg, env, reads)}, else: expr(arg, env, reads)
    end)
  end

  # `for` and `with`: generators (`<-`) and filters pass their bindings to what follows
  # and to the `do` block; nothing leaves the form. `with`'s `else` and `for`'s options
  # see only the bindings from before it.
  defp comprehension(args, outer, env, reads) do
    {_env, reads} =
      Enum.reduce(args, {env, reads}, fn
        {:<-, _meta, [pattern, source]}, {env, reads} ->
          generator(pattern, source, env, reads)

        {:<<>>, _meta, _segments} = arg, {env, reads} ->
          bitstring_generator(arg, env, reads)

        arg, {env, reads} ->
          if keywords?(arg),
            do: {env, comprehension_blocks(arg, outer, env, reads)},
            else: expr(arg, env, reads)
      end)

    reads
  end

  # A `<<>>` whose last segment is a `<-` is a generator, whatever its segment count: the
  # `<-` holds that last segment, so the pattern is every segment, read in order (a size
  # may use an earlier one). Any other `<<>>` is a filter.
  defp bitstring_generator({:<<>>, meta, segments} = arg, env, reads) do
    case Enum.split(segments, -1) do
      {earlier, [{:<-, _m, [last, source]}]} ->
        generator({:<<>>, meta, earlier ++ [last]}, source, env, reads)

      _filter ->
        expr(arg, env, reads)
    end
  end

  defp generator(pattern, source, env, reads) do
    {_env, reads} = expr(source, env, reads)
    clause_head([pattern], env, reads)
  end

  defp comprehension_blocks(pairs, outer, env, reads) do
    Enum.reduce(pairs, reads, fn {key, value}, reads ->
      case keyword(key) do
        :do -> scoped(value, env, reads)
        :else -> scoped(value, outer, reads)
        _option -> value |> expr(outer, reads) |> elem(1)
      end
    end)
  end

  # `do`/`else`/`after`/`rescue`/`catch` blocks: each its own scope; a list of `->`
  # clauses is clauses, anything else a body.
  defp blocks(pairs, env, reads),
    do: Enum.reduce(pairs, reads, fn {_key, value}, reads -> scoped(value, env, reads) end)

  defp scoped(value, env, reads) do
    if clauses?(value),
      do: clauses(value, env, reads),
      else: value |> expr(env, reads) |> elem(1)
  end

  defp clauses(clauses, env, reads) do
    Enum.reduce(clauses, reads, fn {:->, _meta, [args, body]}, reads ->
      {cenv, reads} = clause_head(args, env, reads)
      body |> expr(cenv, reads) |> elem(1)
    end)
  end

  defp clause_head([{:when, _meta, parts}], env, reads) do
    {patterns, [guard]} = Enum.split(parts, -1)
    {env, reads} = patterns(patterns, env, reads)
    {_env, reads} = expr(guard, env, reads)
    {env, reads}
  end

  defp clause_head(patterns, env, reads), do: patterns(patterns, env, reads)

  defp patterns(patterns, env, reads),
    do: Enum.reduce(patterns, {env, reads}, fn p, {env, reads} -> pattern(p, env, reads) end)

  # A pattern binds its variables (not `_`); a pinned one is a read, and so is a bitstring
  # segment's type and size (`size(n)`): its names are read, which errs toward unbound.
  defp pattern(pattern, env, reads) do
    pattern
    |> Macro.prewalk({env, reads}, fn
      {:^, _meta, [{name, _m, context}]}, {env, reads} when var?(name, context) ->
        {nil, {env, read(name, env, reads)}}

      {:@, _meta, _attribute}, acc ->
        {nil, acc}

      {:"::", _meta, [value, type]}, {env, reads} ->
        {_env, reads} = expr(type, env, reads)
        {nil, pattern(value, env, reads)}

      {name, _meta, context} = var, {env, reads} when var?(name, context) ->
        {var, {MapSet.put(env, name), reads}}

      other, acc ->
        {other, acc}
    end)
    |> elem(1)
  end

  defp unquotes(args, env, reads) do
    args
    |> Macro.prewalk(reads, fn
      {unquote, _meta, [value]}, reads when unquote in [:unquote, :unquote_splicing] ->
        {nil, value |> expr(env, reads) |> elem(1)}

      other, reads ->
        {other, reads}
    end)
    |> elem(1)
  end

  # `_` is bound and read like any name: `names` never holds it.
  defp read(name, env, reads),
    do: if(MapSet.member?(env, name), do: reads, else: MapSet.put(reads, name))

  defp blocks?(arg),
    do: keywords?(arg) and Enum.all?(arg, fn {key, _v} -> keyword(key) in @block_keys end)

  defp keywords?([_ | _] = list), do: Enum.all?(list, &match?({_key, _value}, &1))
  defp keywords?(_other), do: false

  # A block of clauses: Sourceror gives a list of `->` only there.
  defp clauses?([{:->, _meta, [_args, _body]} | _]), do: true
  defp clauses?(_other), do: false

  # A keyword key, as Sourceror wraps it; an interpolated one is no block key.
  defp keyword({:__block__, _meta, [key]}), do: key
  defp keyword(_key), do: nil
end
