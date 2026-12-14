defmodule Juggernaut.Coverage.Index do
  @moduledoc """
  The coverage index (design notes §10.5, `_build/juggernaut/coverage/index.etf`): what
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

  Beside the records, which select tests, the index remembers every function each test
  file was ever seen to run sites of, by source file (`seen`). Only
  `Juggernaut.Plan.Tested` reads it, to follow a changed test to the code it guarded; no
  mutant is given a test by it. It is kept apart because a record holds the last probe
  alone: every run that probes writes one, advisory and stopped runs too, so the record of
  a weakened test says what the weakened test covers, and the record of a test probed for
  one source file's mutants says nothing of the others (HOL-461).

  Nothing is ever dropped from it, whatever becomes of the test, its content, the source or
  the `globals` (a change of which drops every record): any rule for what to forget lets
  some order of edits and runs turn a failing gate green. So a changed test may be followed
  to code it covered long ago, which costs mutants and never a wrong pass. Deleting the
  index is the one way to start again.

  `whole` beside it holds the contents of the test file (`content_hash/1`) that a whole
  run probed: one with the mutants of every file that can be mutated (`--full`, outside the
  inner lane, which makes none in arid code). Only such a content is known to run nothing
  outside the set, and then only if every test of the file ran: a test ExUnit excludes is
  never probed, so each mark says whether all its tests were (`:every_test`) or not
  (`:some_tests`). A mark holds for the rules that chose that run's mutants alone
  (`Juggernaut.Config.mutant_rules/1`: a path added since has code no probe looked for), so
  the marks are kept by them; and it names the source files the test ran then, as the code
  of one that is gone may live on where the set does not look. An index 0.5.2 wrote has
  neither: it reads as one that has seen what its
  records hold, none of it whole (`seen/1`). What an unchanged test came to run through
  source changes no run here probed is not in the set either, so a whole index ages: build
  it again now and then.

  `stale/2` says what to probe again (`:all`, or each stale file with its reason):

    * everything when there is no index, or `globals` changed;
    * a test file that is new or whose content changed;
    * a test file that hit a source file whose content changed since it was probed
      (when the run knows its functions: in a function it ran sites of, or in any
      function of that file that had no mutants, added and removed ones included);
    * a test file probed before a source file was mutated (its sites were not there);
    * a test file probed for fewer of a source file's mutants than the run has (the
      run's keys of that file are not all among the keys it was probed for);
    * in a `whole` run, a test file whose content no whole run has probed under the same
      rules, or whose mark names a source file that has no mutants now.

  Limit (the same as any site-level coverage): an edit can send a test file to sites it
  never hit through code the index cannot see it run. A test file is kept when the
  edited code is in a file it never hit (a file without mutants, or one it reached only
  through functions without sites), or in a function with mutants whose sites it never
  ran (it entered through a clause with no sites). Its coverage of the sites it reaches
  now is then missing, so a mutant only it would kill can read as survived or
  `no_coverage` until it is probed again. A core survivor's reconfirmation (gate and
  release lanes) runs every test file that hit its source file, so it recovers the
  second case but not the first.
  """

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Coverage.Selection
  alias Juggernaut.Error
  alias Juggernaut.Store

  @index_tag :juggernaut_coverage_index
  @format 4

  # What is known of a test file never probed.
  @unseen %{covered: %{}, whole: %{}}

  defstruct globals: nil, files: %{}, key_sets: %{}, seen: %{}

  @typedoc """
  A probed test file. `hit_functions` and `site_functions` hold, by source file, the
  functions (`Juggernaut.Cache.Footprint.key/3`) it ran sites of and the functions that
  had mutants when it was probed; `functions` the hashes of those and of every other
  function the file wrote then.
  """
  @type file_record :: %{
          required(:hash) => String.t(),
          required(:sources) => %{String.t() => String.t()},
          required(:keys) => %{String.t() => String.t()},
          required(:hit_sources) => [String.t()],
          required(:hits) => %{String.t() => [Selection.label()]},
          required(:us) => non_neg_integer(),
          optional(:hit_functions) => %{String.t() => [String.t()]},
          optional(:site_functions) => %{String.t() => [String.t()]},
          optional(:functions) => %{String.t() => %{String.t() => String.t()}}
        }
  @type t :: %__MODULE__{
          globals: String.t() | nil,
          files: %{String.t() => file_record()},
          key_sets: %{String.t() => [String.t()]},
          seen: %{String.t() => seen()}
        }
  @typedoc """
  All a test file was ever seen to cover: by source file, the functions it ran sites of,
  or `:all` when a record from before functions were kept names only the file; and, by the
  rules of the run and then by its hash, each of its contents that a whole run probed.
  """
  @type seen :: %{
          covered: %{String.t() => :all | [String.t()]},
          whole: %{String.t() => %{String.t() => mark()}}
        }
  @typedoc """
  What a whole run said of a content of a test file: whether it probed every test of it or
  left out the excluded ones, and the source files it ran sites of.
  """
  @type mark :: %{tests: :every_test | :some_tests, sources: [String.t()]}
  @typedoc """
  `keys`: each mutated source file's mutant keys, sorted (a missing file has none).
  `functions`: each mutated source file's function hashes now; `key_functions`: each
  mutant key's function. Without the last two, staleness is judged by file. `whole`: when
  the run has the mutants of every file that can be mutated (see the module doc), the rules
  that chose them (`Juggernaut.Config.mutant_rules/1`), else nil; `excluded`:
  the test files with a test ExUnit excludes.
  """
  @type current :: %{
          required(:globals) => String.t(),
          required(:sources) => %{String.t() => String.t()},
          required(:tests) => %{String.t() => String.t()},
          optional(:keys) => %{String.t() => [String.t()]},
          optional(:functions) => %{String.t() => Footprint.hashes()},
          optional(:key_functions) => %{String.t() => String.t()},
          optional(:whole) => String.t() | nil,
          optional(:excluded) => [String.t()]
        }

  @doc "The index at `path`, or `nil` when it is missing, unreadable or of another format."
  @spec read(Path.t()) :: t() | nil
  def read(path) do
    with {:ok, binary} <- File.read(path),
         {@index_tag, @format, %{globals: globals, files: files, key_sets: key_sets} = data} <-
           decode(binary) do
      # An index 0.5.2 wrote has no `seen`.
      seen = Map.get(data, :seen, %{})
      %__MODULE__{globals: globals, files: files, key_sets: key_sets, seen: seen}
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
       %{globals: index.globals, files: index.files, key_sets: index.key_sets, seen: index.seen}}

    case Store.write_atomic(path, :erlang.term_to_binary(data, [:compressed]),
           root: Path.dirname(path),
           caller: "the coverage index"
         ) do
      :ok ->
        :ok

      {:error, %Error{} = refused} ->
        {:error, refused}

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot write #{path}: #{inspect(reason)}", %{
           category: "filesystem",
           retry: false
         })}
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
    ctx = %{current: current, fits: fits(index.key_sets, current), key_sets: index.key_sets}

    stale =
      for {file, hash} <- current.tests,
          reason =
            file_reason(Map.get(files, file), hash, ctx) || part_reason(index, file, current),
          into: %{},
          do: {file, reason}

    {:files, stale}
  end

  # The other reasons can keep a test that was only ever probed for some functions of a
  # file and hit none of them, and a run that probes nothing would leave it unknown.
  defp part_reason(index, file, %{whole: rules} = current) when is_binary(rules) do
    case marks(Map.get(index.seen, file, @unseen), rules)[current.tests[file]] do
      nil -> "no run has probed it for every source file"
      mark -> mark_reason(mark, file, current)
    end
  end

  defp part_reason(_index, _file, _current), do: nil

  # A mark that names a source file without mutants now would stay so for good: only
  # another probe says what the test runs instead.
  defp mark_reason(mark, file, current) do
    gone = gone(mark, current)

    cond do
      gone ->
        "it covered #{gone}, which has no mutants now"

      mark.tests == :some_tests and tests_probed(current, file) == :every_test ->
        "some of its tests were excluded when it was probed"

      true ->
        nil
    end
  end

  defp gone(mark, current), do: Enum.find(mark.sources, &(not is_map_key(current.sources, &1)))

  @doc "The marks of a test file's contents (`t:seen/0`) whole runs under `rules` left."
  @spec marks(seen(), String.t()) :: %{String.t() => mark()}
  def marks(%{whole: whole}, rules), do: Map.get(whole, rules, %{})

  defp tests_probed(current, file),
    do: if(file in Map.get(current, :excluded, []), do: :some_tests, else: :every_test)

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

  defp file_reason(nil, _hash, _ctx), do: "new test file"

  defp file_reason(%{hash: old}, hash, _ctx) when old != hash, do: "the test file changed"

  defp file_reason(record, _hash, ctx) do
    by_function? = by_function?(record, ctx.current)

    Enum.find_value(Enum.sort(ctx.current.sources), fn {source, hash} ->
      source_reason(record, source, hash, by_function?, ctx) ||
        keys_reason(record, source, by_function?, ctx)
    end)
  end

  # Staleness by function needs the record's functions and the run's; an index or a
  # caller without them is judged by file.
  defp by_function?(record, current) do
    Map.has_key?(record, :hit_functions) and Map.has_key?(current, :functions) and
      Map.has_key?(current, :key_functions)
  end

  defp source_reason(record, source, hash, by_function?, ctx) do
    case Map.fetch(record.sources, source) do
      :error ->
        "#{source} was not mutated when probed"

      {:ok, ^hash} ->
        nil

      {:ok, _old} ->
        if source in record.hit_sources, do: changed(record, source, by_function?, ctx)
    end
  end

  defp changed(_record, source, false, _ctx), do: "it covers #{source}, which changed"

  # A function it ran sites of that changed, or a function of the file without mutants
  # then and now (added, removed or edited): its run may go through such a function to
  # sites it never hit. An edit to another function with mutants leaves it; one that has
  # mutants now and had none is `missing/4`'s.
  defp changed(record, source, true, ctx) do
    probed = Map.get(record.functions, source, %{})
    now = Map.fetch!(ctx.current.functions, source)

    function =
      record
      |> hit_functions(source)
      |> Enum.find(&(Footprint.resolve(now, &1) != Map.get(probed, &1)))

    if function,
      do: "it covers #{function} in #{source}, which changed",
      else: siteless_change(record, source, {probed, now}, ctx)
  end

  defp siteless_change(record, source, {probed, now}, ctx) do
    sited =
      ctx.current
      |> source_keys(source)
      |> Enum.map(&Map.get(ctx.current.key_functions, &1))
      |> Enum.concat(Map.get(record.site_functions, source, []))
      |> MapSet.new()

    function =
      (Map.keys(probed) ++ Map.keys(now.functions))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.reject(&MapSet.member?(sited, &1))
      |> Enum.find(&(Map.get(now.functions, &1) != Map.get(probed, &1)))

    if function, do: "it covers #{source}, where #{function}, which had no mutants, changed"
  end

  defp keys_reason(record, source, by_function?, ctx) do
    fingerprint = Map.get(record.keys, source)

    cond do
      MapSet.member?(Map.fetch!(ctx.fits, source), fingerprint) -> nil
      by_function? -> missing(record, source, fingerprint, ctx)
      true -> "#{source} has mutants it was not probed for"
    end
  end

  # Mutants it was not probed for matter in a function it ran sites of, or, when it hit
  # the file, in a function that had no mutants then (who runs it was never seen).
  defp missing(record, source, fingerprint, ctx) do
    probed = MapSet.new(Map.get(ctx.key_sets, fingerprint, []))

    functions =
      ctx.current
      |> source_keys(source)
      |> Enum.reject(&MapSet.member?(probed, &1))
      |> Enum.map(&Map.get(ctx.current.key_functions, &1))
      |> Enum.uniq()
      |> Enum.sort()

    ran = hit_functions(record, source)

    had =
      if source in record.hit_sources, do: Map.get(record.site_functions, source, []), else: nil

    missing_in(Enum.find(functions, &(&1 in ran)), functions, had, source)
  end

  defp missing_in(nil, _functions, nil, _source), do: nil

  defp missing_in(nil, functions, had, source) do
    case Enum.find(functions, &(&1 not in had)) do
      nil ->
        nil

      function ->
        "#{source} has mutants it was not probed for in #{function}, which had none then"
    end
  end

  defp missing_in(function, _functions, _had, source),
    do: "#{source} has mutants it was not probed for in #{function}"

  defp hit_functions(record, source), do: Map.get(record.hit_functions, source, [])

  @doc """
  The index with `probed` (`%{test_file => record}`) put in, records of test files no
  longer in `current` dropped, `current`'s globals, and the keys behind every fingerprint
  a record refers to (`key_sets`). What `index` has seen (`seen/1`) is all kept, with what
  `probed` covered added, whole when `current` is. A whole run also notes the test files it
  could not probe, as every test of them is excluded: there is no more to learn of them.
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
      key_sets: kept_sets |> Map.merge(sets) |> Map.take(used),
      seen: index |> seen() |> see(probed) |> whole(current, probed)
    }
  end

  @doc """
  All each test file was ever seen to cover: `seen`, and what the records hold (all there
  is in an index 0.5.2 wrote). Nothing when there is no index.
  """
  @spec seen(t() | nil) :: %{String.t() => seen()}
  def seen(nil), do: %{}
  def seen(%__MODULE__{files: files, seen: seen}), do: see(seen, files)

  defp see(seen, records) do
    for {test, record} <- records, reduce: seen do
      seen ->
        known = Map.get(seen, test, @unseen)
        covered = Map.merge(known.covered, covered(record), fn _source, a, b -> both(a, b) end)
        Map.put(seen, test, %{known | covered: covered})
    end
  end

  defp whole(seen, %{whole: rules} = current, probed) when is_binary(rules) do
    for {test, hash} <- current.tests,
        tests = tests_probed(current, test),
        Map.has_key?(probed, test) or tests == :some_tests,
        reduce: seen do
      seen ->
        known = Map.get(seen, test, @unseen)
        sources = if record = probed[test], do: record.hit_sources, else: []
        mark = %{tests: tests, sources: sources}
        marks = known |> marks(rules) |> Map.update(hash, mark, &mark(&1, mark, current))
        Map.put(seen, test, %{known | whole: Map.put(known.whole, rules, marks)})
    end
  end

  defp whole(seen, _current, _probed), do: seen

  # The last probe's mark, but a content probed with every test once stays so when some are
  # excluded later, unless a source file it ran is gone.
  defp mark(%{tests: :every_test} = old, %{tests: :some_tests} = new, current),
    do: if(gone(old, current), do: new, else: old)

  defp mark(_old, new, _current), do: new

  defp covered(%{hit_functions: by_source}), do: by_source
  defp covered(%{hit_sources: sources}), do: Map.new(sources, &{&1, :all})

  defp both(left, right) when :all in [left, right], do: :all
  defp both(left, right), do: (left ++ right) |> Enum.uniq() |> Enum.sort()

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

    Map.merge(
      %{
        hash: Map.fetch!(current.tests, file),
        sources: current.sources,
        keys: fingerprints(current),
        hit_sources: Enum.sort(hit_sources),
        hits: Map.new(hits, fn {key, labels} -> {key, labels |> Enum.uniq() |> Enum.sort()} end),
        us: file_result.us
      },
      function_fields(current, file_result.hits, site_mutants)
    )
  end

  defp stored({:test, id}), do: {:test, Selection.string_id(id)}
  defp stored(label), do: label

  # The functions the file ran sites of, the functions that had mutants, and the hashes
  # of both, by source file (when the run knows its functions).
  defp function_fields(%{functions: hashes, key_functions: key_functions} = current, hits, sites) do
    ran =
      for {site, _label} <- hits, mutant <- Map.get(sites, site, []), reduce: %{} do
        acc -> Map.update(acc, mutant.file, [function_key(mutant)], &[function_key(mutant) | &1])
      end

    ran =
      Map.new(ran, fn {source, functions} -> {source, functions |> Enum.uniq() |> Enum.sort()} end)

    had =
      Map.new(Map.get(current, :keys, %{}), fn {source, keys} ->
        {source,
         keys
         |> Enum.map(&Map.get(key_functions, &1))
         |> Enum.reject(&is_nil/1)
         |> Enum.uniq()
         |> Enum.sort()}
      end)

    functions =
      for {source, source_hashes} <- hashes, into: %{} do
        named = Enum.uniq(Map.get(ran, source, []) ++ Map.get(had, source, []))
        resolved = Map.new(named, &{&1, Footprint.resolve(source_hashes, &1)})
        # Every function the file writes too, so that an edit to one without mutants is
        # seen (`changed/4`).
        {source, Map.merge(source_hashes.functions, resolved)}
      end

    %{hit_functions: ran, site_functions: had, functions: functions}
  end

  defp function_fields(_current, _hits, _sites), do: %{}

  @doc "The function of a mutant as the index names it (`Juggernaut.Cache.Footprint.key/3`)."
  @spec function_key(%{module: module(), function: {atom(), arity()}}) :: String.t()
  def function_key(%{module: module, function: {fun, arity}}),
    do: Footprint.key(module, fun, arity)

  @doc "Each mutant key's function (`function_key/1`), the run's `key_functions`."
  @spec key_functions([map()]) :: %{String.t() => String.t()}
  def key_functions(mutants), do: Map.new(mutants, &{&1.key, function_key(&1)})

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
      globals:
        others |> Enum.map(&{&1, file_hash(root, &1)}) |> :erlang.term_to_binary() |> sha(),
      sources: Map.new(source_files, &{&1, file_hash(root, &1)}),
      functions: Map.new(source_files, &{&1, function_hashes(root, &1)}),
      tests: Map.new(test_files, &{&1, file_hash(root, &1)})
    }
  end

  defp function_hashes(root, file) do
    case File.read(Path.join(root, file)) do
      {:ok, content} -> Footprint.file(content)
      {:error, _reason} -> Footprint.file("")
    end
  end

  defp tree(root, dir) do
    root
    |> Path.join(dir)
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
  end

  @doc "The hash of `file` under `root` as the index keeps it (`content_hash/1`)."
  @spec file_hash(Path.t(), String.t()) :: String.t()
  def file_hash(root, file) do
    case File.read(Path.join(root, file)) do
      {:ok, content} -> content_hash(content)
      {:error, _reason} -> "missing"
    end
  end

  @doc "The hash of a file's content as the index keeps it."
  @spec content_hash(binary()) :: String.t()
  def content_hash(content), do: sha(content)

  defp sha(binary), do: Base.encode16(:crypto.hash(:sha256, binary), case: :lower)
end
