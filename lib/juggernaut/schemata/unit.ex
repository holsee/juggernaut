defmodule Juggernaut.Schemata.Unit do
  @moduledoc """
  One file's metamutant (design notes §10.3, §10.4): its live mutants, how each is
  switched (`Juggernaut.Schemata.Site`), the lifted functions
  (`Juggernaut.Schemata.Lift`), the mutants taken out (with the status and the
  reason) and the rendered source with its span map.

  Each unit owns a fixed block of switches from `base`, of at least `size`, so taking mutants out
  of one file renumbers only that file and the others' rendered text stays the same (and
  Mix does not recompile them). Within the block, sites are numbered in source order and
  the mutants of one site consecutively, as `Juggernaut.Peer.Switch.site/2` needs.

  Inline sites whose ranges cross (rather than nest) cannot both be wrapped: the later
  one is lifted instead.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Mutator.ModuleScan
  alias Juggernaut.Schemata.Lift
  alias Juggernaut.Schemata.Site
  alias Juggernaut.Schemata.Text

  # Dialyzer on Elixir 1.20 and OTP 29 reports a MapSet built here and passed on to MapSet
  # functions as a mismatch with its opaque type. The MapSets are used only through the MapSet
  # API, so these are false positives; only these functions are excused.
  @dialyzer {:no_opaque, demote_crossing: 1, crossing: 3}

  @in_default "a mutant in a default argument of a lifted function is never reached"
  @no_parse "the file does not parse"
  @not_in_file "its location is not in the file"

  @enforce_keys [:file, :text, :base, :size]
  defstruct [
    :file,
    :text,
    :base,
    :size,
    live: [],
    lifts: %{},
    functions: %{},
    excluded: %{},
    rounds: 0,
    verbatim?: false,
    bisect: nil,
    bisected: %{},
    bisect_compiles: 0,
    rendered: nil,
    spans: [],
    switches: %{},
    sites: %{}
  ]

  @typedoc "A mutant taken out: proven not to compile, or given up on unproven."
  @type excluded_status :: :compile_error | :unproven
  @type entry :: %{
          mutant: Mutant.t(),
          from: non_neg_integer(),
          to: non_neg_integer(),
          kind: :inline | {:lift, {module(), atom(), arity()}}
        }
  @type t :: %__MODULE__{
          file: String.t(),
          text: Text.t(),
          base: pos_integer(),
          size: non_neg_integer(),
          live: [entry()],
          lifts: %{{module(), atom(), arity()} => Lift.t()},
          functions: %{{module(), atom(), arity()} => [ModuleScan.clause()]},
          excluded: %{
            String.t() => %{mutant: Mutant.t(), status: excluded_status(), reason: String.t()}
          },
          rounds: non_neg_integer(),
          verbatim?: boolean(),
          bisect: Juggernaut.Schemata.Bisect.state() | nil,
          bisected: %{{module(), atom(), arity()} => non_neg_integer()},
          bisect_compiles: non_neg_integer(),
          rendered: binary() | nil,
          spans: [Text.span()],
          switches: %{String.t() => pos_integer()},
          sites: %{pos_integer() => [pos_integer()]}
        }

  @doc """
  The unit of `file` (its `source` and its mutants), with switches from `base`. Ignored
  mutants are not compiled and are left out.
  """
  @spec new(String.t(), String.t(), [Mutant.t()], pos_integer()) :: t()
  def new(file, source, mutants, base) do
    text = Text.new(source)
    mutants = Enum.reject(mutants, & &1.ignore)
    unit = %__MODULE__{file: file, text: text, base: base, size: length(mutants)}

    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        classify(unit, mutants, ast)

      {:error, _reason} ->
        verbatim(%{unit | live: entries_unclassified(mutants)}, @no_parse)
    end
  end

  defp entries_unclassified(mutants),
    do: Enum.map(mutants, &%{mutant: &1, from: 0, to: 0, kind: :inline})

  defp classify(unit, mutants, ast) do
    modules = ModuleScan.modules(ast)

    clauses =
      for info <- modules,
          c <- info.clauses,
          into: %{},
          do: {{c.module, c.name, c.arity, c.index}, c}

    functions =
      modules |> Enum.flat_map(& &1.clauses) |> Enum.group_by(&{&1.module, &1.name, &1.arity})

    {unit, pending} =
      Enum.reduce(mutants, {unit, []}, fn mutant, {unit, acc} ->
        {name, arity} = mutant.function
        clause = Map.get(clauses, {mutant.module, name, arity, mutant.clause})

        case {Text.range_offsets(unit.text, mutant.location), Site.classify(mutant, clause)} do
          {:error, _kind} -> {exclude_one(unit, mutant, @not_in_file), acc}
          {_offsets, {:excluded, reason}} -> {exclude_one(unit, mutant, reason), acc}
          {{:ok, {from, to}}, kind} -> {unit, [{mutant, from, to, kind} | acc]}
        end
      end)

    pending
    |> Enum.reverse()
    |> demote_crossing()
    |> Enum.reduce(%{unit | functions: functions}, &place(&2, &1))
    |> then(&%{&1 | live: Enum.reverse(&1.live)})
  end

  # Inline sites must nest or be disjoint; a site crossing an earlier one is lifted.
  defp demote_crossing(pending) do
    inline =
      pending |> Enum.filter(&(elem(&1, 3) == :inline)) |> Enum.map(&{elem(&1, 1), elem(&1, 2)})

    ranges = inline |> Enum.uniq() |> Enum.sort_by(fn {from, to} -> {from, -to} end)
    crossing = crossing(ranges, [], MapSet.new())

    Enum.map(pending, fn {m, from, to, kind} = item ->
      if kind == :inline and MapSet.member?(crossing, {from, to}),
        do: {m, from, to, :lift},
        else: item
    end)
  end

  defp crossing([], _stack, acc), do: acc

  defp crossing([{from, to} = range | rest], stack, acc) do
    stack = Enum.drop_while(stack, fn {_f, t} -> t <= from end)

    case stack do
      [{_f, t} | _] when to > t -> crossing(rest, stack, MapSet.put(acc, range))
      _nested_or_top -> crossing(rest, [range | stack], acc)
    end
  end

  defp place(unit, {mutant, from, to, :inline}),
    do: %{unit | live: [%{mutant: mutant, from: from, to: to, kind: :inline} | unit.live]}

  defp place(unit, {mutant, from, to, :lift}) do
    case lifted(unit, mutant, from, to) do
      {:ok, entry, unit} -> %{unit | live: [entry | unit.live]}
      {:excluded, unit} -> unit
    end
  end

  # The mutant as a lifted entry, or the unit with it left out (with the reason).
  defp lifted(unit, mutant, from, to) do
    {name, arity} = mutant.function
    key = {mutant.module, name, arity}

    case lift_plan(unit, key) do
      {:ok, plan, unit} ->
        if Lift.in_default?(plan, from, to),
          do: {:excluded, exclude_one(unit, mutant, @in_default)},
          else: {:ok, %{mutant: mutant, from: from, to: to, kind: {:lift, key}}, unit}

      {:error, reason, unit} ->
        {:excluded,
         exclude_one(unit, mutant, "its function cannot be lifted: " <> reason, :unproven)}
    end
  end

  defp lift_plan(unit, key) do
    case Map.fetch(unit.lifts, key) do
      {:ok, plan} ->
        {:ok, plan, unit}

      :error ->
        case Lift.plan(unit.text, Map.get(unit.functions, key, [])) do
          {:ok, plan} -> {:ok, plan, %{unit | lifts: Map.put(unit.lifts, key, plan)}}
          {:error, reason} -> {:error, reason, unit}
        end
    end
  end

  @doc """
  Whether `reason`, an excluded mutant's, is a known limit of the build (HOL-382): a
  mutant it cannot include by design (in a macro body, in a default argument of a lifted
  function, in a clause or at a location not in the file, or in a file that does not
  parse), not one the compiler rejected, which is a mutator bug or, inside a macro's own
  language, a macro to list in `raw_calls`.
  """
  @spec limit?(String.t() | nil) :: boolean()
  def limit?(reason), do: reason in [@in_default, @no_parse, @not_in_file | site_limits()]

  # Every mutant `Site.classify/2` excludes is a limit: one with no clause in the file, or
  # one in a macro body. Its reasons are asked of it, so they are written once.
  defp site_limits,
    do:
      for(clause <- [nil, %{kind: :defmacro}], do: elem(Site.classify(struct(Mutant), clause), 1))

  defp exclude_one(unit, mutant, reason, status \\ :compile_error) do
    excluded = %{mutant: mutant, status: status, reason: reason}
    # juggernaut:ignore[map_keyword] a key is excluded once: exclude/4 takes live mutants only
    %{unit | excluded: Map.put(unit.excluded, mutant.key, excluded)}
  end

  @doc """
  Takes the mutants with `keys` out of the unit, with `reason` and `status`: `:compile_error`
  (the default) when they are proven not to compile, `:unproven` when nothing was proven.
  """
  @spec exclude(t(), [String.t()], String.t(), excluded_status()) :: t()
  def exclude(%__MODULE__{} = unit, keys, reason, status \\ :compile_error) do
    keys = MapSet.new(keys)
    {out, live} = Enum.split_with(unit.live, &MapSet.member?(keys, &1.mutant.key))
    unit = Enum.reduce(out, %{unit | live: live}, &exclude_one(&2, &1.mutant, reason, status))
    # juggernaut:ignore[operand_swap] order only: Map.take/2 takes the keys in any order
    %{unit | lifts: Map.take(unit.lifts, live_lifts(live ++ parked(unit))), rendered: nil}
  end

  defp live_lifts(live), do: for(%{kind: {:lift, key}} <- live, uniq: true, do: key)

  # Mutants a bisection holds back from this compile keep their lift plans.
  defp parked(%__MODULE__{bisect: nil}), do: []
  defp parked(%__MODULE__{bisect: %{queue: queue}}), do: List.flatten(queue)

  @doc """
  Poison isolation's step for the mutants with `keys`: an inline one is moved into a
  lifted copy of its function (its site cannot take a `case`, as inside a macro's
  argument, but the mutant alone may compile); a lifted one is taken out with `reason`.
  """
  @spec lift_or_exclude(t(), [String.t()], String.t()) :: t()
  def lift_or_exclude(%__MODULE__{} = unit, keys, reason) do
    keys = MapSet.new(keys)

    {inline, lifted} =
      unit.live
      |> Enum.filter(&MapSet.member?(keys, &1.mutant.key))
      |> Enum.split_with(&(&1.kind == :inline))

    unit = exclude(unit, Enum.map(lifted, & &1.mutant.key), reason)
    moving = MapSet.new(inline, & &1.mutant.key)

    {live, unit} =
      Enum.flat_map_reduce(unit.live, unit, fn entry, unit ->
        if MapSet.member?(moving, entry.mutant.key),
          do: relift(unit, entry),
          else: {[entry], unit}
      end)

    %{unit | live: live, rendered: nil}
  end

  defp relift(unit, entry) do
    case lifted(unit, entry.mutant, entry.from, entry.to) do
      {:ok, entry, unit} -> {[entry], unit}
      {:excluded, unit} -> {[], unit}
    end
  end

  @doc """
  Takes every live mutant out with `reason` and `status` (as `exclude/4`): the file is
  compiled as written.
  """
  @spec verbatim(t(), String.t(), excluded_status()) :: t()
  def verbatim(%__MODULE__{} = unit, reason, status \\ :compile_error) do
    unit = exclude(unit, Enum.map(unit.live, & &1.mutant.key), reason, status)
    %{unit | verbatim?: true}
  end

  @doc "Whether the unit's rendered source differs from the file as written."
  @spec metamutant?(t()) :: boolean()
  def metamutant?(%__MODULE__{live: live}), do: live != []

  @doc """
  Renders the unit: assigns switches and writes the metamutant source and its span map.
  A lifted mutant whose copy cannot be written is taken out first.
  """
  @spec render(t()) :: t()
  def render(%__MODULE__{live: []} = unit),
    do: %{unit | rendered: unit.text.source, spans: [], switches: %{}, sites: %{}}

  def render(%__MODULE__{} = unit) do
    groups = groups(unit)
    inline = for {:inline, range, entries} <- groups, do: wrap(range, entries)

    {lifted, failed} =
      groups
      |> Enum.filter(&match?({{:lift, _key}, _from, _entries}, &1))
      |> Enum.reduce({[], []}, fn {{:lift, key}, _from, entries}, {edits, failed} ->
        tuples = Enum.map(entries, &{&1.switch, &1.from, &1.to, &1.mutant.replacement})
        {more, bad} = Lift.edits(Map.fetch!(unit.lifts, key), unit.text, tuples, inline)
        {edits ++ more, failed ++ bad}
      end)

    case failed do
      [] ->
        finish(unit, groups, inline ++ lifted)

      _some ->
        unit |> exclude(failed_keys(groups, failed), "its lifted copy does not parse") |> render()
    end
  end

  defp failed_keys(groups, failed) do
    for {_kind, _at, entries} <- groups, e <- entries, e.switch in failed, do: e.mutant.key
  end

  defp finish(unit, groups, edits) do
    chunks = Text.render_all(unit.text, edits)

    %{
      unit
      | rendered: Text.to_binary(chunks),
        spans: Text.spans(chunks),
        switches:
          for({_k, _a, entries} <- groups, e <- entries, into: %{}, do: {e.mutant.key, e.switch}),
        sites:
          for(
            {_kind, _at, [first | _] = entries} <- groups,
            into: %{},
            do: {first.switch, Enum.map(entries, & &1.switch)}
          )
    }
  end

  # Sites in source order (a lifted function at its first clause), switches consecutive.
  defp groups(unit) do
    inline =
      unit.live
      |> Enum.filter(&(&1.kind == :inline))
      |> Enum.group_by(&{&1.from, &1.to})
      |> Enum.map(fn {range, entries} -> {:inline, range, entries} end)

    lifted =
      unit.live
      |> Enum.filter(&match?({:lift, _key}, &1.kind))
      |> Enum.group_by(& &1.kind)
      |> Enum.map(fn {{:lift, key} = kind, entries} ->
        {kind, hd(Map.fetch!(unit.lifts, key).clauses).from, entries}
      end)

    (inline ++ lifted)
    |> Enum.sort_by(&group_order/1)
    |> Enum.map_reduce(unit.base, fn {kind, at, entries}, next ->
      {numbered, next} = Enum.map_reduce(entries, next, &{Map.put(&1, :switch, &2), &2 + 1})
      {{kind, at, numbered}, next}
    end)
    |> elem(0)
  end

  defp group_order({:inline, {from, to}, _entries}), do: {from, 1, -to}
  defp group_order({{:lift, _key}, from, _entries}), do: {from, 0, 0}

  defp wrap({from, to}, [first | _] = entries) do
    switches = Enum.map(entries, & &1.switch)
    group = {:group, switches}

    branches =
      entries
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {entry, i} ->
        [
          {"; #{i} -> (", group},
          {entry.mutant.replacement, {:branch, [entry.switch]}},
          {")", group}
        ]
      end)

    prefix = [
      {"(case Juggernaut.Peer.Switch.site(#{first.switch}, #{length(entries)}) do 0 -> (", group}
    ]

    {:wrap, from, to, prefix, [{")", group} | branches] ++ [{" end)", group}], group}
  end

  @doc "The live mutants with their switches (after `render/1`)."
  @spec switched(t()) :: [Mutant.t()]
  def switched(%__MODULE__{} = unit),
    do: Enum.map(unit.live, &%{&1.mutant | switch: Map.fetch!(unit.switches, &1.mutant.key)})

  @doc "The keys of the live mutants a list of switches names."
  @spec keys(t(), [pos_integer()]) :: [String.t()]
  def keys(%__MODULE__{switches: switches}, list) do
    wanted = MapSet.new(list)
    for {key, switch} <- switches, MapSet.member?(wanted, switch), do: key
  end
end
