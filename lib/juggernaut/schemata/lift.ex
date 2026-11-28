defmodule Juggernaut.Schemata.Lift do
  @moduledoc """
  Lifted dispatch for mutants a `case` cannot stand in for: patterns, guards, dropped
  clauses, pipe stages (design notes §10.3).

  The function's clauses stay where they are, under their own name, kind and arity, so at
  switch `0` the code runs as written: `__ENV__.function`, stack frames, a
  `FunctionClauseError` and Logger's `:mfa` all name the function itself. Each clause
  binds its arguments (`pattern = jg_a1`) and its body becomes a dispatch on the site:

      def f(x = jg_a1) when x > 0, do: (case Juggernaut.Peer.Switch.site(17, 2) do 0 -> (x); 1 -> __jg_17_f__(jg_a1); 2 -> __jg_18_f__(jg_a1) end)

  Arguments no clause matches reach a catch-all clause written after the last one (left
  out when the last clause matches anything), which dispatches the same way and at
  switch `0` raises the `FunctionClauseError` the function would raise. A body with
  `rescue`, `catch`, `else` or `after` keeps them in a `try` inside the `0` branch, so a
  mutant's copy never runs inside the original's `try`.

  Each lifted mutant gets a copy of every clause with only that mutant applied, renamed
  `__jg_<switch>_f__` (private) and written after the last clause. A module attribute a
  copy reads is snapshotted where its clause is (`@jg_<site>_<clause>_<name> @name;` on
  the clause's line), so the copy sees the value the clause sees even when the attribute
  is set again between clauses. Exports never change: only private functions are added.

  Copies always get every argument. Default arguments written on a clause with a body
  move to a header before the first clause (a function with defaults and more than one
  clause needs one); a mutant inside a default argument therefore cannot be lifted
  (`in_default?/3`). Inline sites inside a default are rendered into the header.

  Known limit: while a lifted mutant is on, its code runs under the copy's name, so a
  test that checks the function's own name (a stack frame, `FunctionClauseError`) kills
  that mutant.
  """

  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Schemata.Text

  @identifier ~r/^[a-z_][a-zA-Z0-9_]*[?!]?$/

  @type offsets :: {non_neg_integer(), non_neg_integer()}
  @type arg_plan :: %{
          pattern_to: non_neg_integer(),
          stop: non_neg_integer(),
          default: offsets() | nil
        }
  @type clause_plan :: %{
          from: non_neg_integer(),
          to: non_neg_integer(),
          args: [arg_plan()],
          body: {:block | :try | :keyword, non_neg_integer(), non_neg_integer()} | nil,
          total?: boolean(),
          defaults: %{non_neg_integer() => offsets()}
        }
  @type t :: %{
          name: atom(),
          arity: arity(),
          kind: :def | :defp,
          clauses: [clause_plan()],
          defaults: %{non_neg_integer() => offsets()},
          header?: boolean()
        }

  @doc """
  Plans the lift of the function whose `clauses` (`ModuleScan` clauses, source order)
  are in `text`, or says why it cannot be lifted.
  """
  @spec plan(Text.t(), [ModuleScan.clause()]) :: {:ok, t()} | {:error, String.t()}
  def plan(text, [%{name: name, arity: arity, kind: kind} | _rest] = clauses) do
    with :ok <- liftable(name, kind),
         {:ok, plans} <- clause_plans(text, clauses) do
      defaults = Enum.find_value(plans, %{}, &if(&1.defaults == %{}, do: nil, else: &1.defaults))
      header? = Enum.any?(plans, &(&1.body != nil and &1.defaults != %{}))

      {:ok,
       %{
         name: name,
         arity: arity,
         kind: kind,
         clauses: plans,
         defaults: defaults,
         header?: header?
       }}
    end
  end

  defp liftable(_name, kind) when kind not in [:def, :defp],
    do: {:error, "#{kind} functions are not lifted"}

  defp liftable(name, _kind) do
    if Atom.to_string(name) =~ @identifier,
      do: :ok,
      else: {:error, "function name #{inspect(name)} cannot be lifted"}
  end

  defp clause_plans(text, clauses) do
    case all_ok(clauses, &clause_plan(text, &1)) do
      {:ok, plans} -> {:ok, plans}
      {:error, clause} -> {:error, "a clause head of #{clause.name}/#{clause.arity} is unusual"}
    end
  end

  # `fun` over `items` while it returns `{:ok, value}`; else `{:error, item}`.
  defp all_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        _error -> {:halt, {:error, item}}
      end
    end)
    |> then(fn
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end)
  end

  defp clause_plan(text, %{node: node, kind: kind}) do
    with {:ok, {from, to}} <- node_offsets(text, node),
         {^kind, meta, [head | rest]} <- node,
         {:ok, call} <- head_call(head),
         {:ok, args} <- all_ok(call_args(call), &arg_plan(text, &1)),
         {:ok, body} <- body(text, meta, rest, to) do
      defaults =
        for {%{default: {_f, _t} = offsets}, index} <- Enum.with_index(args),
            into: %{},
            do: {index, offsets}

      {:ok,
       %{from: from, to: to, args: args, body: body, total?: total?(head), defaults: defaults}}
    else
      _other -> :error
    end
  end

  defp head_call({:when, _meta, [call, _guard]}), do: {:ok, call}
  defp head_call({name, _meta, _args} = call) when is_atom(name), do: {:ok, call}
  defp head_call(_head), do: :error

  defp call_args({_name, _meta, args}) when is_list(args), do: args
  defp call_args(_call), do: []

  # A keyword list written without brackets as the last argument cannot take a binding.
  defp arg_plan(_text, arg) when is_list(arg), do: :error

  defp arg_plan(text, {:\\, _meta, [pattern, default]} = arg) do
    with {:ok, {_from, pattern_to}} <- node_offsets(text, pattern),
         {:ok, {_f, stop}} <- node_offsets(text, arg),
         {:ok, offsets} <- node_offsets(text, default) do
      {:ok, %{pattern_to: pattern_to, stop: stop, default: offsets}}
    end
  end

  defp arg_plan(text, pattern) do
    with {:ok, {_from, to}} <- node_offsets(text, pattern),
         do: {:ok, %{pattern_to: to, stop: to, default: nil}}
  end

  defp body(_text, _meta, [], _to), do: {:ok, nil}

  defp body(text, meta, [[{{:__block__, do_meta, [:do]}, _expr} | more]], to) do
    if Keyword.has_key?(meta, :do),
      do: block_body(text, meta, more),
      else: keyword_body(text, do_meta, more, to)
  end

  defp body(_text, _meta, _rest, _to), do: :error

  defp block_body(text, meta, more) do
    with {:ok, do_at} <- position(text, meta[:do]),
         {:ok, end_at} <- position(text, meta[:end]),
         do: {:ok, {if(more == [], do: :block, else: :try), do_at + 2, end_at}}
  end

  # From after `do:` to the clause's end: the expression's own range can start late (the
  # range of `a not in b` starts at `not`). `do:` with `rescue:` and the like is rare
  # enough to be left unlifted.
  defp keyword_body(text, do_meta, [], to) do
    with {:ok, at} <- position(text, do_meta),
         "do:" <- Text.slice(text, at, min(at + 3, to)),
         do: {:ok, {:keyword, at + 3, to}}
  end

  defp keyword_body(_text, _do_meta, _more, _to), do: :error

  defp position(text, meta) when is_list(meta),
    do: Text.offset(text, {meta[:line], meta[:column]})

  defp position(_text, _meta), do: :error

  # Whether the clause matches any arguments: no guard, every argument a variable.
  defp total?({:when, _meta, _args}), do: false

  defp total?(call) do
    Enum.all?(call_args(call), fn
      {:\\, _m, [pattern, _default]} -> variable?(pattern)
      pattern -> variable?(pattern)
    end)
  end

  defp variable?({name, _meta, context}), do: is_atom(name) and is_atom(context)
  defp variable?(_pattern), do: false

  defp node_offsets(text, node) do
    case Sourceror.get_range(node) do
      %{start: start, end: stop} ->
        Text.range_offsets(text, %{
          start: {start[:line], start[:column]},
          end: {stop[:line], stop[:column]}
        })

      nil ->
        :error
    end
  end

  defp token(text, {_form, meta, _args}, expected) do
    with line when is_integer(line) <- meta[:line],
         column when is_integer(column) <- meta[:column],
         {:ok, from} <- Text.offset(text, {line, column}),
         to = from + byte_size(expected),
         true <- to <= byte_size(text.source),
         ^expected <- Text.slice(text, from, to) do
      {:ok, {from, to}}
    else
      _other -> :error
    end
  end

  @doc "Whether the bytes `from..to` lie inside a default argument of the lifted function."
  @spec in_default?(t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def in_default?(plan, from, to) do
    Enum.any?(plan.clauses, fn clause ->
      Enum.any?(clause.defaults, fn {_index, {df, dt}} -> from >= df and to <= dt end)
    end)
  end

  @doc "The name of a lifted mutant's copy of the function."
  @spec helper(atom(), pos_integer()) :: String.t()
  def helper(name, switch) do
    safe = name |> Atom.to_string() |> String.replace("?", "_qm") |> String.replace("!", "_bang")
    "__jg_#{switch}_#{safe}__"
  end

  @doc """
  The edits that lift the function: the dispatch in each clause (and the header, the
  catch-all clause and the attribute snapshots), and the mutants' copies after the last
  clause. `mutants` are `{switch, from, to, replacement}`, consecutive from `first`;
  `inline` are the file's inline edits (those inside a default argument are copied into
  the header). Returns the edits and the switches whose copy could not be written.
  """
  @spec edits(
          t(),
          Text.t(),
          [{pos_integer(), non_neg_integer(), non_neg_integer(), String.t()}],
          [Text.edit()]
        ) :: {[Text.edit()], [pos_integer()]}
  def edits(plan, text, [{first, _f, _t, _r} | _rest] = mutants, inline) do
    group = {:group, Enum.map(mutants, &elem(&1, 0))}

    site = %{
      first: first,
      count: length(mutants),
      name: plan.name,
      args: Enum.map_join(1..plan.arity//1, ", ", &"jg_a#{&1}"),
      group: group
    }

    {copies, snapshots, failed} = copies(plan, text, mutants, first)

    in_place =
      plan.clauses
      |> Enum.with_index()
      |> Enum.flat_map(fn {clause, index} ->
        before =
          snapshot_chunks(snapshots, first, index, group) ++
            if(index == 0, do: header(plan, text, inline, group), else: [])

        clause_edits(clause, plan.header?, site, before)
      end)

    last = List.last(plan.clauses).to
    {in_place ++ [{:replace, last, last, catch_all(plan, site) ++ copies}], failed}
  end

  defp clause_edits(clause, header?, site, before) do
    region = {:region, clause.from, clause.to, site.group}
    inserts = if before == [], do: [], else: [{:replace, clause.from, clause.from, before}]

    case clause.body do
      nil ->
        [region | inserts]

      body ->
        binds =
          clause.args
          |> Enum.with_index(1)
          |> Enum.map(fn {arg, index} -> bind(header?, arg, index, site.group) end)

        [region | inserts] ++ binds ++ [wrap(body, site)]
    end
  end

  # `pattern = jg_aN`; with a header, the default (now in the header) is dropped.
  defp bind(true = _header?, %{default: {_f, _t}} = arg, index, group),
    do: {:replace, arg.pattern_to, arg.stop, [{" = jg_a#{index}", group}]}

  defp bind(_header?, arg, index, group),
    do: {:replace, arg.pattern_to, arg.pattern_to, [{" = jg_a#{index}", group}]}

  defp wrap({kind, from, to}, site) do
    {open, close} =
      case kind do
        :block -> {" (" <> dispatch(site) <> "(", ")" <> branches(site) <> " end) "}
        :try -> {" (" <> dispatch(site) <> "try do", " end" <> branches(site) <> " end) "}
        :keyword -> {" (" <> dispatch(site) <> "(", ")" <> branches(site) <> " end)"}
      end

    {:wrap, from, to, [{open, site.group}], [{close, site.group}], site.group}
  end

  defp dispatch(site),
    do: "case Juggernaut.Peer.Switch.site(#{site.first}, #{site.count}) do 0 -> "

  defp branches(%{first: first, count: count, args: args, name: name}) do
    Enum.map_join(0..(count - 1)//1, fn i ->
      "; #{i + 1} -> #{helper(name, first + i)}(#{args})"
    end)
  end

  defp header(%{header?: false}, _text, _inline, _group), do: []

  defp header(plan, text, inline, group) do
    params =
      1..plan.arity//1
      |> Enum.map(fn index ->
        param("jg_a#{index}", Map.get(plan.defaults, index - 1), text, inline, group)
      end)
      |> Enum.intersperse([{", ", group}])
      |> List.flatten()

    [{"#{plan.kind} #{plan.name}(", group}] ++ params ++ [{"); ", group}]
  end

  defp param(var, nil, _text, _inline, group), do: [{var, group}]

  defp param(var, {from, to}, text, inline, group) do
    inside = Enum.filter(inline, &within?(&1, from, to))
    [{var <> " \\\\ ", group} | Text.render(text, inside, from, to, group)]
  end

  defp within?({:wrap, f, t, _p, _s, _o}, from, to), do: f >= from and t <= to
  defp within?(_edit, _from, _to), do: false

  # Arguments no clause matches: at switch 0, the error the function raises as written.
  defp catch_all(plan, site) do
    case plan.clauses |> Enum.filter(& &1.body) |> List.last() do
      %{total?: false} ->
        [
          {"\n#{plan.kind} #{plan.name}(#{site.args}), do: (" <>
             dispatch(site) <>
             ":erlang.error(:function_clause, [#{site.args}])" <> branches(site) <> " end)",
           site.group}
        ]

      _total ->
        []
    end
  end

  defp snapshot_chunks(snapshots, first, index, group) do
    for {^index, attribute} <- Enum.sort(snapshots),
        do: {"@#{snapshot(first, index)}#{attribute} @#{attribute}; ", group}
  end

  defp snapshot(first, index), do: "jg_#{first}_#{index}_"

  defp copies(plan, text, mutants, first) do
    {chunks, snapshots, failed} =
      Enum.reduce(mutants, {[], MapSet.new(), []}, fn mutant, {chunks, snapshots, failed} ->
        switch = elem(mutant, 0)

        case copy(plan, text, mutant, first) do
          {:ok, copy, read} ->
            {[{"\n" <> copy, {:branch, [switch]}} | chunks], MapSet.union(snapshots, read),
             failed}

          :error ->
            {chunks, snapshots, [switch | failed]}
        end
      end)

    {Enum.reverse(chunks), snapshots, Enum.reverse(failed)}
  end

  # Every clause with a body (a header is not copied: copies get every argument).
  defp copy(plan, text, {switch, from, to, replacement}, first) do
    new_name = helper(plan.name, switch)

    bodied =
      for {clause, index} <- Enum.with_index(plan.clauses), clause.body, do: {clause, index}

    renamed =
      all_ok(bodied, fn {clause, index} ->
        text
        |> mutated_clause(clause, from, to, replacement)
        |> rename(plan.kind, plan.name, new_name, snapshot(first, index))
        |> then(fn
          {:ok, renamed, read} -> {:ok, {renamed, MapSet.new(read, &{index, &1})}}
          :error -> :error
        end)
      end)

    case renamed do
      {:ok, clauses} ->
        code = clauses |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 == "")) |> Enum.join("\n")

        {:ok, code,
         clauses |> Enum.map(&elem(&1, 1)) |> Enum.reduce(MapSet.new(), &MapSet.union/2)}

      {:error, _clause} ->
        :error
    end
  end

  defp mutated_clause(text, clause, from, to, replacement) do
    if from >= clause.from and to <= clause.to do
      Text.slice(text, clause.from, from) <> replacement <> Text.slice(text, to, clause.to)
    else
      Text.slice(text, clause.from, clause.to)
    end
  end

  @doc """
  `clause` (the text of one `def`/`defp` clause) as a private clause named `new_name`
  that takes every argument (default arguments dropped); an empty clause (dropped by its
  mutant) stays empty. With an `attribute_prefix`, each module attribute the clause reads
  is read as `@<prefix><name>` instead, and the names read are returned. `:error` when
  the text does not parse as one clause of `name`.
  """
  @spec rename(String.t(), atom(), atom(), String.t(), String.t() | nil) ::
          {:ok, String.t(), [atom()]} | :error
  def rename(clause, kind, name, new_name, attribute_prefix \\ nil) do
    if String.trim(clause) == "",
      do: {:ok, "", []},
      else: rename_clause(Text.new(clause), kind, name, new_name, attribute_prefix)
  end

  defp rename_clause(text, kind, name, new_name, attribute_prefix) do
    with {:ok, {^kind, _meta, [head | _rest]} = node} <- Sourceror.parse_string(text.source),
         {:ok, keyword} <- token(text, node, Atom.to_string(kind)),
         {:ok, call} <- head_call(head),
         {:ok, ^name, args} <- ModuleScan.head_call(call),
         {:ok, name_at} <- token(text, call, Atom.to_string(name)),
         {:ok, drops} <- all_ok(defaults(args), &default_drop(text, &1)),
         {:ok, reads} <- attribute_edits(text, node, attribute_prefix) do
      reads = Enum.reject(reads, fn {_attribute, edit} -> dropped?(edit, drops) end)

      edits =
        [
          {:replace, elem(keyword, 0), elem(keyword, 1), [{"defp", nil}]},
          {:replace, elem(name_at, 0), elem(name_at, 1), [{new_name, nil}]}
        ] ++ drops ++ Enum.map(reads, &elem(&1, 1))

      rendered = text |> Text.render_all(edits) |> Text.to_binary()
      {:ok, rendered, reads |> Enum.map(&elem(&1, 0)) |> Enum.uniq()}
    else
      _other -> :error
    end
  end

  defp defaults(args), do: Enum.filter(args, &match?({:\\, _meta, [_pattern, _default]}, &1))

  defp default_drop(text, arg) do
    with {:ok, plan} <- arg_plan(text, arg),
         do: {:ok, {:replace, plan.pattern_to, plan.stop, []}}
  end

  # A read inside a dropped default is not in the copy.
  defp dropped?({:replace, from, to, _chunks}, drops),
    do: Enum.any?(drops, fn {:replace, df, dt, _none} -> from >= df and to <= dt end)

  defp attribute_edits(_text, _node, nil), do: {:ok, []}

  defp attribute_edits(text, node, prefix) do
    node
    |> attribute_reads()
    |> all_ok(fn {attribute, read} ->
      with {:ok, {from, to}} <- node_offsets(text, read),
           do: {:ok, {attribute, {:replace, from, to, [{"@#{prefix}#{attribute}", nil}]}}}
    end)
    |> case do
      {:ok, reads} -> {:ok, reads}
      {:error, _read} -> :error
    end
  end

  # `@name` reads, outside quoted code (which reads nothing where it is written).
  defp attribute_reads({:quote, _meta, _args}), do: []

  defp attribute_reads({:@, _meta, [{attribute, _m, context}]} = read)
       when is_atom(attribute) and is_atom(context),
       do: [{attribute, read}]

  defp attribute_reads({form, _meta, args}) when is_list(args),
    do: attribute_reads(form) ++ Enum.flat_map(args, &attribute_reads/1)

  defp attribute_reads({left, right}), do: attribute_reads(left) ++ attribute_reads(right)
  defp attribute_reads(list) when is_list(list), do: Enum.flat_map(list, &attribute_reads/1)
  defp attribute_reads(_other), do: []
end
