defmodule Juggernaut.Mutator.ModuleScan do
  @moduledoc """
  Finds the modules of a parsed file and what the walk needs to know about each one:
  its aliases, imports, local functions, whether it is a `GenServer`, its function
  clauses in source order, the module-body expressions that run at compile time, and its
  `context`: what a function's behaviour may depend on besides its own clauses (`use`,
  `import`, `alias`, attributes, `defstruct`), which `Juggernaut.Cache.Footprint` hashes
  with each function. It is every module-body expression but those read as a function
  clause or a nested module, each hashed as itself, and the documentation attributes
  (`documentation`). A function with a computed name (`def unquote(name)(x)`) is read as no
  clause or a wrong one, and a module with no plain name (`defmodule :my_mod`, `defimpl P,
  for: [A, B]`) as no module, so they are context (HOL-610).

  A nested `defmodule` is a module of its own, named inside its parent. `defimpl` is
  named `Protocol.Target`. Clause indices count every `def`, `defp`, `defmacro` and
  `defmacrop` of one name and arity in source order, bodiless heads included
  (design notes §6).
  """

  alias Juggernaut.Mutator.AST

  @defs [:def, :defp, :defmacro, :defmacrop]
  @directives [:alias, :import, :require, :use, :defstruct, :defexception, :defdelegate] ++
                [:defoverridable, :defguard, :defguardp, :defmodule, :defimpl, :defprotocol]
  @doc_attributes [:doc, :moduledoc, :typedoc, :spec, :type, :typep, :opaque, :callback] ++
                    [:macrocallback, :impl, :behaviour, :derive, :optional_callbacks]

  @type clause :: %{
          module: module(),
          kind: atom(),
          name: atom(),
          arity: arity(),
          index: non_neg_integer(),
          node: Macro.t(),
          impl?: boolean(),
          bodiless?: boolean(),
          first_line: pos_integer(),
          last_line: pos_integer()
        }

  @type info :: %{
          module: module(),
          aliases: %{[atom()] => module()},
          imports: [module()],
          locals: MapSet.t({atom(), arity()}),
          genserver?: boolean(),
          clauses: [clause()],
          compile_time: [Macro.t()],
          context: [Macro.t()],
          documentation: [Macro.t()]
        }

  @doc "The modules defined in `ast`, outermost first, in source order."
  @spec modules(Macro.t()) :: [info()]
  def modules(ast), do: ast |> collect(nil, %{}) |> Enum.reverse()

  @doc "The code of `ast` outside every module `modules/1` reads, unless nested in one."
  @spec outside(Macro.t()) :: [Macro.t()]
  def outside(ast), do: for(expr <- block(ast), nested(expr, nil, %{}) == [], do: expr)

  defp collect({:defmodule, _meta, [name, [{_do, body}]]}, parent, aliases) do
    case AST.alias_module(name, aliases, parent) do
      {:ok, module} -> scan(nest(parent, name, module), body, aliases)
      :error -> []
    end
  end

  defp collect({:defimpl, _meta, [protocol, opts | _rest] = args}, parent, aliases)
       when is_list(opts) do
    with {:ok, proto} <- AST.alias_module(protocol, aliases, parent),
         {:ok, target} <- impl_target(opts, aliases, parent),
         {:ok, body} <- do_body(List.last(args)) do
      scan(Module.concat(proto, target), body, aliases)
    else
      _error -> []
    end
  end

  defp collect(node, parent, aliases) do
    node
    |> children()
    |> Enum.reduce([], fn child, acc -> collect(child, parent, aliases) ++ acc end)
  end

  defp nest(nil, _name, module), do: module

  defp nest(parent, {:__aliases__, _meta, segments}, _module),
    do: Module.concat([parent | segments])

  defp nest(_parent, _name, module), do: module

  defp impl_target(opts, aliases, parent) do
    case Enum.find(opts, &keyword?(&1, :for)) do
      {_key, target} -> AST.alias_module(target, aliases, parent)
      nil when parent != nil -> {:ok, parent}
      nil -> :error
    end
  end

  defp do_body(opts) when is_list(opts) do
    case Enum.find(opts, &keyword?(&1, :do)) do
      {_key, body} -> {:ok, body}
      nil -> :error
    end
  end

  defp do_body(_opts), do: :error

  defp keyword?({key, _value}, name), do: AST.literal_value(key) == {:ok, name}
  defp keyword?(_pair, _name), do: false

  defp children({_form, _meta, args}) when is_list(args), do: args
  defp children({left, right}), do: [left, right]
  defp children(list) when is_list(list), do: list
  defp children(_node), do: []

  defp scan(module, body, outer_aliases) do
    exprs = block(body)
    aliases = Enum.reduce(exprs, outer_aliases, &alias_entry(&1, &2, module))
    nested = Enum.map(exprs, &{&1, nested(&1, module, aliases)})

    info = %{
      module: module,
      aliases: aliases,
      imports: Enum.flat_map(exprs, &import_entry(&1, aliases, module)),
      locals: MapSet.new(),
      genserver?: Enum.any?(exprs, &genserver?(&1, aliases, module)),
      clauses: [],
      compile_time: [],
      context: for({expr, []} <- nested, not context_excluded?(expr), do: expr),
      documentation: Enum.filter(exprs, &documentation?/1)
    }

    info = exprs |> Enum.reduce({info, false, %{}}, &body_entry/2) |> elem(0) |> finish()
    Enum.flat_map(nested, &elem(&1, 1)) ++ [info]
  end

  # The modules a module-body expression is read as: none for any other code.
  defp nested({form, _meta, _args} = node, module, aliases) when form in [:defmodule, :defimpl],
    do: collect(node, module, aliases)

  defp nested(_node, _module, _aliases), do: []

  defp finish(info) do
    clauses = Enum.reverse(info.clauses)
    locals = clauses |> Enum.flat_map(&arities/1) |> MapSet.new()
    %{info | clauses: clauses, locals: locals, compile_time: Enum.reverse(info.compile_time)}
  end

  @doc "The name and every arity of `clause`: one for each default argument it leaves out."
  @spec arities(clause()) :: [{atom(), arity()}]
  def arities(%{name: name, arity: arity, node: {_kind, _meta, [head | _rest]}}) do
    defaults = head |> head_args() |> Enum.count(&match?({:\\, _meta, _args}, &1))
    for n <- (arity - defaults)..arity//1, do: {name, n}
  end

  defp body_entry({:@, _meta, [{:impl, _m, [value]}]}, {info, _impl?, counts}),
    do: {info, AST.literal_value(value) != {:ok, false}, counts}

  defp body_entry({kind, _meta, [_head | _rest]} = node, {info, impl?, counts})
       when kind in @defs do
    case clause(info.module, node, impl?, counts) do
      {:ok, clause, counts} -> {%{info | clauses: [clause | info.clauses]}, false, counts}
      :error -> {info, false, counts}
    end
  end

  defp body_entry(node, {info, impl?, counts}) do
    if compile_time?(node) do
      {%{info | compile_time: [node | info.compile_time]}, impl?, counts}
    else
      {info, impl?, counts}
    end
  end

  defp compile_time?({:@, _meta, [{name, _m, args}]}) when is_atom(name),
    do: name not in @doc_attributes and is_list(args)

  defp compile_time?({form, _meta, _args}) when form in @directives, do: false
  defp compile_time?(_node), do: true

  # A clause is left out only when its functions are those its head names: `clause/4` reads
  # no clause in `def unquote(name)(x)`, and the wrong one in `def unquote(head)` and
  # `def f(unquote_splicing(args))`.
  defp context_excluded?({kind, _meta, [head | _rest]}) when kind in @defs do
    case head_call(head) do
      {:ok, :unquote, _args} -> false
      {:ok, _name, args} -> not Enum.any?(args, &match?({:unquote_splicing, _meta, _args}, &1))
      :error -> false
    end
  end

  defp context_excluded?(node), do: documentation?(node)

  defp documentation?({:@, _meta, [{name, _m, _args}]}), do: name in @doc_attributes
  defp documentation?(_node), do: false

  defp clause(module, {kind, meta, [head | rest]} = node, impl?, counts) do
    case head_call(head) do
      {:ok, name, args} ->
        arity = length(args)
        index = Map.get(counts, {name, arity}, 0)

        clause = %{
          module: module,
          kind: kind,
          name: name,
          arity: arity,
          index: index,
          node: node,
          impl?: impl?,
          bodiless?: rest == [],
          first_line: Keyword.get(meta, :line, 1),
          last_line: last_line(node, meta)
        }

        {:ok, clause, Map.put(counts, {name, arity}, index + 1)}

      :error ->
        :error
    end
  end

  defp last_line(node, meta) do
    case Sourceror.get_range(node) do
      %{end: end_pos} -> Keyword.fetch!(end_pos, :line)
      nil -> Keyword.get(meta, :line, 1)
    end
  end

  @doc "The name and arguments of a clause head (`f(a)`, `f(a) when g`), or `:error`."
  @spec head_call(Macro.t()) :: {:ok, atom(), [Macro.t()]} | :error
  def head_call({:when, _meta, [call, _guard]}), do: head_call(call)

  def head_call({name, _meta, args}) when is_atom(name) and (is_list(args) or is_nil(args)),
    do: {:ok, name, args || []}

  def head_call(_head), do: :error

  defp head_args(head) do
    case head_call(head) do
      {:ok, _name, args} -> args
      :error -> []
    end
  end

  defp block({:__block__, _meta, exprs} = node) do
    if AST.literal_value(node) == :error and Enum.all?(exprs, &is_tuple/1),
      do: exprs,
      else: [node]
  end

  defp block(node), do: [node]

  defp alias_entry({:alias, _meta, [target | opts]}, aliases, module) do
    as = opts |> List.flatten() |> Enum.find(&keyword?(&1, :as))

    target
    |> alias_targets(aliases, module)
    |> Enum.reduce(aliases, fn full, acc ->
      Map.put(acc, alias_key(as, full), full)
    end)
  end

  defp alias_entry(_node, aliases, _module), do: aliases

  defp alias_targets({{:., _meta, [base, :{}]}, _m, names}, aliases, module) do
    case AST.alias_module(base, aliases, module) do
      {:ok, base} ->
        for {:__aliases__, _meta, segments} <- names, do: Module.concat([base | segments])

      :error ->
        []
    end
  end

  defp alias_targets(target, aliases, module) do
    case AST.alias_module(target, aliases, module) do
      {:ok, full} -> [full]
      :error -> []
    end
  end

  defp alias_key({_key, {:__aliases__, _meta, segments}}, _full), do: segments

  defp alias_key(_as, full),
    do: [full |> Module.split() |> List.last() |> String.to_existing_atom()]

  defp import_entry({form, _meta, [target | _opts]}, aliases, module)
       when form in [:import, :use] do
    case AST.alias_module(target, aliases, module) do
      {:ok, imported} -> [imported]
      :error -> []
    end
  end

  defp import_entry(_node, _aliases, _module), do: []

  defp genserver?({:use, _meta, [target | _opts]}, aliases, module),
    do: AST.alias_module(target, aliases, module) == {:ok, GenServer}

  defp genserver?({:@, _meta, [{:behaviour, _m, [target]}]}, aliases, module),
    do: AST.alias_module(target, aliases, module) == {:ok, GenServer}

  defp genserver?(_node, _aliases, _module), do: false
end
