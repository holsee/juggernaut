defmodule Juggernaut.WarmSafe do
  @moduledoc """
  Warm-safe declarations (design notes §10.8, §7.5): the committed file
  `.juggernaut.warm_safe.json`, in which a person says that the boot-set mutants of a
  function may be settled on a warm worker instead of a fresh boot each.

  A boot-set mutant's code runs while the app starts, so the boot lane gives it a fresh
  worker of its own. A warm worker booted with the mutant off: state boot built from the
  function (a value kept in `:persistent_term`, a parsed config) comes from the original
  code while the tests call the mutated one, so a warm result can differ from a real
  boot's. A declaration is the claim that it does not, for one function, and it must rest
  on evidence: pairs of a warm result and a fresh boot's result for the same mutant
  (`pairs/2` from a recorded run, `mix juggernaut.advise --verify` for a sample), every
  one of which agreed, for the function as it is now (its hash, the hash a triage claim
  rests on, `Juggernaut.Cache.Footprint`).

  A declaration's state against the code now (`state/3`):

    * `:lapsed` - the function's hash changed (or it is gone): the mutants boot fresh;
    * `:unacked` - the function is core and no human has acknowledged the declaration:
      the mutants boot fresh;
    * `:applies` - in the inner and gate lanes, the function's boot-set mutants that tests
      run again after boot are settled on a warm worker. The release lane ignores every
      declaration and boots each boot-set mutant fresh.

  Declaring and acknowledging are a person's decisions: both are refused when
  `JUGGERNAUT_ACTOR` (or the `--as` name) starts with `agent`. A declaration made again
  for the same function replaces the old one and drops its acknowledgement.
  """

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Store

  @file_name ".juggernaut.warm_safe.json"
  @format 1
  @keys ~w(function name file function_hash reason evidence by at core ack)

  defstruct entries: []

  @type entry :: %{String.t() => term()}
  @type t :: %__MODULE__{entries: [entry()]}
  @type state :: :applies | :unacked | :lapsed
  @typedoc """
  One mutant run both ways: `warm` on a worker booted with it off, `fresh` on a boot with
  it on from the start, each `:killed` or `:survived`; `hash` is the function's hash the
  run saw, `source` the run (or verification) it came from.
  """
  @type pair :: %{
          id: String.t(),
          function: String.t(),
          file: String.t(),
          hash: String.t(),
          warm: :killed | :survived,
          fresh: :killed | :survived,
          source: String.t()
        }

  @doc "The declarations file of the project at `root`."
  @spec path(Path.t()) :: Path.t()
  def path(root), do: Path.join(root, @file_name)

  @doc "The declarations file's name, relative to the project root."
  @spec file_name() :: String.t()
  def file_name, do: @file_name

  @doc "The declarations of the project at `root`: none when there is no file."
  @spec read(Path.t()) :: {:ok, t()} | {:error, Error.t()}
  def read(root) do
    file = path(root)
    if File.exists?(file), do: file |> Store.read_json() |> parsed(), else: {:ok, %__MODULE__{}}
  end

  defp parsed({:ok, %{"format" => @format, "entries" => entries}}) when is_list(entries) do
    if Enum.all?(entries, &valid_entry?/1),
      do: {:ok, %__MODULE__{entries: sorted(entries)}},
      else: config_error("an entry lacks a function, file, reason or function_hash")
  end

  defp parsed({:ok, %{"format" => format}}) when format != @format,
    do: config_error("format #{inspect(format)} is not supported (expected #{@format})")

  defp parsed({:ok, _other}), do: config_error(~s(expected {"format": 1, "entries": [...]}))
  defp parsed({:error, message}), do: config_error(message)

  defp valid_entry?(entry) when is_map(entry),
    do: Enum.all?(~w(function file reason function_hash), &is_binary(entry[&1]))

  defp valid_entry?(_entry), do: false

  defp config_error(message),
    do: {:error, Error.config("#{@file_name}: #{message}", %{file: @file_name})}

  @doc "Writes `declarations` to the project at `root` (sorted, pretty-printed, atomic)."
  @spec write(Path.t(), t()) :: :ok | {:error, Error.t()}
  def write(root, %__MODULE__{} = declarations) do
    root = Path.expand(root)
    guard = [root: root, caller: "mix juggernaut.advise", project: true]

    case Store.write_atomic(path(root), [encode(declarations), "\n"], guard) do
      :ok ->
        :ok

      {:error, %Error{} = refused} ->
        {:error, refused}

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot write #{@file_name}: #{inspect(reason)}", %{
           category: "filesystem",
           # juggernaut:ignore[atom] false is the default, stated as every error states it
           retry: false
         })}
    end
  end

  @doc "The file's text: entries sorted by function, keys in a fixed order, 2-space indent."
  @spec encode(t()) :: String.t()
  def encode(%__MODULE__{entries: entries}) do
    Jason.OrderedObject.new([
      {"format", @format},
      {"entries", Enum.map(sorted(entries), &ordered/1)}
    ])
    |> Jason.encode!(pretty: true)
  end

  defp ordered(entry) do
    known = for key <- @keys, Map.has_key?(entry, key), do: {key, entry[key]}
    Jason.OrderedObject.new(known ++ Enum.sort(Map.drop(entry, @keys)))
  end

  defp sorted(entries), do: Enum.sort_by(entries, & &1["function"])

  @doc """
  `declarations` with `function` (a `Juggernaut.Cache.Footprint.key/3`) declared
  warm-safe on `evidence` (`evidence/2`, which must allow it), for `reason`, by `by` at
  `at`, resting on the function's current `hash`.
  """
  @spec declare(t(), map(), String.t(), String.t() | nil, String.t()) :: t()
  def declare(%__MODULE__{} = declarations, evidence, reason, by, at) do
    entry = %{
      "function" => evidence.function,
      "name" => name(evidence.function),
      "file" => evidence.file,
      "function_hash" => evidence.hash,
      "reason" => reason,
      "evidence" => %{
        "pairs" => evidence.pairs,
        "killed" => evidence.killed,
        "survived" => evidence.survived,
        "sources" => evidence.sources,
        "mutants" => evidence.mutants
      },
      "by" => by,
      "at" => at,
      "core" => evidence.core?,
      "ack" => nil
    }

    others = Enum.reject(declarations.entries, &(&1["function"] == evidence.function))
    %{declarations | entries: sorted([entry | others])}
  end

  @doc "`declarations` without the one on `function`."
  @spec revoke(t(), String.t()) :: t()
  def revoke(%__MODULE__{} = declarations, function),
    do: %{
      declarations
      | entries: Enum.reject(declarations.entries, &(&1["function"] == function))
    }

  @doc "`declarations` with the one on `function` acknowledged by `name` at `at`."
  @spec ack(t(), String.t(), String.t(), String.t()) :: t()
  def ack(%__MODULE__{} = declarations, function, name, at) do
    entries =
      Enum.map(declarations.entries, fn
        %{"function" => ^function} = entry -> Map.put(entry, "ack", %{"by" => name, "at" => at})
        entry -> entry
      end)

    %{declarations | entries: entries}
  end

  @doc "The declaration on `function`, or `nil`."
  @spec find(t(), String.t()) :: entry() | nil
  def find(%__MODULE__{entries: entries}, function),
    do: Enum.find(entries, &(&1["function"] == function))

  @doc """
  The state of `entry` given the function's current hash (`nil` when it is gone) and
  whether it is core now (see the module doc).
  """
  @spec state(entry(), String.t() | nil, boolean()) :: state()
  def state(entry, current_hash, core?) do
    cond do
      entry["function_hash"] != current_hash -> :lapsed
      (core? or entry["core"] == true) and not acked?(entry) -> :unacked
      true -> :applies
    end
  end

  @doc "Whether a person has acknowledged `entry`."
  @spec acked?(entry()) :: boolean()
  def acked?(%{"ack" => %{"by" => by}}) when is_binary(by) and by != "", do: true
  def acked?(_entry), do: false

  @doc """
  The functions (`Juggernaut.Cache.Footprint.key/3`) whose boot-set mutants a run in
  `lane` settles on a warm worker: those of `declarations` that apply against `hashes`
  (each mutated file's `Juggernaut.Cache.Footprint.file/1`), a function counting as core
  when one of `mutants` in it is. None in the release lane.
  """
  @spec settled(t(), Run.lane(), [Mutant.t()], %{String.t() => Footprint.hashes()}) ::
          MapSet.t(String.t())
  def settled(_declarations, :release, _mutants, _hashes), do: MapSet.new()

  def settled(%__MODULE__{entries: entries}, _lane, mutants, hashes) do
    core = for %Mutant{core?: true} = m <- mutants, into: MapSet.new(), do: function_key(m)

    # A match in a `for` is a filter too: a file with no hashes (nil) is left out.
    for entry <- entries,
        file_hashes = Map.get(hashes, entry["file"]),
        current = Footprint.resolve(file_hashes, entry["function"]),
        state(entry, current, MapSet.member?(core, entry["function"])) == :applies,
        into: MapSet.new(),
        do: entry["function"]
  end

  @doc "A mutant's function as declarations name it (`Juggernaut.Cache.Footprint.key/3`)."
  @spec function_key(Mutant.t()) :: String.t()
  def function_key(%Mutant{module: module, function: {fun, arity}}),
    do: Footprint.key(module, fun, arity)

  @doc "A function key's readable name: `\"Elixir.A.B|f/1\"` is `A.B.f/1`."
  @spec name(String.t()) :: String.t()
  def name(function) do
    [module, fun] = String.split(function, "|", parts: 2)
    String.replace_prefix(module, "Elixir.", "") <> "." <> fun
  end

  @doc """
  The function key a person names: `A.B.f/1` (or the key itself). `nil` when it is not
  of that form.
  """
  @spec parse_name(String.t()) :: String.t() | nil
  def parse_name(text) do
    text = String.trim(text)

    cond do
      String.contains?(text, "|") ->
        text

      # juggernaut:ignore[regex:laziness] a lazy count before a literal or an anchor matches alike
      match = Regex.run(~r/\A((?:[A-Z][\w]*\.)*[A-Z][\w]*)\.([^.\/\s]+)\/(\d+)\z/, text) ->
        [_all, module, fun, arity] = match
        "Elixir.#{module}|#{fun}/#{arity}"

      true ->
        nil
    end
  end

  @doc """
  The pairs a recorded `run` holds: each boot-set mutant that was tried on a warm worker
  (`Run.boot_lane`'s `warm`) and then scored in the boot lane, both killed or survived.
  """
  @spec pairs(Run.t(), String.t()) :: [pair()]
  def pairs(%Run{} = run, source), do: pairs_of(run.mutants, run.results, run.boot_lane, source)

  @doc """
  The pairs of `mutants` from their `results` and the `boot_lane` record (`Run.boot_lane`,
  `nil` without one), as `pairs/2`.
  """
  @spec pairs_of([Mutant.t()], %{String.t() => Result.t()}, map() | nil, String.t()) :: [pair()]
  def pairs_of(mutants, results, %{warm: warm}, source) do
    by_id = Map.new(mutants, &{&1.id, &1})

    # The match on by_id is a filter: a warm result whose mutant the run lacks is left out.
    for {id, %{status: warm_status, hash: hash}} <- warm,
        warm_status in [:killed, :survived],
        mutant = by_id[id],
        %Result{selection: :boot, status: fresh} <- [results[id]],
        fresh in [:killed, :survived] do
      %{
        id: id,
        function: function_key(mutant),
        file: mutant.file,
        hash: hash,
        warm: warm_status,
        fresh: fresh,
        source: source
      }
    end
    |> Enum.sort_by(& &1.id)
  end

  def pairs_of(_mutants, _results, _boot_lane, _source), do: []

  @doc """
  What `pairs` say about `function` at its current `hash` (`core?` when it is core): the
  pairs at that hash, how many were killed and survived both ways, the mutants that
  disagreed, the sources, and `allows?`, whether a declaration may rest on them (at least
  one pair, none disagreeing).
  """
  @spec evidence([pair()], String.t(), String.t(), String.t() | nil, boolean()) :: map()
  def evidence(pairs, function, file, hash, core?) do
    current = Enum.filter(pairs, &(&1.function == function and &1.hash == hash and hash != nil))
    stale = Enum.count(pairs, &(&1.function == function and &1.hash != hash))
    {agreed, disagreed} = Enum.split_with(current, &(&1.warm == &1.fresh))

    %{
      function: function,
      file: file,
      hash: hash,
      core?: core?,
      pairs: length(current),
      killed: Enum.count(agreed, &(&1.fresh == :killed)),
      survived: Enum.count(agreed, &(&1.fresh == :survived)),
      disagreed: Enum.map(disagreed, &Map.take(&1, [:id, :warm, :fresh, :source])),
      stale: stale,
      sources: current |> Enum.map(& &1.source) |> Enum.uniq() |> Enum.sort(),
      mutants: current |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.sort(),
      allows?: current != [] and disagreed == []
    }
  end

  @doc """
  The pairs of `older` and `newer` together, sorted by mutant id: a pair seen again (the
  same mutant, function hash and outcomes) is kept once, with its newer source. Two
  pairs of the same mutant at the same code with different outcomes are both kept: such
  a mutant does not give the same result every time, and one of them disagrees.
  """
  @spec merge([pair()], [pair()]) :: [pair()]
  def merge(older, newer) do
    (older ++ newer)
    |> Map.new(&{{&1.id, &1.hash, &1.warm, &1.fresh}, &1})
    |> Map.values()
    |> Enum.sort_by(&{&1.id, &1.hash, &1.warm, &1.fresh})
  end

  @doc "The evidence file of `mix juggernaut.advise --verify` under the store `store`."
  @spec verified_file(Path.t()) :: Path.t()
  def verified_file(store), do: Path.join([store, "advise", "verified.json"])

  @doc "The pairs `--verify` recorded under `store` (none when there is no file)."
  @spec read_verified(Path.t()) :: [pair()]
  def read_verified(store) do
    case Store.read_json(verified_file(store)) do
      {:ok, %{"format" => @format, "pairs" => pairs}} when is_list(pairs) ->
        Enum.flat_map(pairs, &decode_pair/1)

      _missing_or_other ->
        []
    end
  end

  # A recorded pair as a list of one, or none when it is not one.
  defp decode_pair(%{"id" => id, "function" => f, "file" => file, "hash" => hash} = pair)
       when is_binary(id) and is_binary(f) and is_binary(file) and is_binary(hash) do
    for warm <- outcome(pair["warm"]), fresh <- outcome(pair["fresh"]) do
      %{
        id: id,
        function: f,
        file: file,
        hash: hash,
        warm: warm,
        fresh: fresh,
        source: pair["source"] || "verify"
      }
    end
  end

  defp decode_pair(_pair), do: []

  defp outcome("killed"), do: [:killed]
  defp outcome("survived"), do: [:survived]
  defp outcome(_other), do: []

  @doc "Records `pairs` under `store`, over those recorded before (`merge/2`)."
  @spec write_verified(Path.t(), [pair()]) :: :ok | {:error, Error.t()}
  def write_verified(store, pairs) do
    merged = merge(read_verified(store), pairs)

    document =
      Jason.OrderedObject.new([
        {"format", @format},
        {"pairs", Enum.map(merged, &encode_pair/1)}
      ])

    guard = [root: store, caller: "mix juggernaut.advise --verify"]

    case Store.write_atomic(
           verified_file(store),
           [Jason.encode!(document, pretty: true), "\n"],
           guard
         ) do
      :ok ->
        :ok

      {:error, %Error{} = refused} ->
        {:error, refused}

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot write the verified pairs: #{inspect(reason)}", %{
           category: "filesystem",
           # juggernaut:ignore[atom] false is the default, stated as every error states it
           retry: false
         })}
    end
  end

  defp encode_pair(pair) do
    Jason.OrderedObject.new([
      {"id", pair.id},
      {"function", pair.function},
      {"file", pair.file},
      {"hash", pair.hash},
      {"warm", Atom.to_string(pair.warm)},
      {"fresh", Atom.to_string(pair.fresh)},
      {"source", pair.source}
    ])
  end
end
