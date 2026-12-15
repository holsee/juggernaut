defmodule Juggernaut.Cache.Surroundings do
  @moduledoc """
  What a source file compiles into its functions from outside them (design notes §7.3,
  HOL-610).

  A footprint hashes the functions a job ran. Part of what they do is compiled in from
  elsewhere in their file and runs in no function of it: the default of a nested struct
  (`%State{}`), the body of a macro, a value another module of the file works out
  (`unquote(Limits.max())`). Neither the function's own hash nor the graph of files
  (`Juggernaut.Cache.CompileInputs`, which has no edge from a file to itself) sees such an
  edit, so each file of a footprint rests on its surroundings too.

  A file rests on all its code, function clauses included, when a function of it can run
  while it compiles or loads, which happens in more ways than names show:

    * it defines more than one module (`defimpl`, `defprotocol` and `Module.create` count,
      also inside other code, and so does a module whose name cannot be read), or any macro;
    * it has code outside its module other than `alias`, `import` and `require`;
    * its module has a compile hook attribute (`@on_load`, `@before_compile`,
      `@after_compile`, `@after_verify`, `@on_definition`, also by
      `Module.put_attribute/3`, or by it with a name not written as a literal), inlines
      functions (`@compile` with `:inline` or a value worked out as it compiles, whose code
      is then copied into its callers and never counted as run), or reads its own definitions (`Module.get_definition/2`,
      `Module.definitions_in/1,2`, `Module.defines?/2,3`).

  Any other file is one module whose functions run only once it is loaded. It rests on its
  code in source order with each clause stood in for by its kind, name and arities (one
  entry for a function whose clauses all stand together, with nothing between them): so on the names of its functions (read at run time by `function_exported?/3`,
  `__info__/1`, a LiveView's `handle_params/3`), and on where a clause stands among the
  attributes and the other code (an attribute set again, a decorator, a `for` that defines
  clauses), but not on a function body. Of its documentation attributes, `@derive`,
  `@behaviour` and the callbacks always count, as they generate code. The others (`@doc`,
  `@spec`, `@type`, ...) count only where code of the module can read them: it reads the
  attribute itself (`def help, do: @moduledoc`), it has a `use`, or it calls `Module`. So an
  edit to a doc mostly keeps the cached results. A macro or function of another file that
  reads them without a `use` is not seen, nor is a test that reads the docs of a compiled
  module (`Code.fetch_docs/1`), nor the body of a function that another file's
  `__before_compile__` reads through a `use`.
  """

  alias Juggernaut.Cache.LoadProof
  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.ModuleScan

  # Documentation attributes that change nothing in the compiled functions unless read.
  @prose [:doc, :moduledoc, :typedoc, :spec, :type, :typep, :opaque, :impl]
  @hooks [:before_compile, :after_compile, :after_verify, :on_definition, :on_load]
  @modules [:defmodule, :defimpl, :defprotocol]
  @macros [:defmacro, :defmacrop]
  # Functions of `Module` that read no definition of the module being compiled.
  @names [:concat, :safe_concat, :split]
  # Functions of `Module` that write an attribute or a doc and read none.
  @writers [:register_attribute, :put_attribute, :add_doc]
  # The callbacks a compile hook calls when it names only a module (`@after_compile Mod`).
  @hook_callbacks [:__before_compile__, :__after_compile__, :__after_verify__, :__on_definition__]
  # What generates tests or sets them up: no helper module is looked for inside.
  @tests [:test, :property, :setup, :setup_all]
  # Functions of `Module` that read the functions of the module being compiled.
  @definitions [:get_definition, :definitions_in, :defines?]
  @directives [:alias, :import, :require]
  @functions [:def, :defp, :defmacro, :defmacrop]
  # Read as variables, but a value known where they are written.
  @special [:__MODULE__, :__DIR__, :__ENV__, :__CALLER__, :__STACKTRACE__]
  # What a test file's module body holds that runs no code as it loads (`loads/1`).
  # The forms of a constant (`constant?/1`).
  @sigils [:sigil_r, :sigil_s, :sigil_S, :sigil_c, :sigil_C, :sigil_w, :sigil_W] ++
            [:sigil_D, :sigil_T, :sigil_N, :sigil_U]
  @constant [:__block__, :{}, :__aliases__, :%{}, :%, :.., :..//, :<<>>, :@, :-, :+, :<-] ++
              [:<>, :++, :--, :*, :/, :div, :rem]
  # `:timer` conversions to milliseconds (`@tag timeout: :timer.minutes(2)`).
  @timer [:hms, :hours, :minutes, :seconds]
  @unloaded [:use, :import, :alias, :require, :doctest, :doctest_file, :test, :property] ++
              [:setup, :setup_all] ++
              [:def, :defp, :defmacro, :defmacrop, :defdelegate]

  @doc """
  The code around the functions of `ast`, whose modules are `infos`
  (`Juggernaut.Mutator.ModuleScan.modules/1`): all of it when one of its functions may run
  while it compiles.
  """
  @spec of(Macro.t(), [ModuleScan.info()]) :: [Macro.t()]
  def of(ast, infos) do
    code =
      case {infos, found(ast, &defined/1)} do
        {[info], [_its_defmodule]} -> skeleton(ast, info)
        _any_other -> [ast]
      end

    Macro.prewalk(code, &unwrap/1)
  end

  @doc """
  Whether `ast` has a function to run as its module loads (`@on_load`): it runs before its
  own module is counted (`Juggernaut.Peer.Footprint`), so no footprint holds it; what it
  calls is counted.
  """
  @spec on_load?(Macro.t()) :: boolean()
  def on_load?(ast), do: :on_load in found(ast, &defined/1)

  @doc """
  The code a test file (`ast`) runs as it loads, outside its tests: what its modules'
  bodies (and its `describe` blocks') hold but the bodies of its tests (`test`,
  `property`), setups (`setup`, `setup_all`) and functions, and attributes set to a
  constant (`@tag timeout: 1_000`) that no such code reads; and any code outside its
  modules. Of `use`, `import`, `alias`, `require`, `doctest`, `doctest_file`, `defdelegate`,
  a test, a setup or a `describe` block, what it is given counts when it is not a constant:
  a name, an option or an argument with a call in it (HOL-610, round 7e, rule H); a
  literal or a variable there (`test "double \#{n}"`, `"\#{c.n}"`) is none. So does every
  `unquote` fragment out of a `quote` that is not a constant. A comprehension (`for`,
  `Enum.each/2`, piped or not) that only generates tests counts by its generators and
  filters (each clause by the patterns and guards of its own clause of the function
  `Enum.each/2` calls). A module the file defines but its test cases (and not inside a
  test or a setup) counts whole too when such code runs outside it, as that code may call
  it. It runs before any job, so it may change what every job sees.

  A file counts whole, all of it, when any module of it has a compile hook (`@on_load`,
  `@before_compile`, `@after_compile`, `@after_verify`, `@on_definition`, also set by
  `Module.put_attribute/3`), defines a macro, or defines a hook callback by its default
  name (`__after_compile__/2`, `__on_definition__/6`, `__after_verify__/1`); when it names
  `Module` other than as the module of a direct call (`alias Module, as: M`,
  `apply(Module, ...)`, `m = Module`); when one of its modules is named by a `use`, an
  `import` or a `require` in it: such load code runs where the rules above do not read it,
  and these rules do not depend on how a module is named; and when its load code does not
  provably stay outside the file, or names a module or a function of the file in any form
  (`Juggernaut.Cache.LoadProof`, rules D and N), which `known` (`LoadProof.loaded?/1` by
  default) decides for the modules it calls.
  """
  @spec loads(Macro.t(), (atom() -> boolean())) :: [Macro.t()]
  def loads(ast, known \\ &LoadProof.loaded?/1) do
    if whole_load?(ast, known), do: [ast], else: narrow_loads(ast)
  end

  # HOL-610, rounds 7b and 7c: a test file runs code at load in ways the narrower rules
  # below do not read, however its modules are named, when any module of it has a compile
  # hook (an `@on_load` function, a hook set by `Module.put_attribute/3`), defines a macro
  # (a `__using__` or `__before_compile__`, or one load code expands, runs as the file
  # compiles), or defines a hook callback by its default name (`__after_compile__/2`, which
  # a hook a macro sets may call); when it names `Module` other than as the module of a
  # direct call (`alias Module, as: M`, `apply(Module, ...)`, `m = Module`), as such code
  # may set a hook or read an attribute; or when its modules `use`, `import` or `require`
  # one another. Such a file counts whole.
  defp whole_load?(ast, known) do
    Enum.any?(found(ast, &defined/1), &(&1 in @hooks or &1 in @macros)) or
      found(ast, &hook_callback/1) != [] or
      indirect_module?(ast) or
      sibling_directed?(ast) or
      not LoadProof.provable?(ast, known)
  end

  defp hook_callback({form, meta, [{:when, _m, [head | _guards]} | body]}),
    do: hook_callback({form, meta, [head | body]})

  defp hook_callback({form, _meta, [{name, _m, args} | _body]})
       when form in [:def, :defp, :defdelegate] and name in @hook_callbacks and is_list(args),
       do: [name]

  defp hook_callback(_node), do: []

  # `Module` named anywhere but as the module of a direct call (`Module.concat(a, b)`).
  defp indirect_module?(ast) do
    ast
    |> Macro.prewalk(fn
      {:., meta, [target, fun]} = node ->
        if elixir_module?(target), do: {:., meta, [:direct, fun]}, else: node

      node ->
        node
    end)
    |> found(&if(elixir_module?(&1), do: [true], else: []))
    |> Kernel.!=([])
  end

  defp sibling_directed?(ast) do
    aliases = aliases(ast)

    Enum.any?(found(ast, &directed/1), fn parts ->
      parts = Map.get(aliases, parts, parts)
      parts == [:Module] or own_module?(parts, ast)
    end)
  end

  # Each `alias X, as: Y` of `ast`: `[:Y] => X's parts`.
  defp aliases(ast) do
    ast
    |> found(fn
      {:alias, _meta, [{:__aliases__, _m, target}, [{key, {:__aliases__, _m2, [as]}}]]} ->
        if AST.literal_value(key) == {:ok, :as}, do: [{[as], names(target)}], else: []

      _node ->
        []
    end)
    |> Map.new()
  end

  # The modules each `use`, `import` and `require` names, as alias parts, a multi-alias
  # (`use A.{B, C}`) as each of its modules.
  defp directed({form, _meta, [{{:., _m, [{:__aliases__, _m2, base}, :{}]}, _m3, inner} | _]})
       when form in [:use, :import, :require],
       do: for({:__aliases__, _m4, parts} <- inner, do: names(base ++ parts))

  defp directed({form, _meta, [{:__aliases__, _m, parts} | _opts]})
       when form in [:use, :import, :require],
       do: [names(parts)]

  defp directed(_node), do: []

  # Alias parts as atoms, without a leading `Elixir`.
  defp names(parts) do
    case Enum.filter(parts, &is_atom/1) do
      [:"Elixir" | rest] -> rest
      atoms -> atoms
    end
  end

  # Whether `parts` names a module `ast` defines: by its full name, or by the end of it, as
  # a module nested in another is named where it is aliased.
  defp own_module?([], _ast), do: false

  defp own_module?(parts, ast),
    do: Enum.any?(own_modules(ast), &(Enum.take(&1, -length(parts)) == parts))

  defp own_modules(ast) do
    {_ast, {_scope, names}} =
      Macro.traverse(
        ast,
        {[], []},
        fn
          {:defmodule, _meta, [{:__aliases__, _m, parts} | _body]} = node, {scope, names} ->
            name = scope_name(scope) ++ names(parts)
            {node, {[name | scope], [name | names]}}

          node, acc ->
            {node, acc}
        end,
        fn
          {:defmodule, _meta, [{:__aliases__, _m, _parts} | _body]} = node,
          {[_ | scope], names} ->
            {node, {scope, names}}

          node, acc ->
            {node, acc}
        end
      )

    names
  end

  defp scope_name([name | _outer]), do: name
  defp scope_name([]), do: []

  defp narrow_loads(ast) do
    items = ast |> exprs() |> Enum.flat_map(&loaded/1)
    code = for {:code, node} <- items, do: node
    constants = for {:constant, name, node} <- items, do: {name, node}

    # A function of `Module` (`get_attribute/2`, `attributes_in/1`) may read any of them;
    # one that only writes (`put_attribute/3`) reads none.
    read =
      if :all in found(code, &read_by_load/1),
        do: MapSet.new(constants, &elem(&1, 0)),
        else: reads(code, constants)

    kept = for item <- items, kept?(item, read), do: elem(item, tuple_size(item) - 1)

    # Load code may call a module the file defines: each but its test cases, whole, when
    # load code runs outside it (its own body cannot call its functions).
    kept ++ Enum.filter(modules(ast), &(helper?(&1) and outside?(ast, &1))) ++ fragments(ast)
  end

  # The modules `ast` defines, but none inside a test or a setup.
  defp modules(ast) do
    {_ast, modules} =
      Macro.prewalk(ast, [], fn
        {form, _meta, [_ | _]}, acc when form in @tests ->
          {:ok, acc}

        {:defmodule, _meta, [_name, [{_key, _body}]]} = node, acc ->
          {node, [node | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(modules)
  end

  defp helper?({:defmodule, _meta, [_name, [{_key, body}]]}), do: not test_case?(body)

  # Whether load code runs in `ast` outside `module`, which is put out of the way as a form
  # that runs nothing as it loads.
  defp outside?(ast, module) do
    ast
    |> Macro.prewalk(fn node -> if node == module, do: {:def, [], []}, else: node end)
    |> exprs()
    |> Enum.flat_map(&loaded/1)
    |> Enum.any?(&match?({:code, _node}, &1))
  end

  # A module whose body defines tests, or uses a case template (`use ExUnit.Case`,
  # `use MyApp.DataCase`).
  defp test_case?(body) do
    Enum.any?(exprs(body), fn
      {form, _meta, [_ | _]} when form in [:test, :property, :describe, :doctest] ->
        true

      {:use, _meta, [{:__aliases__, _m, parts} | _opts]} ->
        parts |> List.last() |> Atom.to_string() |> String.ends_with?("Case")

      _other ->
        false
    end)
  end

  defp kept?({:code, _node}, _read), do: true
  defp kept?({:constant, name, _node}, read), do: MapSet.member?(read, name)

  # The attributes `code` reads, and those the constants it reads read, and so on.
  defp reads(code, constants) do
    read = MapSet.new(found(code, &read_attribute/1))
    more = for {name, node} <- constants, MapSet.member?(read, name), do: node
    widened = MapSet.union(read, MapSet.new(found(more, &read_attribute/1)))
    if widened == read, do: read, else: reads(code ++ more, constants)
  end

  defp read_attribute({:@, _meta, [{name, _m, context}]}) when is_atom(context), do: [name]
  defp read_attribute(_node), do: []

  defp loaded({form, _meta, [name, [{key, body}]]} = node)
       when form in [:defmodule, :describe] do
    if AST.literal_value(key) == {:ok, :do},
      do: args_code(form, [name]) ++ (body |> exprs() |> Enum.flat_map(&loaded/1)),
      else: [{:code, node}]
  end

  defp loaded({form, _meta, args}) when form in @unloaded and is_list(args),
    do: args_code(form, load_args(form, args))

  defp loaded({:@, _meta, [{name, _m, [value]}]} = node),
    do: if(constant?(value), do: [{:constant, name, node}], else: [{:code, node}])

  defp loaded(node), do: loaded_call(node)

  # HOL-610, round 7e, rule H: what of such a form runs as the file compiles: the name of a
  # test or a `describe`, what a setup is given, the options of a directive or a
  # `defdelegate`; not a function's head or body, nor a test's body.
  defp load_args(form, _args) when form in @functions, do: []
  defp load_args(:defdelegate, [_head | opts]), do: opts
  defp load_args(_form, args), do: Enum.reject(args, &do_block?/1)

  # Code only where it may run something: a literal name, or one built from a variable
  # (`"double #{n}"`, `"#{c.n}"`), counts in no digest.
  defp args_code(form, args),
    do: if(constant?(plain(args)), do: [], else: [{:code, {form, [], args}}])

  defp do_block?(args) when is_list(args), do: Enum.any?(args, &do_pair?/1)
  defp do_block?(_arg), do: false

  defp do_pair?({key, _body}), do: AST.literal_value(key) == {:ok, :do}
  defp do_pair?(_node), do: false

  # An interpolated variable, and a field of a variable or an attribute, as the variable.
  defp plain(code) do
    Macro.prewalk(code, fn
      {:"::", _meta, [{{:., _m, [_kernel, :to_string]}, _m2, [value]}, {:binary, _m3, _context}]} ->
        plain(value)

      {{:., _meta, [{name, _m, var} = value, _field]}, meta, []}
      when is_atom(name) and is_atom(var) ->
        if meta[:no_parens], do: value, else: :call

      {{:., _meta, [{:@, _m, [{_name, _m2, _var}]} = value, _field]}, meta, []} ->
        if meta[:no_parens], do: value, else: :call

      node ->
        node
    end)
  end

  # Every `unquote` fragment out of a `quote`, wherever it stands, runs as the file compiles
  # (rule H).
  defp fragments(ast) do
    for args <- LoadProof.fragments(ast), not constant?(plain(args)), do: {:unquote, [], args}
  end

  # A comprehension or an `Enum.each/2` that may generate tests; any other call is code.
  defp loaded_call({:for, _meta, [_ | _] = args} = node) do
    case List.last(args) do
      [{key, body}] ->
        if AST.literal_value(key) == {:ok, :do},
          do: generated(Enum.drop(args, -1), body),
          else: [{:code, node}]

      _other ->
        [{:code, node}]
    end
  end

  defp loaded_call(
         {{:., _meta, [{:__aliases__, _m, [:Enum]}, :each]}, _m2, [enum, {:fn, _m3, clauses}]}
       ),
       do: each(enum, clauses)

  defp loaded_call(
         {:|>, _meta,
          [enum, {{:., _m, [{:__aliases__, _m2, [:Enum]}, :each]}, _m3, [{:fn, _m4, clauses}]}]}
       ),
       do: each(enum, clauses)

  defp loaded_call(node), do: [{:code, node}]

  # `Enum.each/2` over a function that may generate tests: each clause's patterns and
  # guards are heads of its body, as a comprehension's generators and filters are. Clause
  # by clause, so a call moved from one clause to another counts.
  defp each(enum, clauses),
    do:
      Enum.flat_map(clauses, fn {:->, _meta, [args, body]} -> generated([enum | args], body) end)

  # A comprehension that may generate tests: its generators and filters run, its body only
  # where it is code of the kinds kept here.
  defp generated(heads, body) do
    inner = body |> exprs() |> Enum.flat_map(&loaded/1)

    # A constant it keeps rests on the generators too, should load code read it.
    if constant?(heads) and Enum.all?(inner, &(elem(&1, 0) == :constant)),
      do: for({:constant, name, node} <- inner, do: {:constant, name, {:for, [], [heads, node]}}),
      else: [{:code, {:for, [], [heads, Enum.map(inner, &elem(&1, tuple_size(&1) - 1))]}}]
  end

  # Literals, and the lists, tuples, maps, structs, ranges, attributes, variables and
  # sigils of the standard library made of them, with Kernel's operators on them and
  # `:timer` units (`60 * 1000`, `:timer.minutes(2)`): no other call. A variable reads
  # what other code kept here bound.
  defp constant?(node) do
    {_node, constant?} =
      Macro.prewalk(node, true, fn
        {{:., _meta, [module, unit]}, _m, args}, acc when unit in @timer ->
          if AST.literal_value(module) == {:ok, :timer},
            do: {{:__block__, [], args}, acc},
            else: {:call, false}

        {form, _meta, _args} = node, acc when form in @constant ->
          {node, acc}

        {form, _meta, context} = node, acc when is_atom(form) and is_atom(context) ->
          {node, acc}

        {form, _meta, [_string, _modifiers]} = node, acc when form in @sigils ->
          {node, acc}

        {_form, meta, _args} = node, _acc when is_list(meta) ->
          {node, false}

        node, acc ->
          {node, acc}
      end)

    constant?
  end

  # The file in source order, each clause (or each function whose clauses stand together)
  # stood in for by `[kind, name, arities]` (a list, which `Macro.prewalk/2` leaves alone), and the
  # documentation attributes nothing reads left out; the whole file when it has code
  # outside the module that could run a function of it.
  defp skeleton(ast, info) do
    if Enum.all?(ModuleScan.outside(ast), &match?({form, _m, _a} when form in @directives, &1)),
      do: Enum.map(exprs(ast), &outline(&1, info)),
      else: [ast]
  end

  defp outline({form, meta, args}, info) when form in [:defmodule, :defimpl] do
    {args, [opts]} = Enum.split(args, -1)
    {form, meta, args ++ [Enum.map(opts, &outline_body(&1, info))]}
  end

  defp outline(node, _info), do: node

  defp outline_body({key, body}, info) do
    if AST.literal_value(key) == {:ok, :do} do
      clauses = Map.new(info.clauses, &{&1.node, &1})
      docs = documentation(info)

      {key,
       body
       |> exprs()
       |> Enum.reject(&prose?(&1, docs))
       |> Enum.map(&entry(&1, clauses))
       |> merge()}
    else
      {key, body}
    end
  end

  defp outline_body(other, _info), do: other

  # A clause stands as its function's kind, name and arities. The clauses of a function that
  # all stand together, with nothing between them, are one entry: a clause added to,
  # removed from or reordered in it changes only that function's hash. A function whose
  # clauses stand in more than one run (an attribute, a `for`, a directive between them)
  # keeps an entry per clause, so a clause moved from one run to another changes this.
  defp entry(node, clauses) do
    case clauses do
      %{^node => clause} -> {:clauses, [clause.kind, clause.name, ModuleScan.arities(clause)]}
      _other -> node
    end
  end

  defp merge(nodes) do
    runs = for {:clauses, entry} <- Enum.dedup(nodes), do: entry
    collapse(nodes, MapSet.new(runs -- Enum.uniq(runs)))
  end

  defp collapse([{:clauses, entry} | [{:clauses, entry} | _] = rest], split) do
    if MapSet.member?(split, entry),
      do: [entry | collapse(rest, split)],
      else: collapse(rest, split)
  end

  defp collapse([{:clauses, entry} | rest], split), do: [entry | collapse(rest, split)]
  defp collapse([node | rest], split), do: [node | collapse(rest, split)]
  defp collapse([], _split), do: []

  defp prose?({:@, _meta, [{name, _m, _args}]} = node, docs),
    do: name in @prose and node not in docs

  defp prose?(_node, _docs), do: false

  defp exprs({:__block__, _meta, exprs}) when is_list(exprs), do: exprs
  defp exprs(node), do: [node]

  # A comment after the last expression of a body can put a block around it.
  defp unwrap({:__block__, _meta, [{_form, _m, _args} = one]}), do: unwrap(one)
  defp unwrap(node), do: node

  # What `node` defines: a module or a macro, in any form that could.
  defp defined({:., _meta, [_target, name]}) when name in @modules or name in @macros, do: [name]

  defp defined(node), do: module_call(node)

  # A call to `Module` that defines a module or sets an attribute the compiler reads.
  defp module_call({{:., _meta, [target, :put_attribute]}, _m, [_module, name, _value]}),
    do: if(elixir_module?(target), do: put(name), else: [])

  # `__MODULE__ |> Module.put_attribute(name, value)`: the name is the first argument.
  defp module_call(
         {:|>, _meta, [_module, {{:., _m, [target, :put_attribute]}, _m2, [name | _value]}]}
       ),
       do: if(elixir_module?(target), do: put(name), else: [])

  defp module_call({:., _meta, [target, :create]}),
    do: if(elixir_module?(target), do: [:create], else: [])

  defp module_call({:., _meta, [target, name]}) when name in @definitions,
    do: if(elixir_module?(target), do: [name], else: [])

  defp module_call(node), do: declared(node)

  # A module, a macro or a hook declared by name, or `:inline` in `@compile`.
  defp declared({name, _meta, [_ | _]}) when name in @modules or name in @macros, do: [name]
  defp declared({:@, _meta, [{name, _m, [_value]}]}) when name in @hooks, do: [name]

  # A value that is not a constant (`@compile Opts.fast()`) may hold `:inline`.
  defp declared({:@, _meta, [{:compile, _m, [value]}]}),
    do: if(found(value, &inline/1) == [] and constant?(value), do: [], else: [:inline])

  defp declared(node), do: if(module_renamed?(node), do: [:create], else: [])

  # `Module.put_attribute/3` of a hook, of `:compile` (which may inline), or of a name not
  # written as a literal, which may be either (and so `:on_load`).
  # A module name (`Boundary`) is no attribute the compiler reads.
  defp put({:__aliases__, _meta, _parts}), do: []
  defp put(name), do: name |> AST.literal_value() |> put_literal()

  defp put_literal({:ok, name}) when name in @hooks, do: [name]
  defp put_literal({:ok, :compile}), do: [:inline]
  defp put_literal({:ok, _name}), do: []
  defp put_literal(_not_literal), do: [:on_load]

  defp inline(:inline), do: [:inline]
  defp inline({:__block__, _meta, [:inline]}), do: [:inline]
  # A value worked out as it compiles may hold `:inline`: an attribute read, a variable, an
  # `unquote`.
  defp inline({:@, _meta, [{_name, _m, context}]}) when is_atom(context), do: [:inline]
  defp inline({:unquote, _meta, _args}), do: [:inline]

  defp inline({name, _meta, context})
       when is_atom(name) and is_atom(context) and name not in @special,
       do: [:inline]

  defp inline(_node), do: []

  defp documentation(info) do
    code = [info.context, info.documentation, Enum.map(info.clauses, & &1.node)]
    read = found(code, &read/1)

    if :all in read,
      do: info.documentation,
      else: Enum.reject(info.documentation, &(name(&1) in @prose and name(&1) not in read))
  end

  # The attributes `node` can read: `@doc` with no value (`@doc()` too) reads one, and a
  # `use` and the functions of `Module` may read `:all`. A compile hook or `Module` called by
  # another name makes the file whole (`defined/1`), so this is never asked of them.
  defp read({:use, _meta, [_ | _]}), do: [:all]
  defp read({:@, _meta, [{name, _m, context}]}) when is_atom(context), do: [name]
  defp read({:@, _meta, [{name, _m, []}]}), do: [name]

  defp read({:., _meta, [target, name]}) when name not in @names,
    do: if(elixir_module?(target), do: [:all], else: [])

  defp read(_node), do: []

  # As `read/1`, but a function of `Module` that writes an attribute or a doc reads none.
  defp read_by_load({:., _meta, [_target, name]}) when name in @writers, do: []
  defp read_by_load(node), do: read(node)

  # `alias Module, as: M`, `import Module`: its functions may be called by any name.
  defp module_renamed?({form, _meta, [target | _opts]}) when form in [:alias, :import, :require],
    do: elixir_module?(target)

  defp module_renamed?(_node), do: false

  defp elixir_module?({:__aliases__, _meta, parts}),
    do: parts in [[:Module], [:"Elixir", :Module]]

  defp elixir_module?({:__block__, _meta, [Module]}), do: true
  defp elixir_module?(_node), do: false

  defp name({:@, _meta, [{name, _m, _args}]}), do: name

  defp found(code, names) do
    # juggernaut:ignore[operand_swap] order only: every caller asks what is among the names
    {_code, found} = Macro.prewalk(code, [], fn node, acc -> {node, names.(node) ++ acc} end)
    found
  end
end
