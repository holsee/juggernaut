defmodule Juggernaut.Mutator do
  @moduledoc """
  Turns one source file into its mutants (design notes §6, §8, §10.1 step 3).

  The file is parsed once with Sourceror. Each function clause is walked
  (`Juggernaut.Mutator.Walk`), every enabled operator family is offered each site in one
  of its positions, and each replacement becomes a `Juggernaut.Mutant` with a stable key,
  its location in the original text, the original and replacement text and a unified
  diff. Then, in order:

    * identical mutants (same key) are made once;
    * a `return_value` replacement that another family already makes at the same node is
      dropped, and so is a `guard_drop` whose guard holds another mutant;
    * ignore comments are applied (`Juggernaut.Ignore`): an ignored mutant stays, with
      its directive;
    * in the inner lane, outside core files, one mutant per line is kept: the first by
      family order, then key (design notes §8.4).

  Module-body code runs at compile time and is never mutated; its sites are only
  counted (`compile_time`). Mutant ids are the canonical keys until `assign_ids/1` gives
  the run's short ids.
  """

  alias Juggernaut.Columns
  alias Juggernaut.Diff
  alias Juggernaut.Error
  alias Juggernaut.Ignore
  alias Juggernaut.Mutant
  alias Juggernaut.MutantId
  alias Juggernaut.Mutator.AST
  alias Juggernaut.Mutator.Context
  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Mutator.Scope
  alias Juggernaut.Mutator.Tails
  alias Juggernaut.Mutator.Walk
  alias Juggernaut.Operators.Catalog
  alias Juggernaut.Operators.Registry
  alias Juggernaut.Routing

  @type opts :: %{
          families: [atom()],
          prefixes: [String.t()],
          routing: Routing.t(),
          lane: :inner | :gate | :release,
          core?: (String.t(), module() -> boolean())
        }

  @type result :: %{
          file: String.t(),
          mutants: [Mutant.t()],
          clauses: [
            %{
              module: module(),
              function: {atom(), arity()},
              clause: non_neg_integer(),
              lines: Range.t()
            }
          ],
          compile_time: non_neg_integer(),
          routes: [Routing.entry()],
          directives: [Ignore.Directive.t()],
          errors: [map()],
          warnings: [map()]
        }

  @doc "The default options: every family, the default prefixes, no routing, gate lane."
  @spec default_opts() :: opts()
  def default_opts do
    %{
      families: Catalog.families(),
      prefixes: ["juggernaut:ignore", "mutare:ignore"],
      routing: Routing.new([], false),
      lane: :gate,
      core?: fn _file, _module -> false end
    }
  end

  @doc """
  The mutants of `source`, the file at `file` (a path relative to the project root).
  A file that does not parse is a usage error naming the file and position.
  """
  @spec mutate(String.t(), String.t(), opts()) :: {:ok, result()} | {:error, Error.t()}
  def mutate(file, source, opts) do
    case Sourceror.parse_string(source) do
      {:ok, ast} -> {:ok, mutate_ast(file, source, ast, opts)}
      {:error, reason} -> {:error, parse_error(file, reason)}
    end
  end

  defp parse_error(file, {location, message, token}) when is_list(location) do
    position = "#{Keyword.get(location, :line, 1)}:#{Keyword.get(location, :column, 1)}"

    Error.usage("#{file}:#{position}: #{format_message(message)}#{format_message(token)}", %{
      file: file
    })
  end

  defp parse_error(file, reason), do: Error.usage("#{file}: #{inspect(reason)}", %{file: file})

  defp format_message({prefix, suffix}), do: "#{prefix}#{suffix}"
  defp format_message(text) when is_binary(text), do: text
  defp format_message(other), do: inspect(other)

  defp mutate_ast(file, source, ast, opts) do
    lines = String.split(source, "\n")
    modules = ModuleScan.modules(ast)
    modules_ops = Registry.modules(opts.families)
    env = %{route: &Routing.route(opts.routing, &1, &2)}
    {candidates, routes, unclear} = all_candidates(modules, modules_ops, lines, env)
    {compile_time, ct_routes} = compile_time(modules, modules_ops, env)

    ignores = ignores(source, opts.prefixes)
    {candidates, used} = apply_ignores(candidates, ignores.directives)
    used = used_without_arid(used, opts.routing, modules, modules_ops, lines, ignores)

    mutants =
      candidates
      |> reduce_lane(opts, file)
      |> Enum.sort_by(&{&1.range.start, Registry.order(&1.operator), &1.seq})
      |> Enum.map(&to_mutant(&1, file, opts))

    %{
      file: file,
      mutants: mutants,
      clauses: clauses(modules),
      compile_time: compile_time,
      routes: Enum.uniq(routes ++ ct_routes),
      directives: ignores.directives,
      errors: Enum.map(ignores.errors, &Map.put(&1, :file, file)),
      warnings:
        Enum.map(
          ignores.warnings ++
            Ignore.unused(ignores.directives, used) ++ Enum.map(unclear, &unclear_warning/1),
          &Map.put(&1, :file, file)
        )
    }
  end

  # A mutant whose place cannot be told is not made: in a wrong place it could compile, and
  # give a wrong verdict (`Juggernaut.Columns`).
  defp unclear_warning(line) do
    %{
      code: :unclear_column,
      message:
        "some mutants on this line are left out: it has characters of several codepoints, after " <>
          "which the parser's columns do not say where the code is; write what is mutated on " <>
          "a line of its own to have it tested",
      line: line
    }
  end

  # The candidates, the routes hit, and the lines with a mutant whose place is unclear.
  # Walk order, then production order within a family, so that `seq` orders mutants that
  # start at the same place.
  defp all_candidates(modules, modules_ops, lines, env) do
    {candidates, routes} =
      modules
      |> Enum.flat_map(&module_sites(&1, env))
      |> Enum.reduce({[], []}, fn {sites, hits}, {cands, routes} ->
        {Enum.reverse(candidates(sites, modules_ops, lines), cands), hits ++ routes}
      end)

    {unclear, candidates} = Enum.split_with(candidates, &is_integer/1)

    candidates =
      candidates
      |> Enum.reverse()
      |> Enum.uniq_by(& &1.key)
      |> drop_duplicates()
      |> Enum.with_index(fn candidate, seq -> Map.put(candidate, :seq, seq) end)

    {candidates, routes, unclear |> Enum.uniq() |> Enum.sort()}
  end

  # A directive is used when it ignores a mutant the gate lane would make: arid routing
  # (inner lane) removes sites, and must not make a valid ignore look unused.
  defp used_without_arid(used, routing, modules, modules_ops, lines, ignores) do
    if Routing.arid?(routing) and length(ignores.directives) > MapSet.size(used) do
      env = %{route: &Routing.route(Routing.without_arid(routing), &1, &2)}
      {candidates, _routes, _unclear} = all_candidates(modules, modules_ops, lines, env)
      {_candidates, gate_used} = apply_ignores(candidates, ignores.directives)
      MapSet.union(used, gate_used)
    else
      used
    end
  end

  @doc "The ignore comments of `source` under `prefixes` (`Juggernaut.Ignore.parse/3`)."
  @spec ignores(String.t(), [String.t()]) :: Ignore.parsed()
  def ignores(source, prefixes),
    do: source |> String.split("\n") |> Ignore.parse(comments(source), prefixes)

  defp comments(source) do
    case Code.string_to_quoted_with_comments(source, columns: true, emit_warnings: false) do
      {:ok, _quoted, comments} -> comments
      {:error, _reason} -> []
    end
  end

  # Sites --------------------------------------------------------------------------------

  defp module_sites(info, env) do
    functions = Enum.group_by(info.clauses, &{&1.name, &1.arity})

    for clause <- info.clauses do
      Walk.clause(
        clause,
        context(info, clause, Map.fetch!(functions, {clause.name, clause.arity})),
        env
      )
    end
  end

  defp context(info, clause, siblings) do
    bodies =
      for %{bodiless?: false, node: {_k, _m, [_head, opts]}} <- siblings,
          value <- Tails.values(opts, :do),
          do: value

    %Context{
      module: info.module,
      function: {clause.name, clause.arity},
      clause: clause.index,
      kind: clause.kind,
      aliases: info.aliases,
      imports: info.imports,
      locals: info.locals,
      genserver?: info.genserver?,
      unit?: Tails.unit?(bodies) and not Enum.any?(siblings, & &1.impl?),
      fun_clauses: Enum.count(siblings, &(not &1.bodiless?))
    }
  end

  defp compile_time(modules, operators, env) do
    modules
    |> Enum.flat_map(fn info ->
      ctx = %Context{
        module: info.module,
        aliases: info.aliases,
        imports: info.imports,
        locals: info.locals
      }

      Enum.map(info.compile_time, &Walk.compile_time(&1, ctx, env))
    end)
    |> Enum.reduce({0, []}, fn {sites, hits}, {count, routes} ->
      found =
        for {node, _rev, ctx} <- sites,
            op <- operators,
            ctx.position in op.positions(),
            r <- op.mutate(node, ctx),
            do: r

      {count + length(found), hits ++ routes}
    end)
  end

  defp clauses(modules) do
    for info <- modules, clause <- info.clauses do
      %{
        module: info.module,
        function: {clause.name, clause.arity},
        clause: clause.index,
        lines: clause.first_line..clause.last_line
      }
    end
  end

  # Candidates ---------------------------------------------------------------------------

  # The first site of a clause is the clause node itself (`Walk.clause/3`).
  defp candidates([{clause, _rev, _ctx} | _] = sites, operators, lines) do
    for {node, rev, ctx} <- sites,
        op <- operators,
        ctx.position in op.positions(),
        not ctx.key? or op.name() == :atom,
        {variant, replacement} <- op.mutate(node, ctx),
        binding_safe?(clause, rev, node, replacement),
        candidate = candidate(node, rev, ctx, op.name(), variant, replacement, lines),
        candidate != nil,
        do: candidate
  end

  # A replacement that drops a match binding a variable that a later read needs does not
  # compile: `for e <- es, (c = f(e)) < 3, do: {e, c}` with the filter made `true` leaves
  # `c` undefined (HOL-382). Such a mutant is not made; the mutants that keep the match
  # (`<` → `<=`) still are. A binding no later read needs (one that never leaves its `fn`,
  # clause or `for`, or is shadowed or rebound first) does not stop it (`Scope`), nor
  # does replacing a whole clause, which nothing outside it reads.
  defp binding_safe?(clause, rev, node, replacement) do
    dropped = MapSet.difference(bound(node), bound(replacement))

    # juggernaut:ignore[conditional] a shortcut: with nothing dropped, Scope finds no read
    Enum.empty?(dropped) or
      not (Scope.reads_unbound?(clause, dropped) or
             clause
             |> Scope.replace(Enum.reverse(rev), replacement)
             |> Scope.reads_unbound?(dropped))
  end

  # The variables `node` may bind for what follows it: those of its matches, not a pinned
  # one nor `_`. A `->` clause (of a `fn`, `case`, ...) and a `quote` keep their bindings,
  # so they are not looked into.
  defp bound(node) do
    node
    |> Macro.prewalk(MapSet.new(), fn
      {form, _meta, _args}, acc when form in [:->, :quote] ->
        {nil, acc}

      {:=, _meta, [left, _right]} = match, acc ->
        {match, MapSet.union(acc, pattern_vars(left))}

      other, acc ->
        {other, acc}
    end)
    |> elem(1)
  end

  # A bitstring segment's type side (`binary` in `<<c::binary>>`, `n` in `size(n)`) binds
  # nothing: only its value side is walked.
  defp pattern_vars(pattern) do
    pattern
    |> Macro.prewalk(MapSet.new(), fn
      {:^, _meta, _pinned}, acc ->
        {nil, acc}

      {:"::", meta, [value, _type]}, acc ->
        {{:"::", meta, [value]}, acc}

      {name, _meta, context} = var, acc when is_atom(name) and is_atom(context) and name != :_ ->
        {var, MapSet.put(acc, name)}

      other, acc ->
        {other, acc}
    end)
    |> elem(1)
  end

  defp candidate(node, rev, ctx, operator, variant, replacement, lines) do
    with true <- capture_safe?(node, replacement, ctx),
         {:ok, %{range: range, original: original, text: text} = site} <-
           site(node, replacement, lines) do
      path = Enum.reverse(rev) ++ site.path
      text = capture_text(text, ctx)

      if text == original do
        nil
      else
        %{
          node: node,
          ctx: ctx,
          operator: operator,
          variant: variant,
          path: path,
          range: range,
          original: original,
          text: text,
          lines: lines,
          guard: guard_range(operator, node, lines),
          key:
            MutantId.key(%{
              module: ctx.module,
              function: ctx.function,
              clause: ctx.clause,
              path: path,
              operator: operator,
              variant: variant,
              replacement: text
            })
        }
      end
    else
      {:unclear, line} -> line
      _unsafe_or_unranged -> nil
    end
  end

  # The body of a capture must keep using every `&N` it used, or the capture no longer
  # compiles (`&String.trim(&1)` → `&true`).
  defp capture_safe?(node, replacement, %Context{capture?: true}),
    do: placeholders(node) == placeholders(replacement)

  defp capture_safe?(_node, _replacement, _ctx), do: true

  defp placeholders(node) do
    node
    |> Macro.prewalk(MapSet.new(), fn
      {:&, _meta, [n]} = found, acc when is_integer(n) -> {found, MapSet.put(acc, n)}
      other, acc -> {other, acc}
    end)
    |> elem(1)
  end

  # `&String.trim(&1)` with the call removed is `& &1`, not `&&1`.
  defp capture_text("&" <> _rest = text, %Context{capture?: true}), do: " " <> text
  defp capture_text(text, _ctx), do: text

  # The text a mutant changes. A pipe whose replacement only changes its last stage is
  # narrowed to that stage (`|> Enum.reject(f)` → `|> Enum.filter(f)`), and a removed
  # stage is the text from its `|>` to its end; both start on the stage's line, where
  # an ignore comment for the stage goes (as in Mutare).
  defp site({:|>, _meta, [left, right]}, {:|>, _m, [left, new_right]}, lines) do
    with {:ok, site} <- site(right, new_right, lines), do: {:ok, %{site | path: [1 | site.path]}}
  end

  defp site({:|>, meta, [left, right]}, left, lines), do: removed_stage(meta, right, lines)

  defp site(node, replacement, lines) do
    case Diff.range(node, lines) do
      {:ok, range} ->
        original = Diff.slice(lines, range)

        {:ok,
         %{
           range: range,
           original: original,
           text:
             node
             |> Diff.replacement_text(original, render(replacement))
             |> Diff.separate_sign(lines, range),
           path: []
         }}

      other ->
        unplaced(other, fn -> unclear_line(node) end)
    end
  end

  # A removed pipe stage: from its `|>` to the stage's end.
  defp removed_stage(meta, right, lines) do
    with line when is_integer(line) <- meta[:line],
         {:ok, %{end: stop}} <- Diff.range(right, lines),
         {:ok, start} <- Columns.token(lines, {line, meta[:column]}, "|>") do
      range = %{start: start, end: stop}
      {:ok, %{range: range, original: Diff.slice(lines, range), text: "", path: []}}
    else
      other -> unplaced(other, fn -> meta[:line] end)
    end
  end

  # A site that could not be placed: `:unclear` names its line (taken only then, as a node
  # without a range has none), anything else is `:error`. The branches guard AST we do not
  # control, such as one a macro built.
  defp unplaced(:unclear, line), do: {:unclear, line.()}
  defp unplaced(_other, _line), do: :error

  defp unclear_line(node) do
    %{start: start} = Sourceror.get_range(node)
    start[:line]
  end

  defp render({:__block__, _meta, []}), do: ""

  defp render({:__block__, meta, [key]} = node) when is_atom(key) do
    if meta[:format] == :keyword, do: Macro.inspect_atom(:key, key), else: AST.render(node)
  end

  # A bitstring segment renders as `a :: utf8` on its own; inside `<<>>` it is `a::utf8`.
  defp render({:"::", _meta, _args} = segment) do
    "<<" <> inner = AST.render({:<<>>, [], [segment]})
    String.trim_trailing(inner, ">>")
  end

  defp render(node), do: AST.render(node)

  defp guard_range(:guard_drop, {:when, _meta, args}, lines) do
    case Diff.range(List.last(args), lines) do
      {:ok, range} -> range
      _unclear_or_unranged -> nil
    end
  end

  defp guard_range(_operator, _node, _lines), do: nil

  # A return_value replacement another family makes at the same node, and a guard_drop
  # whose guard holds another mutant.
  defp drop_duplicates(candidates) do
    others =
      for c <- candidates,
          c.operator != :return_value,
          into: MapSet.new(),
          do: {c.path, c.ctx.clause, c.ctx.function, c.ctx.module, c.text}

    Enum.reject(candidates, fn c ->
      (c.operator == :return_value and
         MapSet.member?(others, {c.path, c.ctx.clause, c.ctx.function, c.ctx.module, c.text})) or
        (c.operator == :guard_drop and Enum.any?(candidates, &inside?(&1, c)))
    end)
  end

  defp inside?(%{operator: :guard_drop}, _guard_drop), do: false
  defp inside?(_candidate, %{guard: nil}), do: false

  defp inside?(%{range: %{start: start, end: stop}}, %{guard: guard}),
    do: start >= guard.start and stop <= guard.end

  defp apply_ignores(candidates, directives) do
    Enum.map_reduce(candidates, MapSet.new(), fn c, used ->
      {line, _column} = c.range.start

      case Ignore.resolve(directives, line, c.operator, c.variant) do
        nil ->
          {Map.put(c, :ignore, nil), used}

        {i, directive} ->
          {Map.put(c, :ignore, Ignore.to_mutant_ignore(directive)), MapSet.put(used, i)}
      end
    end)
  end

  defp reduce_lane(candidates, %{lane: :inner} = opts, file) do
    {ignored, live} = Enum.split_with(candidates, & &1.ignore)
    {core, other} = Enum.split_with(live, &opts.core?.(file, &1.ctx.module))

    kept =
      other
      |> Enum.group_by(fn c -> elem(c.range.start, 0) end)
      |> Enum.map(fn {_line, group} ->
        Enum.min_by(group, &{Registry.order(&1.operator), &1.key})
      end)

    ignored ++ core ++ kept
  end

  defp reduce_lane(candidates, _opts, _file), do: candidates

  defp to_mutant(c, file, opts) do
    %Mutant{
      id: c.key,
      key: c.key,
      file: file,
      module: c.ctx.module,
      function: c.ctx.function,
      clause: c.ctx.clause,
      path: c.path,
      operator: c.operator,
      variant: c.variant,
      category: Catalog.category(c.operator),
      position: c.ctx.position,
      location: c.range,
      original: c.original,
      replacement: c.text,
      diff: Diff.unified(c.lines, c.range, c.text),
      core?: opts.core?.(file, c.ctx.module),
      ignore: c.ignore
    }
  end

  @doc "Gives `mutants` (of one run, any files) their short ids (`Juggernaut.MutantId`)."
  @spec assign_ids([Mutant.t()]) :: [Mutant.t()]
  def assign_ids(mutants) do
    ids =
      mutants |> Enum.map(&{&1.key, &1.module, &1.function, &1.operator}) |> MutantId.short_ids()

    Enum.map(mutants, &%{&1 | id: Map.fetch!(ids, &1.key)})
  end
end
