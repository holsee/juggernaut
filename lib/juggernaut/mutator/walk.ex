defmodule Juggernaut.Mutator.Walk do
  @moduledoc """
  Walks one function clause (or one compile-time module-body expression) and lists its
  sites: every node an operator may be offered, with its AST path and its
  `Juggernaut.Mutator.Context`.

  Paths are child indices from the clause node, numbered as `Sourceror.Zipper` numbers
  children (design notes §6): a call with an atom head numbers its arguments, a remote call
  its head first, a two-element tuple both elements, a list its elements. A literal is
  wrapped in a `:__block__`, so a path into one has one more step. Paths are built
  reversed; `Juggernaut.Mutator` reverses the ones it keeps.

  What is never walked: `quote` blocks, module attribute reads, function captures by
  name (`&Mod.fun/2`), the positional argument of `&1`, keyword keys, struct names,
  remote call heads, sigil contents, bitstring segment types and pinned variables, nor
  the grammar of an `Ecto.Query` macro (`Juggernaut.Mutator.EctoGrammar`): its
  bindings, binding lists, join qualifier and clause, option and ordering keys. A
  call routed `:skip` is not walked at all, nor is what is piped into it; a call routed raw
  keeps its node but not the listed arguments (`Juggernaut.Routing`). A piped call routed
  raw walks the value piped in (position 0) unless 0 is listed: an entry without positions
  keeps only the arguments in its brackets.
  """

  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Calls
  alias Juggernaut.Mutator.Context
  alias Juggernaut.Mutator.EctoGrammar
  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Mutator.Tails

  @type site :: {Macro.t(), [non_neg_integer()], Context.t()}
  @type route :: {:walk | :skip | {:raw, :all | [non_neg_integer()]}, term()}
  @type env :: %{route: (Calls.call(), Context.t() -> route())}
  @type result :: {[site()], [term()]}

  @control [:case, :cond, :receive, :try, :with, :for, :if, :unless]
  @directives [:alias, :import, :require, :use]
  @block_keys [:do, :else, :after, :rescue, :catch]

  @doc """
  The sites of one clause, in walk order, and the routing entries that decided a call in
  it. The clause node itself is the first site (path `[]`).
  """
  @spec clause(ModuleScan.clause(), Context.t(), env()) :: result()
  def clause(%{node: {_kind, _meta, [head | rest]} = node}, %Context{} = ctx, env) do
    acc = offer(node, [], ctx, [])
    acc = head(head, [0], ctx, env, acc)
    acc = body(rest, [1], %{ctx | position: :runtime}, env, acc)
    split(acc)
  end

  @doc "The sites of one module-body expression (they run at compile time)."
  @spec compile_time(Macro.t(), Context.t(), env()) :: result()
  def compile_time({:@, _meta, [{_name, _m, [value]}]}, ctx, env),
    do: value |> walk([0, 0, 0], ctx, env, []) |> split()

  def compile_time(node, ctx, env), do: node |> walk([], ctx, env, []) |> split()

  defp split(acc) do
    {routes, sites} = acc |> Enum.reverse() |> Enum.split_with(&match?({:route, _entry}, &1))
    {sites, Enum.map(routes, fn {:route, entry} -> entry end)}
  end

  # Heads and bodies --------------------------------------------------------------------

  defp head({:when, _meta, [call, guard]} = node, rev, ctx, env, acc) do
    acc = offer(node, rev, %{ctx | position: :guard}, acc)
    acc = head_args(call, [0 | rev], ctx, env, acc)
    walk(guard, [1 | rev], %{ctx | position: :guard}, env, acc)
  end

  defp head(call, rev, ctx, env, acc), do: head_args(call, rev, ctx, env, acc)

  defp head_args({_name, _meta, args}, rev, ctx, env, acc) when is_list(args) do
    patterns = Enum.map(args, &default_pattern/1)
    pctx = %{ctx | position: :pattern, pattern: :def, repeated: repeated(patterns)}

    args
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {{:\\, _meta, [pattern, default]}, i}, acc ->
        acc = pattern(pattern, [0, i | rev], %{pctx | pattern_root?: true}, env, acc)
        walk(default, [1, i | rev], ctx, env, acc)

      {pattern, i}, acc ->
        pattern(pattern, [i | rev], %{pctx | pattern_root?: true}, env, acc)
    end)
  end

  defp head_args(_call, _rev, _ctx, _env, acc), do: acc

  defp default_pattern({:\\, _meta, [pattern, _default]}), do: pattern
  defp default_pattern(pattern), do: pattern

  defp body([opts], rev, ctx, env, acc) when is_list(opts) do
    opts
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {{key, value}, j}, acc ->
      block_value(keyword(key), value, [1, j | rev], ctx, env, acc)
    end)
  end

  defp body(_rest, _rev, _ctx, _env, acc), do: acc

  defp block_value(:do, value, rev, ctx, env, acc),
    do: walk(value, rev, %{ctx | tail?: true}, env, acc)

  defp block_value(:rescue, value, rev, ctx, env, acc),
    do: arrows(value, rev, ctx, env, acc, {:rescue, true})

  defp block_value(key, value, rev, ctx, env, acc) when key in [:else, :catch],
    do: arrows(value, rev, ctx, env, acc, {:pattern, true})

  defp block_value(_key, value, rev, ctx, env, acc), do: walk(value, rev, ctx, env, acc)

  # Expressions -------------------------------------------------------------------------

  defp walk({form, _meta, _args}, _rev, _ctx, _env, acc) when form in [:quote | @directives],
    do: acc

  # A module attribute read is a value (a return path, say) but has nothing inside to walk.
  defp walk({:@, _meta, _args} = node, rev, ctx, _env, acc), do: offer(node, rev, ctx, acc)

  # Ecto evaluates a pinned expression as Elixir, not as the query language, so the
  # `Ecto.Query.API` grammar is not skipped under a pin (review-0.6.0-d R2).
  defp walk({:^, _meta, [_value]} = node, rev, %Context{ecto_query?: true} = ctx, env, acc),
    do: walk(node, rev, %{ctx | ecto_query?: false}, env, acc)

  defp walk({:&, _meta, [arg]}, rev, ctx, env, acc), do: capture(arg, rev, ctx, env, acc)

  defp walk({:=, _meta, [left, right]}, rev, ctx, env, acc),
    do: match(left, right, rev, ctx, env, acc)

  defp walk({:|>, _meta, [_left, _right]} = node, rev, ctx, env, acc),
    do: pipe(node, rev, ctx, env, acc)

  defp walk({:fn, _meta, clauses}, rev, ctx, env, acc) when is_list(clauses),
    do: fun(clauses, rev, ctx, env, acc)

  defp walk({form, _meta, [_ | _]} = node, rev, ctx, env, acc) when form in @control,
    do: control(node, rev, ctx, env, acc)

  defp walk({:__block__, _meta, _args} = node, rev, ctx, env, acc),
    do: block(node, rev, ctx, env, acc)

  defp walk(node, rev, ctx, env, acc), do: data(node, rev, ctx, env, acc)

  defp capture(arg, rev, ctx, env, acc) do
    if capture_ref?(arg),
      do: acc,
      else: walk(arg, [0 | rev], %{Context.child(ctx) | capture?: true}, env, acc)
  end

  defp match(left, right, rev, ctx, env, acc) do
    pctx = %{
      Context.child(ctx)
      | position: :pattern,
        pattern: :match,
        pattern_root?: true,
        repeated: repeated([left])
    }

    acc = pattern(left, [0 | rev], pctx, env, acc)
    walk(right, [1 | rev], Context.child(ctx), env, acc)
  end

  defp fun(clauses, rev, ctx, env, acc) do
    bodies = for {:->, _m, [_args, body]} <- clauses, do: body
    fctx = %{Context.child(ctx) | unit?: Tails.unit?(bodies)}
    arrows(clauses, rev, fctx, env, acc, {:pattern, true})
  end

  # Literal containers and aliases.
  defp data({:<<>>, _meta, parts} = node, rev, ctx, env, acc) when is_list(parts) do
    acc = offer(node, rev, ctx, acc)
    parts(parts, rev, Context.child(ctx), env, acc)
  end

  defp data({:%, _meta, [_name, map]}, rev, ctx, env, acc),
    do: map_items(map, [1 | rev], %{Context.child(ctx) | struct?: true}, env, acc)

  defp data({:%{}, _meta, items} = node, rev, ctx, env, acc) when is_list(items) do
    acc = offer(node, rev, ctx, acc)
    map_items(node, rev, Context.child(ctx), env, acc)
  end

  defp data({:{}, _meta, elements} = node, rev, ctx, env, acc) when is_list(elements) do
    acc = offer(node, rev, ctx, acc)
    elements(elements, rev, Context.child(ctx), env, acc)
  end

  defp data({:__aliases__, _meta, _segments} = node, rev, ctx, _env, acc),
    do: offer(node, rev, ctx, acc)

  defp data(node, rev, ctx, env, acc), do: call_like(node, rev, ctx, env, acc)

  # Calls of every form, sigils and variables.
  defp call_like({{:., _dot, [target]}, _meta, args}, rev, ctx, env, acc) when is_list(args),
    do: dynamic(target, [0, 0 | rev], args, rev, ctx, env, acc)

  defp call_like({{:., _dot, [target, fun]}, _meta, args} = node, rev, ctx, env, acc)
       when is_atom(fun) and is_list(args),
       do: remote(node, target, args, rev, ctx, env, acc)

  defp call_like({name, _meta, args} = node, rev, ctx, env, acc)
       when is_atom(name) and is_list(args) do
    if sigil?(name), do: offer(node, rev, ctx, acc), else: call(node, rev, ctx, env, acc)
  end

  defp call_like({name, _meta, context} = node, rev, ctx, _env, acc)
       when is_atom(name) and is_atom(context),
       do: offer(node, rev, ctx, acc)

  defp call_like({{_, _, _} = form, _meta, args}, rev, ctx, env, acc) when is_list(args),
    do: dynamic(form, [0 | rev], args, rev, ctx, env, acc)

  defp call_like(node, rev, ctx, env, acc), do: other(node, rev, ctx, env, acc)

  defp other({left, right}, rev, ctx, env, acc), do: pair(left, right, rev, ctx, env, acc)

  defp other([{:->, _meta, _args} | _rest] = clauses, rev, ctx, env, acc),
    do: arrows(clauses, rev, ctx, env, acc, {:pattern, ctx.tail?})

  defp other(list, rev, ctx, env, acc) when is_list(list), do: elements(list, rev, ctx, env, acc)
  defp other(_leaf, _rev, _ctx, _env, acc), do: acc

  # A remote call on an alias or Erlang module is a call; on anything else (`map.key`,
  # `mod.fun()`) its target is walked as an expression.
  defp remote(node, target, args, rev, ctx, env, acc) do
    case Calls.target_module(target, ctx) do
      {:ok, _module} ->
        call(node, rev, ctx, env, acc)

      :error ->
        acc = offer(node, rev, ctx, acc)
        dynamic(target, [0, 0 | rev], args, rev, ctx, env, acc)
    end
  end

  # `f.(x)`, `mod.fun(x)` with a computed target, `unquote(f)(x)`: the target (at
  # `target_rev`), then the arguments, which follow the call head.
  defp dynamic(target, target_rev, args, rev, ctx, env, acc) do
    acc = walk(target, target_rev, Context.child(ctx), env, acc)
    args(args, rev, Context.child(ctx), env, acc, %{shift: 1, offset: 0, raw: [], call: nil})
  end

  defp capture_ref?({:/, _meta, [_fun, _arity]}), do: true
  defp capture_ref?(arg), do: is_integer(arg) or AST.literal?(arg, &is_integer/1)

  defp sigil?(name), do: String.starts_with?(Atom.to_string(name), "sigil_")

  defp block({:__block__, _meta, [value]} = node, rev, ctx, env, acc) when not is_tuple(value) do
    acc = offer(node, rev, ctx, acc)

    if is_list(value),
      do: elements(value, [0 | rev], Context.child(ctx), env, acc),
      else: acc
  end

  defp block({:__block__, _meta, [{left, right}]} = node, rev, ctx, env, acc) do
    acc = offer(node, rev, ctx, acc)
    cctx = Context.child(ctx)
    acc = walk(left, [0, 0 | rev], cctx, env, acc)
    walk(right, [1, 0 | rev], cctx, env, acc)
  end

  # A block of one expression is that expression in parentheses: it is still the body of
  # a capture (`&(not ok?(&1))`), so that replacing it keeps checking its placeholders.
  defp block({:__block__, _meta, exprs}, rev, ctx, env, acc) do
    last = length(exprs) - 1

    exprs
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {expr, i}, acc ->
      cctx = %{
        Context.child(ctx)
        | tail?: ctx.tail? and i == last,
          capture?: ctx.capture? and last == 0
      }

      walk(expr, [i | rev], cctx, env, acc)
    end)
  end

  defp elements(list, rev, ctx, env, acc) do
    list
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {element, i}, acc -> walk(element, [i | rev], ctx, env, acc) end)
  end

  defp pair(left, right, rev, ctx, env, acc) do
    acc =
      if keyword_key?(left),
        do: key(left, [0 | rev], ctx, acc),
        else: walk(left, [0 | rev], ctx, env, acc)

    walk(right, [1 | rev], Context.child(ctx), env, acc)
  end

  # A keyword key is a site of its own (Mutare mutates option and map keys as atoms),
  # except a block key (`do:`, `else:`, ...) and a struct's field.
  defp key({:__block__, _meta, [name]} = node, rev, ctx, acc) do
    if name in @block_keys or ctx.struct?,
      do: acc,
      else: offer(node, rev, %{Context.child(ctx) | key?: true}, acc)
  end

  defp map_items({:%{}, _meta, items}, rev, ctx, env, acc) do
    items
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {{:|, _m, [base, updates]}, i}, acc ->
        acc = walk(base, [0, i | rev], ctx, env, acc)
        walk(updates, [1, i | rev], ctx, env, acc)

      {item, i}, acc ->
        walk(item, [i | rev], ctx, env, acc)
    end)
  end

  defp map_items(other, rev, ctx, env, acc), do: walk(other, rev, ctx, env, acc)

  defp parts(parts, rev, ctx, env, acc) do
    parts
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {part, i}, acc -> part(part, [i | rev], ctx, env, acc) end)
  end

  defp part(
         {:"::", _meta, [{{:., _dot, [Kernel, :to_string]}, _m, [expr]}, _type]},
         rev,
         ctx,
         env,
         acc
       ),
       do: walk(expr, [1, 0 | rev], ctx, env, acc)

  defp part({:"::", _meta, [value, _type]} = node, rev, ctx, env, acc) do
    acc = offer(node, rev, ctx, acc)
    walk(value, [0 | rev], ctx, env, acc)
  end

  defp part(part, rev, ctx, env, acc), do: walk(part, rev, ctx, env, acc)

  # Calls and pipes -----------------------------------------------------------------------

  defp call(node, rev, ctx, env, acc) do
    case route(node, ctx, env, acc) do
      {:skip, _call, acc} ->
        acc

      {raw, call, acc} ->
        acc = offer(node, rev, ctx, acc)
        opts = %{shift: shift(node), offset: 0, raw: raw, call: call || operator(node)}
        cctx = %{Context.child(ctx) | negated?: negation?(node)}
        args(call_args(node), rev, cctx, env, acc, opts, ctx)
    end
  end

  defp negation?({:-, _meta, [_operand]}), do: true
  defp negation?(_node), do: false

  defp pipe({:|>, _meta, [left, right]} = node, rev, ctx, env, acc) do
    case route(node, ctx, env, acc) do
      {:skip, _call, acc} ->
        acc

      {raw, call, acc} ->
        acc = offer(node, rev, ctx, acc)
        cctx = Context.child(ctx)
        acc = if piped_raw?(raw), do: acc, else: walk(left, [0 | rev], cctx, env, acc)
        stage(right, [1 | rev], cctx, env, acc, %{raw: raw, call: call}, ctx)
    end
  end

  defp stage(node, rev, ctx, env, acc, %{call: nil}, _parent), do: walk(node, rev, ctx, env, acc)

  defp stage(node, rev, ctx, env, acc, %{raw: raw, call: call}, parent) do
    acc = offer(node, rev, %{ctx | pipe_stage?: true}, acc)
    opts = %{shift: shift(node), offset: 1, raw: raw, call: call}
    args(call_args(node), rev, ctx, env, acc, opts, parent)
  end

  # The routing of a call, and `acc` with a `{:route, entry}` marker when an entry decided
  # it (so unused routes can be reported).
  defp route(node, ctx, env, acc) do
    with {:ok, call} <- Calls.resolve(node, ctx),
         {decision, entry} <- env.route.(call, ctx) do
      acc = if entry, do: [{:route, entry} | acc], else: acc
      {raw_positions(decision), call, acc}
    else
      :error -> {[], nil, acc}
    end
  end

  # Operators are not calls; `in` is remembered so that its right operand in a guard is
  # known (`in_rhs?`).
  defp operator({:in, _meta, [_left, _right]}), do: :in
  defp operator(_node), do: nil

  defp raw_positions(:walk), do: []
  defp raw_positions(:skip), do: :skip
  defp raw_positions({:raw, positions}), do: positions

  # The value piped into a raw call (position 0) is kept as written only when its entry
  # lists 0: an entry without positions keeps the arguments in the call's brackets.
  defp piped_raw?(positions), do: is_list(positions) and 0 in positions

  defp raw?(:all, _index), do: true
  defp raw?(positions, index), do: index in positions

  defp shift({{:., _dot, _target}, _meta, _args}), do: 1
  defp shift(_node), do: 0

  defp call_args({_head, _meta, args}) when is_list(args), do: args
  defp call_args(_node), do: []

  defp args(args, rev, ctx, env, acc, opts, parent \\ nil) do
    args
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {arg, i}, acc ->
      position = i + opts.offset

      if raw?(opts.raw, position) do
        acc
      else
        shape = EctoGrammar.shape(opts.call, position, ctx)
        actx = arg_ctx(ctx, opts.call, position, parent)

        actx = %{
          actx
          | ecto_query?: actx.ecto_query? or EctoGrammar.query?(opts.call, position, ctx)
        }

        grammar(shape, arg, [i + opts.shift | rev], actx, env, acc)
      end
    end)
  end

  # An argument of an Ecto query macro: its grammar is never offered (`EctoGrammar`).
  defp grammar(:expr, arg, rev, ctx, env, acc), do: walk(arg, rev, ctx, env, acc)
  defp grammar(:skip, _arg, _rev, _ctx, _env, acc), do: acc

  defp grammar(:binding, {:in, _meta, [_binding, source]}, rev, ctx, env, acc),
    do: walk(source, [1 | rev], Context.child(ctx), env, acc)

  defp grammar(:binding, arg, rev, ctx, env, acc), do: walk(arg, rev, ctx, env, acc)

  # A keyword list whose keys are grammar; any other shape is a bug, not code to walk.
  # juggernaut:ignore[conditional] EctoGrammar gives no other shape: the guard only makes a
  # wrong one fail loudly instead of walking its keys as code
  defp grammar(shape, arg, rev, ctx, env, acc) when shape in [:options, :update, :clauses] do
    case keywords(arg, rev) do
      {:ok, items, rev} ->
        items
        |> Enum.with_index()
        |> Enum.reduce(acc, fn {item, i}, acc ->
          grammar_item(shape, item, [i | rev], ctx, env, acc)
        end)

      :error ->
        walk(arg, rev, ctx, env, acc)
    end
  end

  # A keyword's key is grammar, even one built by interpolation, and its value has the
  # shape its key gives. Sourceror wraps a literal 2-tuple, so a bare one is a keyword.
  defp grammar_item(shape, {key, value}, rev, ctx, env, acc) do
    value_shape = EctoGrammar.value(shape, keyword(key))
    grammar(value_shape, value, [1 | rev], Context.child(ctx), env, acc)
  end

  defp grammar_item(_shape, item, rev, ctx, env, acc), do: walk(item, rev, ctx, env, acc)

  # The items of a list written bare (the last argument's keywords) or in brackets.
  defp keywords(list, rev) when is_list(list), do: {:ok, list, rev}
  defp keywords({:__block__, _meta, [list]}, rev) when is_list(list), do: {:ok, list, [0 | rev]}
  defp keywords(_arg, _rev), do: :error

  defp arg_ctx(ctx, nil, _position, _parent), do: ctx

  defp arg_ctx(ctx, %{module: Kernel, fun: :match?, arity: 2}, 0, _parent),
    do: %{ctx | match_pattern?: true}

  defp arg_ctx(ctx, :in, 1, %Context{position: :guard}), do: %{ctx | in_rhs?: true}
  defp arg_ctx(ctx, :in, _position, _parent), do: ctx

  defp arg_ctx(ctx, call, position, _parent),
    do: %{ctx | timeout?: Calls.timeout_arg?(call, position)}

  # Control forms -------------------------------------------------------------------------

  defp control({form, _meta, [_condition, opts]} = node, rev, ctx, env, acc)
       when form in [:if, :unless] and is_list(opts),
       do: conditional(node, rev, ctx, env, acc)

  defp control({:case, _meta, [subject, opts]}, rev, ctx, env, acc) when is_list(opts) do
    acc = walk(subject, [0 | rev], Context.child(ctx), env, acc)
    arrow_branches(opts, [1 | rev], ctx, env, acc, %{do: :pattern})
  end

  # `x |> case do ... end` (the subject is the piped value), `cond` and `receive`.
  defp control({form, _meta, [opts]}, rev, ctx, env, acc)
       when form in [:case, :cond, :receive] and is_list(opts),
       do: arrow_branches(opts, [0 | rev], ctx, env, acc, modes(form))

  defp control({:try, _meta, [opts]}, rev, ctx, env, acc) when is_list(opts),
    do: try_form(opts, rev, ctx, env, acc)

  defp control({form, _meta, [_ | _] = args}, rev, ctx, env, acc) when form in [:with, :for],
    do: generator_form(form, args, rev, ctx, env, acc)

  defp control(node, rev, ctx, env, acc), do: call(node, rev, ctx, env, acc)

  defp modes(:case), do: %{do: :pattern}
  defp modes(:cond), do: %{do: :cond}
  defp modes(:receive), do: %{do: :pattern, after: :after}

  defp conditional({_form, _meta, [condition, opts]} = node, rev, ctx, env, acc) do
    acc = offer(node, rev, %{ctx | tail?: false}, acc)
    acc = walk(condition, [0 | rev], %{Context.child(ctx) | condition?: true}, env, acc)

    branches(opts, [1 | rev], ctx, env, acc, fn _key, value, rev, bctx, acc ->
      walk(value, rev, bctx, env, acc)
    end)
  end

  defp try_form(opts, rev, ctx, env, acc) do
    has_else? = Tails.values(opts, :else) != []

    branches(opts, [0 | rev], ctx, env, acc, fn key, value, rev, bctx, acc ->
      tail? = bctx.tail? and try_tail?(key, has_else?)
      try_branch(key, value, rev, %{bctx | tail?: tail?}, env, acc)
    end)
  end

  # `with` keeps the tail through its `do` and `else`; a `for` is never a return path.
  defp generator_form(form, args, rev, ctx, env, acc) do
    {clauses, [opts]} = Enum.split(args, -1)
    acc = generators(form, clauses, rev, Context.child(ctx), env, acc)

    if form == :with,
      do: arrow_branches(opts, [length(clauses) | rev], ctx, env, acc, %{else: :pattern}),
      else: arrow_branches(opts, [length(clauses) | rev], Context.child(ctx), env, acc, %{})
  end

  defp try_tail?(:do, has_else?), do: not has_else?
  defp try_tail?(:after, _has_else?), do: false
  defp try_tail?(_key, _has_else?), do: true

  defp try_branch(:do, value, rev, ctx, env, acc), do: walk(value, rev, ctx, env, acc)
  defp try_branch(:after, value, rev, ctx, env, acc), do: walk(value, rev, ctx, env, acc)

  defp try_branch(:rescue, value, rev, ctx, env, acc),
    do: arrows(value, rev, ctx, env, acc, {:rescue, ctx.tail?})

  defp try_branch(_key, value, rev, ctx, env, acc),
    do: arrows(value, rev, ctx, env, acc, {:pattern, ctx.tail?})

  defp branches(opts, rev, ctx, env, acc, fun) when is_list(opts) do
    opts
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {{key, value}, j}, acc ->
        bctx = %{Context.child(ctx) | tail?: ctx.tail?}
        fun.(keyword(key), value, [1, j | rev], bctx, acc)

      {other, j}, acc ->
        walk(other, [j | rev], Context.child(ctx), env, acc)
    end)
  end

  defp branches(other, rev, ctx, env, acc, _fun),
    do: walk(other, rev, Context.child(ctx), env, acc)

  defp arrow_branches(opts, rev, ctx, env, acc, modes) do
    branches(opts, rev, ctx, env, acc, fn key, value, rev, bctx, acc ->
      case Map.fetch(modes, key) do
        {:ok, mode} -> arrows(value, rev, bctx, env, acc, {mode, bctx.tail?})
        :error -> walk(value, rev, %{bctx | tail?: key == :do and bctx.tail?}, env, acc)
      end
    end)
  end

  defp generators(form, clauses, rev, ctx, env, acc) do
    last = length(clauses) - 1

    clauses
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {{:<-, _meta, [left, right]}, i}, acc ->
        acc = generator_left(left, [0, i | rev], ctx, env, acc)
        walk(right, [1, i | rev], ctx, env, acc)

      {{:<<>>, _meta, _parts}, _i}, acc ->
        acc

      {expr, i}, acc ->
        filter_or_options(form == :for and i == last, expr, [i | rev], ctx, env, acc)
    end)
  end

  defp filter_or_options(last_of_for?, expr, rev, ctx, env, acc) do
    case last_of_for? and options(expr, rev) do
      {:ok, values} ->
        Enum.reduce(values, acc, fn {value, vrev}, acc ->
          walk(value, vrev, Context.child(ctx), env, acc)
        end)

      _filter ->
        walk(expr, rev, ctx, env, acc)
    end
  end

  # The last clause of a `for` before its `do` block, when it is a keyword list, is its
  # options (`for x <- xs, reduce: 0 do`, `[reduce: 0]` or `[{:reduce, 0}]`), as `for`
  # reads them: the keys are the form's syntax, and any other key does not compile
  # (HOL-382), so only the values are walked. An earlier keyword list is a filter.
  # Written with `do:`, the options are among the form's branches instead; `with` takes
  # none. Sourceror wraps every two-element tuple but a keyword pair, so a pair is an
  # option, and so is a wrapped tuple whose first element is an atom.
  defp options(expr, rev) do
    with {:ok, [_ | _] = list, rev} <- keywords(expr, rev) do
      values = list |> Enum.with_index() |> Enum.map(fn {item, j} -> option(item, [j | rev]) end)
      if Enum.all?(values), do: {:ok, values}, else: :error
    end
  end

  defp option({_key, value}, rev), do: {value, [1 | rev]}

  defp option({:__block__, _meta, [{{:__block__, _m, [key]}, value}]}, rev) when is_atom(key),
    do: {value, [1, 0 | rev]}

  defp option(_item, _rev), do: nil

  defp generator_left({:when, _meta, [left, guard]} = node, rev, ctx, env, acc) do
    acc = offer(node, rev, %{ctx | position: :guard}, acc)
    acc = generator_left(left, [0 | rev], ctx, env, acc)
    walk(guard, [1 | rev], %{ctx | position: :guard}, env, acc)
  end

  defp generator_left(left, rev, ctx, env, acc) do
    pctx = %{
      ctx
      | position: :pattern,
        pattern: :clause,
        pattern_root?: true,
        repeated: repeated([left])
    }

    pattern(left, rev, pctx, env, acc)
  end

  # `->` clauses --------------------------------------------------------------------------

  defp arrows(clauses, rev, ctx, env, acc, {mode, tail?}) when is_list(clauses) do
    count = Enum.count(clauses, &match?({:->, _meta, _args}, &1))

    clauses
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {{:->, _meta, [args, body]} = node, i}, acc ->
        crev = [i | rev]
        acc = arrow_args(mode, node, args, crev, %{ctx | fun_clauses: count}, env, acc)
        walk(body, [1 | crev], %{Context.child(ctx) | tail?: tail?}, env, acc)

      {other, i}, acc ->
        walk(other, [i | rev], Context.child(ctx), env, acc)
    end)
  end

  defp arrows(other, rev, ctx, env, acc, _mode), do: walk(other, rev, ctx, env, acc)

  defp arrow_args(:pattern, _node, args, rev, ctx, env, acc),
    do: clause_patterns(args, [0 | rev], Context.child(ctx), env, acc)

  defp arrow_args(:cond, _node, args, rev, ctx, env, acc) do
    cctx = %{Context.child(ctx) | condition?: true}
    elements(args, [0 | rev], cctx, env, acc)
  end

  defp arrow_args(:after, _node, args, rev, ctx, env, acc),
    do: elements(args, [0 | rev], Context.child(ctx), env, acc)

  defp arrow_args(:rescue, node, args, rev, ctx, _env, acc) do
    rctx = %{Context.child(ctx) | rescue?: true, fun_clauses: ctx.fun_clauses}
    acc = offer(node, rev, rctx, acc)

    args
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {arg, i}, acc -> offer(arg, [i, 0 | rev], rctx, acc) end)
  end

  defp clause_patterns([{:when, _meta, parts} = node], rev, ctx, env, acc) do
    {patterns, [guard]} = Enum.split(parts, -1)
    wrev = [0 | rev]

    acc =
      if length(patterns) == 1, do: offer(node, wrev, %{ctx | position: :guard}, acc), else: acc

    acc = patterns(patterns, wrev, ctx, env, acc)
    walk(guard, [length(patterns) | wrev], %{ctx | position: :guard}, env, acc)
  end

  defp clause_patterns(patterns, rev, ctx, env, acc), do: patterns(patterns, rev, ctx, env, acc)

  defp patterns(patterns, rev, ctx, env, acc) do
    pctx = %{
      ctx
      | position: :pattern,
        pattern: :clause,
        pattern_root?: true,
        repeated: repeated(patterns)
    }

    patterns
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {pattern, i}, acc -> pattern(pattern, [i | rev], pctx, env, acc) end)
  end

  # Patterns ------------------------------------------------------------------------------

  defp pattern({:^, _meta, _args}, _rev, _ctx, _env, acc), do: acc

  defp pattern(node, rev, ctx, env, acc) do
    acc = offer(node, rev, ctx, acc)
    pattern_children(node, rev, %{ctx | pattern_root?: false}, env, acc)
  end

  defp pattern_children({op, _meta, [left, right]}, rev, ctx, env, acc)
       when op in [:=, :<>, :|] do
    acc = pattern(left, [0 | rev], ctx, env, acc)
    pattern(right, [1 | rev], ctx, env, acc)
  end

  defp pattern_children({:__block__, _meta, [{left, right}]}, rev, ctx, env, acc) do
    acc = pattern(left, [0, 0 | rev], ctx, env, acc)
    pattern(right, [1, 0 | rev], ctx, env, acc)
  end

  defp pattern_children({:__block__, _meta, [list]}, rev, ctx, env, acc) when is_list(list),
    do: pattern_list(list, [0 | rev], ctx, env, acc)

  defp pattern_children({:{}, _meta, elements}, rev, ctx, env, acc) when is_list(elements),
    do: pattern_list(elements, rev, ctx, env, acc)

  defp pattern_children({:%, _meta, [_name, map]}, rev, ctx, env, acc),
    do: pattern_children(map, [1 | rev], ctx, env, acc)

  defp pattern_children({:%{}, _meta, items}, rev, ctx, env, acc) when is_list(items),
    do: pattern_list(items, rev, ctx, env, acc)

  defp pattern_children({:<<>>, meta, segments}, rev, ctx, env, acc) when is_list(segments) do
    if Keyword.has_key?(meta, :delimiter),
      do: acc,
      else: pattern_segments(segments, rev, ctx, env, acc)
  end

  defp pattern_children(_node, _rev, _ctx, _env, acc), do: acc

  defp pattern_list(list, rev, ctx, env, acc) do
    list
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {{_key, value}, i}, acc ->
        pattern(value, [1, i | rev], ctx, env, acc)

      {element, i}, acc ->
        pattern(element, [i | rev], ctx, env, acc)
    end)
  end

  defp pattern_segments(segments, rev, ctx, env, acc) do
    segments
    |> Enum.with_index()
    |> Enum.reduce(acc, fn
      {{:"::", _meta, [value, _type]}, i}, acc -> pattern(value, [0, i | rev], ctx, env, acc)
      {value, i}, acc -> pattern(value, [i | rev], ctx, env, acc)
    end)
  end

  # Helpers -------------------------------------------------------------------------------

  defp offer(node, rev, ctx, acc), do: [{node, rev, ctx} | acc]

  defp keyword({:__block__, _meta, [key]}) when is_atom(key), do: key
  defp keyword(_key), do: nil

  # A keyword key (`a: 1`, `do: x`) or a `do ... end` block key; its key is never walked
  # as a value. An atom key written with `=>` (`nil => x`, `:a => x`) is an ordinary value.
  defp keyword_key?({:__block__, meta, [key]}) when is_atom(key),
    do: meta[:format] == :keyword or key in @block_keys

  defp keyword_key?(_node), do: false

  @doc "Variable names bound more than once across `patterns` (pins and `_` names excluded)."
  @spec repeated([Macro.t()]) :: MapSet.t(atom())
  def repeated(patterns) do
    patterns
    |> Enum.flat_map(&bound/1)
    |> Enum.frequencies()
    |> Enum.flat_map(fn {name, count} -> if count > 1, do: [name], else: [] end)
    |> MapSet.new()
  end

  defp bound({:^, _meta, _args}), do: []
  defp bound({:@, _meta, _args}), do: []

  defp bound({name, _meta, context} = node) when is_atom(name) and is_atom(context) do
    if AST.named_var?(node), do: [name], else: []
  end

  defp bound({_form, _meta, args}) when is_list(args), do: Enum.flat_map(args, &bound/1)
  defp bound({left, right}), do: bound(left) ++ bound(right)
  defp bound(list) when is_list(list), do: Enum.flat_map(list, &bound/1)
  defp bound(_other), do: []
end
