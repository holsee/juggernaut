defmodule Juggernaut.Triage do
  @moduledoc """
  The committed triage file, `.juggernaut.triage.json` (design notes §7.4): claims that a
  mutant is equivalent (no test can tell it from the original), each with its reason,
  who made it and the hash of the mutated function when it was made.

  A claim's state against a run (`state/3`):

    * `:lapsed` - the function's hash changed (or the function is gone): the claim no
      longer says anything and the mutant runs;
    * `:unacked` - a claim on core code that no human has acknowledged: the mutant runs
      and the claim is surfaced in the summary;
    * `:applies` - the mutant is `equivalent`, not run and not scored.

  A claim whose key no mutant has any more (`unmatched/2`) is in no state: no run has a
  mutant to apply it to. A run of the whole code base warns of it
  (`unmatched_warnings/2`).

  The file is sorted by key and pretty-printed with keys in a fixed order, so a claim's
  diff reads well in review. A claim made again for the same mutant replaces the old one
  and drops its acknowledgement.
  """

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.MutantId
  alias Juggernaut.Result
  alias Juggernaut.Store

  @file_name ".juggernaut.triage.json"
  @format 1
  @keys ~w(key id file verdict reason function_hash by at core ack)

  defstruct entries: []

  @type entry :: %{String.t() => term()}
  @type t :: %__MODULE__{entries: [entry()]}
  @type state :: :applies | :unacked | :lapsed

  @doc "The triage file of the project at `root`."
  @spec path(Path.t()) :: Path.t()
  def path(root), do: Path.join(root, @file_name)

  @doc "The triage file's name, relative to the project root."
  @spec file_name() :: String.t()
  def file_name, do: @file_name

  @doc "The triage of the project at `root`: empty when there is no file."
  @spec read(Path.t()) :: {:ok, t()} | {:error, Error.t()}
  def read(root) do
    file = path(root)

    if File.exists?(file), do: file |> Store.read_json() |> parsed(), else: {:ok, %__MODULE__{}}
  end

  defp parsed({:ok, %{"format" => @format, "entries" => entries}}) when is_list(entries) do
    if Enum.all?(entries, &valid_entry?/1),
      do: {:ok, %__MODULE__{entries: sorted(entries)}},
      else: config_error("an entry lacks a key, id, file, reason or function_hash")
  end

  defp parsed({:ok, %{"format" => format}}) when format != @format,
    do: config_error("format #{inspect(format)} is not supported (expected #{@format})")

  defp parsed({:ok, _other}), do: config_error(~s(expected {"format": 1, "entries": [...]}))
  defp parsed({:error, message}), do: config_error(message)

  defp valid_entry?(entry) when is_map(entry),
    do: Enum.all?(~w(key id file reason function_hash), &is_binary(entry[&1]))

  defp valid_entry?(_entry), do: false

  defp config_error(message),
    do: {:error, Error.config("#{@file_name}: #{message}", %{file: @file_name})}

  @doc "Writes `triage` to the project at `root` (sorted, pretty-printed, atomic)."
  @spec write(Path.t(), t()) :: :ok | {:error, Error.t()}
  def write(root, %__MODULE__{} = triage) do
    root = Path.expand(root)
    guard = [root: root, caller: "mix juggernaut.triage", project: true]

    case Store.write_atomic(path(root), [encode(triage), "\n"], guard) do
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

  @doc "The file's text: entries sorted by key, keys in a fixed order, 2-space indent."
  @spec encode(t()) :: String.t()
  def encode(%__MODULE__{entries: entries}) do
    document =
      Jason.OrderedObject.new([
        {"format", @format},
        {"entries", Enum.map(sorted(entries), &ordered/1)}
      ])

    Jason.encode!(document, pretty: true)
  end

  defp ordered(entry) do
    known = for key <- @keys, Map.has_key?(entry, key), do: {key, ordered_value(entry[key])}
    extra = entry |> Map.drop(@keys) |> Enum.sort()
    Jason.OrderedObject.new(known ++ extra)
  end

  defp ordered_value(%{"by" => by, "at" => at}),
    do: Jason.OrderedObject.new([{"by", by}, {"at", at}])

  defp ordered_value(value), do: value

  defp sorted(entries), do: Enum.sort_by(entries, & &1["key"])

  @doc """
  `triage` with a claim that `mutant` is equivalent, for `reason`, by `by` (or `nil`), at
  `at` (an ISO 8601 string), resting on the mutated function's current `function_hash`.
  """
  @spec claim(t(), Mutant.t(), String.t(), String.t(), String.t() | nil, String.t()) :: t()
  def claim(%__MODULE__{} = triage, %Mutant{} = mutant, function_hash, reason, by, at) do
    entry = %{
      "key" => mutant.key,
      "id" => mutant.id,
      "file" => mutant.file,
      "verdict" => "equivalent",
      "reason" => reason,
      "function_hash" => function_hash,
      "by" => by,
      "at" => at,
      "core" => mutant.core?,
      "ack" => nil
    }

    %{triage | entries: sorted([entry | Enum.reject(triage.entries, &(&1["key"] == mutant.key))])}
  end

  @doc "The entry `query` names (a short id, its hash part, a unique prefix or the key)."
  @spec find(t(), String.t()) :: {:ok, entry()} | {:error, Error.t()}
  def find(%__MODULE__{entries: entries}, query) do
    named = Enum.map(entries, &%{id: &1["id"], key: &1["key"], entry: &1})

    case MutantId.find(named, query) do
      {:ok, %{entry: entry}} ->
        {:ok, entry}

      {:error, :unknown} ->
        {:error, Error.usage("no triage claim for #{inspect(query)}")}

      {:error, {:ambiguous, ids}} ->
        {:error, Error.usage("ambiguous id #{inspect(query)}: #{Enum.join(ids, ", ")}")}
    end
  end

  @doc "`triage` without the claim on `key`."
  @spec revoke(t(), String.t()) :: t()
  def revoke(%__MODULE__{} = triage, key),
    do: %{triage | entries: Enum.reject(triage.entries, &(&1["key"] == key))}

  @doc "`triage` with the claim on `key` acknowledged by `name` at `at`."
  @spec ack(t(), String.t(), String.t(), String.t()) :: t()
  def ack(%__MODULE__{} = triage, key, name, at) do
    entries =
      Enum.map(triage.entries, fn
        %{"key" => ^key} = entry -> Map.put(entry, "ack", %{"by" => name, "at" => at})
        entry -> entry
      end)

    %{triage | entries: entries}
  end

  @doc """
  The state of `entry` given the mutated function's current hash (`nil` when the function
  is gone) and whether the mutant is core now (see the module doc).
  """
  @spec state(entry(), String.t() | nil, boolean()) :: state()
  def state(entry, current_hash, core?) do
    cond do
      entry["function_hash"] != current_hash -> :lapsed
      (core? or entry["core"] == true) and not acked?(entry) -> :unacked
      true -> :applies
    end
  end

  defp acked?(%{"ack" => %{"by" => by}}) when is_binary(by) and by != "", do: true
  defp acked?(_entry), do: false

  @doc """
  The triage of a run's `mutants`: an `equivalent` result for each mutant whose claim
  applies, and one claim map per claimed mutant of the run (`id`, `core`, `acked`,
  `state`, `reason`, `by`), as the summary shows them. `hash` gives a mutant's current
  function hash (`function_hash/2`).
  """
  @spec classify(t(), [Mutant.t()], (Mutant.t() -> String.t() | nil)) :: %{
          results: [Result.t()],
          claims: [map()]
        }
  def classify(%__MODULE__{entries: entries}, mutants, hash) do
    by_key = Map.new(entries, &{&1["key"], &1})

    # The match is a filter: a mutant without a claim (nil) is left out.
    claimed =
      for mutant <- mutants, entry = by_key[mutant.key] do
        {mutant, entry, state(entry, hash.(mutant), mutant.core?)}
      end

    %{
      results: for({mutant, entry, :applies} <- claimed, do: equivalent(mutant, entry)),
      claims: Enum.map(claimed, &claim_map/1)
    }
  end

  @doc """
  The claims of `triage` whose key none of `mutants` has: the code is gone, or is mutated
  otherwise now, or the config leaves it out. `mutants` must be every mutant the claims could name, ignored ones
  included.
  """
  @spec unmatched(t(), [Mutant.t()]) :: [entry()]
  def unmatched(%__MODULE__{entries: entries}, mutants) do
    keys = MapSet.new(mutants, & &1.key)
    Enum.reject(entries, &MapSet.member?(keys, &1["key"]))
  end

  @doc "The warning of a run whose `mutants` leave claims unmatched, naming the first five."
  @spec unmatched_warnings(t(), [Mutant.t()]) :: [map()]
  def unmatched_warnings(triage, mutants) do
    case unmatched(triage, mutants) do
      [] ->
        []

      claims ->
        {shown, rest} = Enum.split(claims, 5)
        more = if rest == [], do: "", else: " and #{length(rest)} more"

        what =
          if match?([_one], claims),
            do:
              "1 triage claim names a mutant that no longer exists, or the config leaves it out",
            else:
              "#{length(claims)} triage claims name mutants that no longer exist, or the " <>
                "config leaves them out"

        [
          %{
            code: :unmatched_claim,
            message:
              "#{what} (#{Enum.map_join(shown, ", ", & &1["id"])}#{more}): claim the mutant " <>
                "again if it has a new id, and remove a claim that is of no more use with " <>
                "mix juggernaut.triage --revoke ID",
            file: @file_name,
            line: nil
          }
        ]
    end
  end

  defp equivalent(mutant, entry) do
    %Result{
      mutant_id: mutant.id,
      status: :equivalent,
      reason: "equivalent (#{entry["by"] || "unknown"}): #{entry["reason"]}"
    }
  end

  defp claim_map({mutant, entry, state}) do
    %{
      "id" => mutant.id,
      "core" => mutant.core? or entry["core"] == true,
      "acked" => acked?(entry),
      "state" => Atom.to_string(state),
      "reason" => entry["reason"],
      "by" => entry["by"]
    }
  end

  @doc """
  The current hash of `mutant`'s function in the project at `root` (`nil` when its file
  cannot be read), memoised per file in `cache` (a map; pass the returned one on).
  """
  @spec function_hash(Path.t(), Mutant.t(), map()) :: {String.t() | nil, map()}
  def function_hash(root, %Mutant{file: file, key: key}, cache \\ %{}),
    do: key_hash(root, file, key, cache)

  @doc """
  The current hash, in `file` of the project at `root`, of the function a mutant key (or
  a claim's `key`) names; as `function_hash/3`.
  """
  @spec key_hash(Path.t(), String.t(), String.t(), map()) :: {String.t() | nil, map()}
  def key_hash(root, file, key, cache \\ %{}) do
    {hashes, cache} =
      case Map.fetch(cache, file) do
        {:ok, hashes} -> {hashes, cache}
        :error -> file_hashes(root, file, cache)
      end

    function = key |> String.split("|") |> Enum.take(2) |> Enum.join("|")
    {hashes && Footprint.resolve(hashes, function), cache}
  end

  defp file_hashes(root, file, cache) do
    hashes =
      case File.read(Path.join(root, file)) do
        {:ok, source} -> Footprint.file(source)
        {:error, _reason} -> nil
      end

    # juggernaut:ignore[map_keyword] only reached when the cache has no entry for file
    {hashes, Map.put(cache, file, hashes)}
  end
end
