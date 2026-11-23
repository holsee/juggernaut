defmodule Juggernaut.Coverage.Index do
  @moduledoc """
  The coverage index (`DESIGN.md` §10.5, `_build/juggernaut/coverage/index.etf`): what
  each probed test file hit, kept between runs so that a run probes only the test files
  whose coverage may have changed.

  One record per test file: the file's hash, the hash of each mutated source file it was
  probed against (`sources`), the fingerprint of each source file's mutant keys it was
  probed for (`keys`), the files of the sites it hit (`hit_sources`), its hits by mutant
  key (stable across builds, unlike switches), and its clock. Labels name tests by
  strings (`Juggernaut.Coverage.Selection.string_id/1`), so reading the index creates no
  atoms. The index also holds the hash of the inputs every test depends on (`globals`:
  `mix.lock`, `config/`, and every file under the test paths that is not a test file,
  such as `test_helper.exs` and test support), and the keys behind each fingerprint
  (`key_sets`).

  Hits are stored only under the keys of the mutants a probe ran for, so the keys matter
  as much as the hashes: a run over unchanged sources with mutants the index has never
  seen (another operator set, a Juggernaut upgrade, an earlier run over a subset of a
  file's mutants) probes again, or those mutants would find no labels and be reported
  as `no_coverage`.

  `stale/2` says what to probe again (`:all`, or each stale file with its reason):

    * everything when there is no index, or `globals` changed;
    * a test file that is new or whose content changed;
    * a test file that hit a source file whose content changed since it was probed;
    * a test file probed before a source file was mutated (its sites were not there);
    * a test file probed for fewer of a source file's mutants than the run has (the
      run's keys of that file are not all among the keys it was probed for).

  A test file that never hit a changed source file is kept, although the change could
  make it reach that file now through code that had no sites: the same limit as any
  site-level coverage.
  """

  alias Juggernaut.Coverage.Selection
  alias Juggernaut.Error
  alias Juggernaut.Store

  @index_tag :juggernaut_coverage_index
  @format 2

  defstruct globals: nil, files: %{}, key_sets: %{}

  @type file_record :: %{
          hash: String.t(),
          sources: %{String.t() => String.t()},
          keys: %{String.t() => String.t()},
          hit_sources: [String.t()],
          hits: %{String.t() => [Selection.label()]},
          us: non_neg_integer()
        }
  @type t :: %__MODULE__{
          globals: String.t() | nil,
          files: %{String.t() => file_record()},
          key_sets: %{String.t() => [String.t()]}
        }
  @typedoc "`keys`: each mutated source file's mutant keys, sorted (a missing file has none)."
  @type current :: %{
          required(:globals) => String.t(),
          required(:sources) => %{String.t() => String.t()},
          required(:tests) => %{String.t() => String.t()},
          optional(:keys) => %{String.t() => [String.t()]}
        }

  @doc "The index at `path`, or `nil` when it is missing, unreadable or of another format."
  @spec read(Path.t()) :: t() | nil
  def read(path) do
    with {:ok, binary} <- File.read(path),
         {@index_tag, @format, %{globals: globals, files: files, key_sets: key_sets}} <-
           decode(binary) do
      %__MODULE__{globals: globals, files: files, key_sets: key_sets}
    else
      _missing_or_other -> nil
    end
  end

  defp decode(binary) do
    :erlang.binary_to_term(binary, [:safe])
  rescue
    ArgumentError -> nil
  end

  @doc "Writes `index` to `path` atomically."
  @spec write(Path.t(), t()) :: :ok | {:error, Error.t()}
  def write(path, %__MODULE__{} = index) do
    data =
      {@index_tag, @format,
       %{globals: index.globals, files: index.files, key_sets: index.key_sets}}

    case Store.write_atomic(path, :erlang.term_to_binary(data, compressed: 6)) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, Error.infrastructure("cannot write #{path}: #{inspect(reason)}")}
    end
  end

  @doc "Each source file of `mutants` with its mutants' keys, sorted (`current`'s `keys`)."
  @spec keys_by_source([%{key: String.t(), file: String.t()}]) :: %{String.t() => [String.t()]}
  def keys_by_source(mutants) do
    mutants
    |> Enum.group_by(& &1.file, & &1.key)
    |> Map.new(fn {file, keys} -> {file, keys |> Enum.uniq() |> Enum.sort()} end)
  end

  @doc "The fingerprint of a sorted list of mutant keys."
  @spec fingerprint([String.t()]) :: String.t()
  def fingerprint(keys), do: keys |> :erlang.term_to_binary() |> sha()

  defp source_keys(current, source), do: current |> Map.get(:keys, %{}) |> Map.get(source, [])

  # Each mutated source file with the fingerprint of its current keys.
  defp fingerprints(current),
    do:
      Map.new(current.sources, fn {source, _hash} ->
        {source, current_fingerprint(current, source)}
      end)

  defp current_fingerprint(current, source), do: fingerprint(source_keys(current, source))

  @doc "What to probe again (see the module doc), given the `current` hashes."
  @spec stale(t() | nil, current()) :: {:all, String.t()} | {:files, %{String.t() => String.t()}}
  def stale(nil, _current), do: {:all, "there is no coverage index"}

  def stale(%__MODULE__{globals: globals}, %{globals: current}) when globals != current,
    do: {:all, "test helpers, test support, config or mix.lock changed"}

  def stale(%__MODULE__{files: files} = index, current) do
    fits = fits(index.key_sets, current)

    stale =
      for {file, hash} <- current.tests,
          reason = file_reason(Map.get(files, file), hash, current.sources, fits),
          into: %{},
          do: {file, reason}

    {:files, stale}
  end

  # Each source file with the fingerprints whose keys hold all of its current keys.
  defp fits(key_sets, current) do
    Map.new(current.sources, fn {source, _hash} ->
      keys = MapSet.new(source_keys(current, source))

      holding =
        for {fingerprint, stored} <- key_sets,
            MapSet.subset?(keys, MapSet.new(stored)),
            into: MapSet.new(),
            do: fingerprint

      {source, holding}
    end)
  end

  defp file_reason(nil, _hash, _sources, _fits), do: "new test file"

  defp file_reason(%{hash: old}, hash, _sources, _fits) when old != hash,
    do: "the test file changed"

  defp file_reason(record, _hash, sources, fits) do
    Enum.find_value(Enum.sort(sources), fn {source, hash} ->
      source_reason(Map.fetch(record.sources, source), hash, source in record.hit_sources, source) ||
        keys_reason(Map.get(record.keys, source), Map.fetch!(fits, source), source)
    end)
  end

  defp source_reason(:error, _hash, _hit?, source), do: "#{source} was not mutated when probed"

  defp source_reason({:ok, old}, hash, true, source) when old != hash,
    do: "it covers #{source}, which changed"

  defp source_reason(_kept, _hash, _hit?, _source), do: nil

  defp keys_reason(fingerprint, fits, source) do
    if not MapSet.member?(fits, fingerprint), do: "#{source} has mutants it was not probed for"
  end

  @doc """
  The index with `probed` (`%{test_file => record}`) put in, records of test files no
  longer in `current` dropped, `current`'s globals, and the keys behind every fingerprint
  a record refers to (`key_sets`).
  """
  @spec update(t() | nil, current(), %{String.t() => file_record()}) :: t()
  def update(index, current, probed) do
    {kept, kept_sets} =
      if index && index.globals == current.globals,
        do: {Map.take(index.files, Map.keys(current.tests)), index.key_sets},
        else: {%{}, %{}}

    files = Map.merge(kept, probed)
    sets = Map.new(current.sources, fn {source, _hash} -> key_set(current, source) end)
    used = for {_file, record} <- files, {_source, fp} <- record.keys, uniq: true, do: fp

    %__MODULE__{
      globals: current.globals,
      files: files,
      key_sets: kept_sets |> Map.merge(sets) |> Map.take(used)
    }
  end

  defp key_set(current, source) do
    keys = source_keys(current, source)
    {fingerprint(keys), keys}
  end

  @doc """
  The record of one probed test file (`Juggernaut.Coverage.Probe`), its site hits put
  under the keys of the site's mutants: `site_mutants` maps each site to its mutants
  (`%{key, file}`). `keys` holds the fingerprint of each source file's current keys.
  """
  @spec record(map(), String.t(), current(), %{pos_integer() => [map()]}) :: file_record()
  def record(file_result, file, current, site_mutants) do
    hits =
      for {site, label} <- file_result.hits,
          mutant <- Map.get(site_mutants, site, []),
          reduce: %{} do
        acc -> Map.update(acc, mutant.key, [stored(label)], &[stored(label) | &1])
      end

    hit_sources =
      for {site, _label} <- file_result.hits,
          mutant <- Map.get(site_mutants, site, []),
          uniq: true,
          do: mutant.file

    %{
      hash: Map.fetch!(current.tests, file),
      sources: current.sources,
      keys: fingerprints(current),
      hit_sources: Enum.sort(hit_sources),
      hits: Map.new(hits, fn {key, labels} -> {key, labels |> Enum.uniq() |> Enum.sort()} end),
      us: file_result.us
    }
  end

  defp stored({:test, id}), do: {:test, Selection.string_id(id)}
  defp stored(label), do: label

  @doc "Every label of each mutant key, over the index's test files."
  @spec labels(t()) :: %{String.t() => [Selection.label()]}
  def labels(%__MODULE__{files: files}) do
    for {_file, record} <- files, {key, labels} <- record.hits, reduce: %{} do
      acc -> Map.update(acc, key, labels, &Enum.uniq(&1 ++ labels))
    end
  end

  @doc """
  The current hashes of the project at `root`: its `tests` (test file → hash), the
  mutated `sources` (each of `source_files`), and `globals` (`mix.lock`, `config/` and
  every other file under `test_paths`). `test_files` are the test files, relative to
  `root`, as the workers load them.
  """
  @spec current(Path.t(), [String.t()], [String.t()], [String.t()]) :: current()
  def current(root, test_paths, test_files, source_files) do
    others =
      (["mix.lock"] ++ tree(root, "config") ++ Enum.flat_map(test_paths, &tree(root, &1)))
      |> Enum.reject(&(&1 in test_files))
      |> Enum.sort()

    %{
      globals: others |> Enum.map(&{&1, hash(root, &1)}) |> :erlang.term_to_binary() |> sha(),
      sources: Map.new(source_files, &{&1, hash(root, &1)}),
      tests: Map.new(test_files, &{&1, hash(root, &1)})
    }
  end

  defp tree(root, dir) do
    root
    |> Path.join(dir)
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
  end

  defp hash(root, file) do
    case File.read(Path.join(root, file)) do
      {:ok, content} -> sha(content)
      {:error, _reason} -> "missing"
    end
  end

  defp sha(binary), do: Base.encode16(:crypto.hash(:sha256, binary), case: :lower)
end
