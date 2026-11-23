defmodule Juggernaut.Schemata.Lift do
  @moduledoc """
  Lifted dispatch for mutants a `case` cannot stand in for: patterns, guards, dropped
  clauses, pipe stages (`DESIGN.md` §10.3).

  A lifted function `f/2` keeps its name, kind and arity in a dispatcher written where
  its first clause was (so `@doc`, `@spec` and `@impl` stay with it):

      def f(jg_a1, jg_a2), do: (case Juggernaut.Peer.Switch.site(17, 2) do 0 -> __jg_0_f__(jg_a1, jg_a2); 1 -> __jg_17_f__(jg_a1, jg_a2); 2 -> __jg_18_f__(jg_a1, jg_a2) end); defp __jg_0_f__(a, b) ...

  Its clauses become `defp __jg_0_f__` in place, and each lifted mutant gets a copy of
  every clause with only that mutant applied, renamed `__jg_<switch>_f__`, written after
  the last clause. Exports never change: only private functions are added.

  Default arguments move to the dispatcher (so the helpers always get every argument);
  a mutant inside a default argument therefore cannot be lifted (`plan/3` lists them).
  Inline sites inside a default are rendered into the dispatcher's copy as well.
  """

  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Schemata.Text

  @identifier ~r/^[a-z_][a-zA-Z0-9_]*[?!]?$/

  @type clause_plan :: %{
          from: non_neg_integer(),
          to: non_neg_integer(),
          keyword: {non_neg_integer(), non_neg_integer()},
          name: {non_neg_integer(), non_neg_integer()},
          defaults: %{non_neg_integer() => {non_neg_integer(), non_neg_integer()}}
        }
  @type t :: %{
          name: atom(),
          arity: arity(),
          kind: :def | :defp,
          clauses: [clause_plan()],
          defaults: %{non_neg_integer() => {non_neg_integer(), non_neg_integer()}}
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
      {:ok, %{name: name, arity: arity, kind: kind, clauses: plans, defaults: defaults}}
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
    clauses
    |> Enum.reduce_while({:ok, []}, fn clause, {:ok, acc} ->
      case clause_plan(text, clause) do
        {:ok, plan} -> {:cont, {:ok, [plan | acc]}}
        :error -> {:halt, {:error, "a clause head of #{clause.name}/#{clause.arity} is unusual"}}
      end
    end)
    |> then(fn
      {:ok, plans} -> {:ok, Enum.reverse(plans)}
      error -> error
    end)
  end

  defp clause_plan(text, %{node: node, kind: kind, name: name}) do
    with {:ok, {from, to}} <- node_offsets(text, node),
         {:ok, keyword} <- token(text, node, Atom.to_string(kind)),
         {^kind, _meta, [head | _rest]} <- node,
         {:ok, call} <- head_call(head),
         {:ok, name_at} <- token(text, call, Atom.to_string(name)) do
      {:ok,
       %{from: from, to: to, keyword: keyword, name: name_at, defaults: defaults(text, call)}}
    else
      _other -> :error
    end
  end

  defp head_call({:when, _meta, [call, _guard]}), do: {:ok, call}
  defp head_call({name, _meta, _args} = call) when is_atom(name), do: {:ok, call}
  defp head_call(_head), do: :error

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

  defp defaults(text, {_name, _meta, args}) when is_list(args) do
    for {{:\\, _m, [_pattern, default]}, index} <- Enum.with_index(args),
        {:ok, offsets} <- [node_offsets(text, default)],
        into: %{},
        do: {index, offsets}
  end

  defp defaults(_text, _call), do: %{}

  @doc "Whether the bytes `from..to` lie inside a default argument of the lifted function."
  @spec in_default?(t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def in_default?(plan, from, to) do
    Enum.any?(plan.clauses, fn clause ->
      Enum.any?(clause.defaults, fn {_index, {df, dt}} -> from >= df and to <= dt end)
    end)
  end

  @doc "The name of the helper holding the original clauses (`0`) or a mutant's copy."
  @spec helper(atom(), non_neg_integer()) :: String.t()
  def helper(name, switch) do
    safe = name |> Atom.to_string() |> String.replace("?", "_qm") |> String.replace("!", "_bang")
    "__jg_#{switch}_#{safe}__"
  end

  @doc """
  The edits that lift the function: the dispatcher and the renamed clauses in place, and
  the mutants' copies after the last clause. `mutants` are `{switch, from, to,
  replacement}`, consecutive from `first`; `inline` are the file's inline edits (those
  inside a default argument are copied into the dispatcher). Returns the edits and the
  switches whose copy could not be written.
  """
  @spec edits(
          t(),
          Text.t(),
          [{pos_integer(), non_neg_integer(), non_neg_integer(), String.t()}],
          [Text.edit()]
        ) :: {[Text.edit()], [pos_integer()]}
  def edits(plan, text, [{first, _f, _t, _r} | _rest] = mutants, inline) do
    switches = Enum.map(mutants, &elem(&1, 0))
    group = {:group, switches}
    [head | tail] = plan.clauses

    in_place =
      Enum.flat_map(plan.clauses, fn clause ->
        [
          {:region, clause.from, clause.to, group},
          {:replace, elem(clause.name, 0), elem(clause.name, 1), [{helper(plan.name, 0), group}]}
        ]
      end)

    dispatcher = dispatcher(plan, text, first, length(mutants), inline, group)
    keywords = [{:replace, elem(head.keyword, 0), elem(head.keyword, 1), dispatcher}]

    keywords =
      keywords ++
        Enum.map(tail, &{:replace, elem(&1.keyword, 0), elem(&1.keyword, 1), [{"defp", group}]})

    {copies, failed} = copies(plan, text, mutants)
    last = List.last(plan.clauses).to
    {in_place ++ keywords ++ [{:replace, last, last, copies}], failed}
  end

  defp dispatcher(plan, text, first, count, inline, group) do
    vars = for i <- 1..plan.arity//1, do: "jg_a#{i}"
    args = Enum.join(vars, ", ")

    params =
      vars
      |> Enum.with_index()
      |> Enum.map(fn {var, index} ->
        param(var, Map.get(plan.defaults, index), text, inline, group)
      end)
      |> Enum.intersperse([{", ", group}])
      |> List.flatten()

    branches =
      for i <- 1..count//1,
          do: "; #{i} -> #{helper(plan.name, first + i - 1)}(#{args})"

    [{"#{plan.kind} #{plan.name}(", group}] ++
      params ++
      [
        {"), do: (case Juggernaut.Peer.Switch.site(#{first}, #{count}) do 0 -> " <>
           "#{helper(plan.name, 0)}(#{args})" <> Enum.join(branches) <> " end); defp", group}
      ]
  end

  defp param(var, nil, _text, _inline, group), do: [{var, group}]

  defp param(var, {from, to}, text, inline, group) do
    inside = Enum.filter(inline, &within?(&1, from, to))
    [{var <> " \\\\ ", group} | Text.render(text, inside, from, to, group)]
  end

  defp within?({:wrap, f, t, _p, _s, _o}, from, to), do: f >= from and t <= to
  defp within?(_edit, _from, _to), do: false

  defp copies(plan, text, mutants) do
    {chunks, failed} =
      Enum.reduce(mutants, {[], []}, fn {switch, _f, _t, _r} = mutant, {chunks, failed} ->
        case copy(plan, text, mutant) do
          {:ok, copy} -> {[{"\n" <> copy, {:branch, [switch]}} | chunks], failed}
          :error -> {chunks, [switch | failed]}
        end
      end)

    {Enum.reverse(chunks), Enum.reverse(failed)}
  end

  defp copy(plan, text, {switch, from, to, replacement}) do
    plan.clauses
    |> Enum.reduce_while({:ok, []}, fn clause, {:ok, acc} ->
      mutated = mutated_clause(text, clause, from, to, replacement)

      case rename(mutated, plan.kind, plan.name, helper(plan.name, switch)) do
        {:ok, renamed} -> {:cont, {:ok, [renamed | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> then(fn
      {:ok, clauses} ->
        {:ok, clauses |> Enum.reverse() |> Enum.reject(&(&1 == "")) |> Enum.join("\n")}

      :error ->
        :error
    end)
  end

  defp mutated_clause(text, clause, from, to, replacement) do
    if from >= clause.from and to <= clause.to do
      Text.slice(text, clause.from, from) <> replacement <> Text.slice(text, to, clause.to)
    else
      Text.slice(text, clause.from, clause.to)
    end
  end

  @doc """
  `clause` (the text of one `def`/`defp` clause) as a private clause named `new_name`;
  an empty clause (dropped by its mutant) stays empty. `:error` when the text does not
  parse as one clause of `name`.
  """
  @spec rename(String.t(), atom(), atom(), String.t()) :: {:ok, String.t()} | :error
  def rename(clause, kind, name, new_name) do
    if String.trim(clause) == "" do
      {:ok, ""}
    else
      text = Text.new(clause)

      with {:ok, {^kind, _meta, [head | _rest]} = node} <- Sourceror.parse_string(clause),
           {:ok, keyword} <- token(text, node, Atom.to_string(kind)),
           {:ok, call} <- head_call(head),
           {:ok, ^name, _args} <- ModuleScan.head_call(call),
           {:ok, name_at} <- token(text, call, Atom.to_string(name)) do
        edits = [
          {:replace, elem(keyword, 0), elem(keyword, 1), [{"defp", nil}]},
          {:replace, elem(name_at, 0), elem(name_at, 1), [{new_name, nil}]}
        ]

        {:ok, text |> Text.render_all(edits) |> Text.to_binary()}
      else
        _other -> :error
      end
    end
  end
end
