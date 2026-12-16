defmodule Juggernaut.Cache do
  @moduledoc """
  The per-mutant result cache (design notes §7.3, `_build/juggernaut/cache/results/`):
  a mutant's result from an earlier run, reused while nothing that decided it changed.

  One entry per canonical mutant key, holding the result as it was recorded, the commit
  and run it came from, the hashes of the test files it rests on (`tests`) and its
  footprint (`Juggernaut.Cache.Footprint`):

    * a `killed` entry rests on the killing test's file (every file of the job's tests
      when no single test is known, as for a deadline) and on every function the job
      executed with the mutant on, the mutated function included. It stands while every
      one of them hashes the same;
    * a `survived` entry rests on every test file whose tests ran and, like a kill, on
      every function its runs executed with the mutant on, the mutated function
      included: a caller that starts to use the mutated value can kill it with an
      unchanged test. It stands while they hash the same and the current coverage
      selects no test outside those files.

  Each entry also rests on the compile-time inputs of its footprint's files and its test
  files (`Juggernaut.Cache.CompileInputs`): a macro, an attribute computed from another
  module, a `use`, an external resource, whole; a struct's defaults, through the exports
  of the file that defines it. And it rests, whole, on each document those files name
  (`Juggernaut.Cache.Docs`, under `cache_inputs: :tracked`). It stands while each of
  them is unchanged.

  The whole cache is dropped when its `globals` differ (`globals/2`: the config
  fingerprint, `mix.lock`, `config/`, test support and the helper, every file under
  `priv/`, the data files and the values of the `cache_env` variables), and every
  entry of a commit is dropped when the tests were weakened since it
  (`Juggernaut.Cache.Weakening`) or git cannot diff against it.

  Only `killed` (controlled, or the lane does not control) and `survived` results of
  jobs on the warm pool are recorded: boot-lane, warm-first (a boot-set mutant's, even
  one a warm-safe declaration settles), reused, pending, harness, compile-error and
  ignored results never are, nor a kill or survivor whose footprint is not complete. A
  no-coverage mutant costs no job, so it is decided by the probe on every run.

  `mode/3`: the gate lane reads and writes, the inner lane only reads, the release lane,
  `--no-cache` and `cache: false` neither read nor write.
  """

  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Cache.Docs
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Cache.LoadProof
  alias Juggernaut.Cache.Shard
  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Mutant
  alias Juggernaut.Parallel
  alias Juggernaut.Result
  alias Juggernaut.Store
  alias Juggernaut.Store.Codec

  defstruct globals: nil, entries: %{}

  @type mode :: :read_write | :read | :off
  @type entry :: %{String.t() => term()}
  @type t :: %__MODULE__{globals: String.t() | nil, entries: %{String.t() => entry()}}

  @typedoc """
  What a lookup compares against: the project `root`, each test file's current `tests`
  hash, the boot `inventory` (test id → `%{file:}`) and the commits whose entries cannot
  stand (`invalid_commits`).
  """
  @type lookup_ctx :: %{
          root: Path.t(),
          tests: %{String.t() => String.t()},
          inventory: map(),
          invalid_commits: MapSet.t(String.t())
        }

  @typedoc """
  Why an entry did not stand: `:boot` for a warm-first job (selection `:warm_first`),
  whose boot-set mutant the boot lane or a warm-safe declaration decides afresh
  (design notes §10.8), whatever an entry says.
  """
  @type miss :: :new | :boot | :weakened | :code | :tests | :coverage

  @misses [:new, :boot, :weakened, :code, :tests, :coverage]

  @doc "Every reason an entry may not stand (`t:miss/0`)."
  @spec misses() :: [miss()]
  def misses, do: @misses

  @doc "How a run uses the cache: `:read_write`, `:read` or `:off` (see the module doc)."
  @spec mode(Juggernaut.Run.lane(), boolean(), boolean()) :: mode()
  def mode(:release, _config?, _flag?), do: :off
  def mode(_lane, false, _flag?), do: :off
  def mode(_lane, _config?, false), do: :off
  def mode(:inner, true, true), do: :read
  def mode(:gate, true, true), do: :read_write

  @doc """
  The cache's `globals`: SHA-256 over the config fingerprint, the coverage index's
  globals (`mix.lock`, `config/`, every non-test file under the test paths;
  `Juggernaut.Coverage.Index.current/4`), every file under `root`'s `priv/` and the
  digest of the data files and the `cache_env` values (`digest/2` of `data_hashes/2` and
  `env_hashes/2`).
  """
  @spec globals(Path.t(), String.t() | nil, String.t(), String.t()) :: String.t()
  def globals(root, fingerprint, index_globals, data),
    do: globals_of(fingerprint, index_globals, priv(root), data)

  @doc "Each file under `root`'s `priv/` with the SHA-256 of its content, sorted by path."
  @spec priv(Path.t()) :: [{String.t(), String.t()}]
  def priv(root) do
    root
    |> Path.join("priv/**/*")
    # `Path.wildcard/2` returns its matches sorted.
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&{Path.relative_to(&1, root), Footprint.sha(File.read!(&1))})
  end

  @doc """
  The protocols the project in `sandbox` was compiled with, each with a hash of its
  implementations, sorted (review C-3): a `defimpl` in a new file changes what a call
  through the protocol runs, but is in no footprint and no compile graph, as dispatch is
  linked when protocols are consolidated. Each protocol is hashed with the types its
  implementations among the build's beams are for (their `__impl__` attribute), with or
  without consolidation: a consolidated beam's bytes change when the project is compiled
  again, though its implementations do not. Empty before the sandbox is compiled.
  """
  @spec protocols(Path.t()) :: [{String.t(), String.t()}]
  def protocols(sandbox) do
    sandbox
    |> Path.join("_build/test/lib/*/ebin/*.beam")
    |> Path.wildcard()
    |> Enum.flat_map(fn beam ->
      case :beam_lib.chunks(String.to_charlist(beam), [:attributes]) do
        {:ok, {_module, [attributes: attributes]}} -> Keyword.get_values(attributes, :__impl__)
        _unreadable -> []
      end
    end)
    |> Enum.group_by(&inspect(&1[:protocol]), &inspect(&1[:for]))
    |> Enum.map(fn {protocol, types} ->
      {protocol, Footprint.sha(Enum.join(Enum.sort(types), ","))}
    end)
    |> Enum.sort()
  end

  @doc """
  Whether a module is known outside a test file (`Juggernaut.Cache.LoadProof`): the
  project in `sandbox` built it (its code, its test support, a dependency: a beam of
  `_build/test`), or the VM can load it (Elixir, OTP). Before the sandbox is compiled, only
  the second.
  """
  @spec known(Path.t()) :: (atom() -> boolean())
  def known(sandbox) do
    built =
      sandbox
      |> Path.join("_build/test/lib/*/ebin/*.beam")
      |> Path.wildcard()
      |> MapSet.new(&Path.basename(&1, ".beam"))

    &(MapSet.member?(built, Atom.to_string(&1)) or LoadProof.loaded?(&1))
  end

  @doc "`globals/4` from the `priv/` hashes (`priv/1`) already read."
  @spec globals_of(String.t() | nil, String.t(), [{String.t(), String.t()}], String.t()) ::
          String.t()
  def globals_of(fingerprint, index_globals, priv, data) do
    # Strings and lists only (no maps), so the encoding is stable.
    Footprint.sha(:erlang.term_to_binary({fingerprint, index_globals, priv, data}))
  end

  @doc """
  SHA-256 over each of `files` (relative to `root`) with the SHA-256 of its content, or
  `"missing"` for a file that cannot be read: the files outside the code and tests that
  results rest on, such as data a test reads at run time.
  """
  @spec data_digest(Path.t(), [String.t()]) :: String.t()
  def data_digest(root, files), do: root |> data_hashes(files) |> digest()

  @doc """
  Each of `files` (relative to `root`) with the SHA-256 of its content, or `"missing"`:
  what `data_digest/2` digests, kept so a run can say which data file changed.
  """
  @spec data_hashes(Path.t(), [String.t()]) :: [{String.t(), String.t()}]
  def data_hashes(root, files) do
    Enum.map(files, fn file ->
      case File.read(Path.join(root, file)) do
        {:ok, content} -> {file, Footprint.sha(content)}
        {:error, _reason} -> {file, "missing"}
      end
    end)
  end

  @doc "The digest of `data_hashes/2`."
  @spec digest([{String.t(), String.t()}]) :: String.t()
  def digest(hashes), do: Footprint.sha(:erlang.term_to_binary(hashes))

  @doc """
  Each of `names` (`cache_env`) with the SHA-256 of its value in `env`, or `"unset"`: what
  joins the data digest (`digest/2`), so a change to one drops every cached result. The
  value itself is never kept.
  """
  @spec env_hashes(%{String.t() => String.t()}, [String.t()]) :: [{String.t(), String.t()}]
  def env_hashes(env, names) do
    for name <- names |> Enum.uniq() |> Enum.sort() do
      case Map.fetch(env, name) do
        {:ok, value} -> {name, Footprint.sha(value)}
        :error -> {name, "unset"}
      end
    end
  end

  @doc """
  The digest of the data files' hashes and the `cache_env` hashes (`env_hashes/2`): with
  no variable named, `digest/1` of the data files alone.
  """
  @spec digest([{String.t(), String.t()}], [{String.t(), String.t()}]) :: String.t()
  def digest(hashes, []), do: digest(hashes)
  def digest(hashes, env), do: Footprint.sha(:erlang.term_to_binary({hashes, env}))

  @doc """
  The cache in the directory `path` for `globals`: the shards of `files` (the source
  files of the mutants a run looks up; `:all` for every shard), each read only when it was
  written under `globals` in this format. Empty (with those globals) when nothing
  stands: a missing or unreadable directory, shards of another format or globals.

  On disk (`Juggernaut.Cache.Shard`) the cache is sharded by the mutated source file,
  one compact file per source file, under a directory named for the globals, so a run
  reads only the shards of its mutants' files and writes only the shards it changed.
  """
  @spec load(Path.t(), String.t(), [String.t()] | :all) :: t()
  def load(path, globals, files \\ :all) do
    dir = Shard.dir(path, globals)

    entries =
      dir
      |> Shard.paths(files)
      |> Parallel.map(&Shard.read(&1, globals))
      |> Enum.reduce(%{}, &Map.merge/2)

    %__MODULE__{globals: globals, entries: entries}
  end

  @doc """
  Writes the shards of `files` (`:all`: every source file `cache` holds an entry of)
  under `path`, each atomically with exactly `cache`'s entries of that file. Shards of
  other files are left as they are, and shards written under other globals (and the
  single-file cache of format 1, `results.json` beside `path`) are removed.
  """
  @spec write(Path.t(), t(), [String.t()] | :all) :: :ok | {:error, Error.t()}
  def write(path, %__MODULE__{} = cache, files \\ :all) do
    by_file = Enum.group_by(cache.entries, fn {_key, %{"file" => file}} -> file end)
    # A file named twice is one shard; one with no entry left is written empty.
    shards = if files == :all, do: by_file, else: Map.new(files, &{&1, by_file[&1] || []})
    dir = Shard.dir(path, cache.globals)
    guard = [root: path, caller: "the cache"]

    with :ok <- mkdir(dir, path, guard),
         :ok <- write_shards(dir, cache.globals, shards, guard) do
      Shard.prune(path, dir)
    end
  end

  defp mkdir(dir, path, guard) do
    case FileGuard.mkdir_p(dir, guard) do
      :ok -> :ok
      {:error, reason} -> write_error(path, reason)
    end
  end

  # :ok, or the error of a shard that could not be written.
  defp write_shards(dir, globals, shards, guard) do
    shards
    |> Parallel.map(fn {file, entries} -> write_shard(dir, globals, file, entries, guard) end)
    |> Enum.find(:ok, &(&1 != :ok))
  end

  defp write_shard(dir, globals, file, entries, guard) do
    path = Shard.path(dir, file)

    with {:error, reason} <-
           Store.write_atomic(path, Shard.encode(globals, file, Map.new(entries)), guard),
         do: write_error(path, reason)
  end

  defp write_error(_path, %Error{} = refused), do: {:error, refused}

  defp write_error(path, reason),
    do:
      {:error,
       Error.infrastructure("cannot write #{path}: #{inspect(reason)}", %{
         category: "filesystem",
         retry: false
       })}

  @doc "The commits the entries of `cache` were recorded at."
  @spec commits(t()) :: [String.t()]
  def commits(%__MODULE__{entries: entries}),
    do: entries |> Map.values() |> Enum.map(& &1["commit"]) |> Enum.uniq() |> Enum.sort()

  @doc """
  Splits `jobs` (`Juggernaut.Runner.Schedule` jobs: `mutant` and `tests`) into the
  results the cache gives (`reused`, each `{job, result}` with `reused_from` set) and the
  jobs still to run (`misses`), with `stats`: `hits`, `misses`, `recorded_ms` (the
  recorded durations of the reused results) and `reasons` (misses by `t:miss/0`).
  """
  @spec lookup(t(), [map()], lookup_ctx()) :: %{
          reused: [{map(), Result.t()}],
          misses: [map()],
          stats: map()
        }
  def lookup(%__MODULE__{entries: entries}, jobs, ctx) do
    found = Enum.map(jobs, &{&1, Map.get(entries, &1.mutant.key)})
    current = Footprint.current(ctx.root, for({_job, %{} = e} <- found, do: e["footprint"]))

    {reused, misses} =
      Enum.reduce(found, {[], []}, fn {job, entry}, {reused, misses} ->
        case verdict(entry, job, current, ctx) do
          :ok -> {[{job, reused_result(entry, job.mutant)} | reused], misses}
          {:miss, reason} -> {reused, [{job, reason} | misses]}
        end
      end)

    reused = Enum.reverse(reused)
    misses = Enum.reverse(misses)

    %{
      reused: reused,
      misses: Enum.map(misses, &elem(&1, 0)),
      stats: %{
        hits: length(reused),
        misses: length(misses),
        recorded_ms: reused |> Enum.map(&elem(&1, 1).duration_ms) |> Enum.sum(),
        reasons: Enum.frequencies_by(misses, &elem(&1, 1))
      }
    }
  end

  defp verdict(_entry, %{warm_first: true}, _current, _ctx), do: {:miss, :boot}
  defp verdict(_entry, %{selection: :warm_first}, _current, _ctx), do: {:miss, :boot}
  defp verdict(nil, _job, _current, _ctx), do: {:miss, :new}

  defp verdict(entry, job, current, ctx) do
    cond do
      MapSet.member?(ctx.invalid_commits, entry["commit"]) -> {:miss, :weakened}
      not Footprint.stands?(entry["footprint"], current) -> {:miss, :code}
      not tests_stand?(entry["tests"], ctx.tests) -> {:miss, :tests}
      not covered_within?(entry, job, ctx.inventory) -> {:miss, :coverage}
      true -> :ok
    end
  end

  defp tests_stand?(recorded, current),
    do: Enum.all?(recorded, fn {file, hash} -> Map.get(current, file) == hash end)

  defp covered_within?(%{"status" => "survived", "tests" => tests}, job, inventory),
    do: job.tests |> test_files(inventory) |> Enum.all?(&Map.has_key?(tests, &1))

  defp covered_within?(_killed, _job, _inventory), do: true

  defp test_files(test_ids, inventory) do
    # A test missing from the inventory has no file (`nil`), so no entry covers it.
    Enum.map(test_ids, &get_in(inventory, [&1, :file]))
  end

  defp reused_result(entry, mutant) do
    {:ok, result} = Codec.decode(:result, entry["result"])
    %{result | mutant_id: mutant.id, worker: nil, reused_from: entry["run_id"]}
  end

  @typedoc """
  What recording needs: the project `root`, the current `tests` hashes, the `run_id`,
  the full `commit`, the source `paths` a footprint keeps, whether the lane
  `controlled?` its kills, the `compile`-time inputs of the project's files and test
  files (`Juggernaut.Cache.CompileInputs`) and, optionally, the `docs` that a file of the
  project names (`Juggernaut.Engine.Reuse.named_docs/2`; none by default).
  """
  @type record_ctx :: %{
          optional(:docs) => [String.t()],
          root: Path.t(),
          tests: %{String.t() => String.t()},
          run_id: String.t(),
          commit: String.t(),
          paths: [String.t()],
          controlled?: boolean(),
          compile: CompileInputs.t()
        }

  @doc """
  The cache entry of `mutant`'s `result`, given the functions its job executed with the
  mutant on (`{file, module, fun, arity}`, files relative to the project; `nil` when not
  traced), or `:skip` when it is not recorded (see the module doc).
  """
  @spec entry(Mutant.t(), Result.t(), [Footprint.function_ref()] | nil, record_ctx()) ::
          {:ok, entry()} | :skip
  def entry(mutant, result, functions, ctx) do
    case entries([{mutant, result, functions}], ctx) do
      %{} = none when map_size(none) == 0 -> :skip
      %{} = one -> {:ok, Map.fetch!(one, mutant.key)}
    end
  end

  @doc """
  The cache entries (by mutant key) of `items`, each `{mutant, result, functions}` as
  for `entry/4`, leaving out those it skips. Every source file the footprints rest on is
  read and parsed once for all of them (`Juggernaut.Cache.Footprint.scan/2`), not once
  per entry: a run that records thousands of entries over the same files no longer
  parses each file thousands of times.

  Each entry also rests on the compile-time inputs of its footprint's files and its test
  files (`Juggernaut.Cache.CompileInputs.of/2`, HOL-183): any change to a whole input,
  or to the exports of an export-only one, brings it down; and, whole, on the documents
  of `ctx.docs` that those files name (review C-4). An input that cannot be read is left
  out.
  """
  @spec entries([{Mutant.t(), Result.t(), [Footprint.function_ref()] | nil}], record_ctx()) ::
          %{String.t() => entry()}
  def entries(items, ctx) do
    # A binding in `for` filters too: an item `plan/2` gives nil for is left out.
    planned = for item <- items, plan = plan(item, ctx), do: plan

    # Entries over the same files have the same inputs: each set is worked out once.
    {planned, _seen} =
      Enum.map_reduce(planned, %{}, fn {mutant, result, refs, files}, seen ->
        sources = Enum.concat(Enum.map(refs, &elem(&1, 0)), files)

        # juggernaut:ignore[call_removal, collection_arity] the memo's key only: CompileInputs.of/2 takes its files as a set, so another key gives the same inputs
        key = sources |> Enum.uniq() |> Enum.sort()

        {inputs, seen} =
          case seen do
            %{^key => inputs} ->
              {inputs, seen}

            _new ->
              # juggernaut:ignore[map_keyword] the memo only: a miss works out the same inputs again
              CompileInputs.of(ctx.compile, sources) |> then(&{&1, Map.put(seen, key, &1)})
          end

        {{mutant, result, refs, files, inputs}, seen}
      end)

    planned = with_docs(planned, ctx)

    scans =
      Footprint.scan(
        ctx.root,
        for(
          # juggernaut:ignore[pattern_swap] order only: Footprint.scan/2 keys its scans by file
          {_m, _r, refs, _f, {whole, exports}} <- planned,
          # juggernaut:ignore[operand_swap] order only: Footprint.scan/2 keys its scans by file
          file <- Enum.map(refs, &elem(&1, 0)) ++ whole ++ exports,
          do: file
        )
      )

    for {mutant, result, refs, files, inputs} <- planned,
        entry <- finish(mutant, result, refs, files, inputs, scans, ctx),
        into: %{},
        do: {mutant.key, entry}
  end

  # Each planned item with the documents its test files name (`ctx.docs`,
  # `Juggernaut.Cache.Docs`, review C-4) among its whole inputs: a test file runs only in
  # the jobs that ran its tests, so what it reads is an input of their results only. What
  # code names is a data file of every result (review R2-2: code may run where no
  # footprint sees it, as an application's `start/2` does). Each file is read once.
  defp with_docs(planned, ctx) do
    named =
      Docs.by_source(
        ctx.root,
        Map.get(ctx, :docs, []),
        Enum.flat_map(planned, fn {_m, _r, _refs, files, _inputs} -> files end)
      )

    for {mutant, result, refs, files, {whole, exports}} <- planned do
      docs = Enum.flat_map(files, &Map.get(named, &1, []))
      # juggernaut:ignore[call_removal, operand_swap] Footprint.recorded/4 maps the whole inputs
      {mutant, result, refs, files, {Enum.uniq(whole ++ docs), exports}}
    end
  end

  # `{mutant, result, its footprint's refs, its test files}` of an item that may be
  # recorded, or nil: a reused result, one that is not recorded, or one not traced.
  defp plan({mutant, %Result{reused_from: nil} = result, functions}, ctx)
       when is_list(functions) do
    if recordable?(result, ctx.controlled?),
      do: {mutant, result, refs(mutant, functions, ctx), result_files(result)}
  end

  defp plan(_reused_or_untraced, _ctx), do: nil

  defp recordable?(%Result{selection: selection}, _controlled?)
       when selection in [:boot, :warm_first, :none],
       do: false

  defp recordable?(%Result{status: :survived}, _controlled?), do: true

  defp recordable?(%Result{status: :killed, control: control}, true),
    do: control in [:passed, :recovered]

  defp recordable?(%Result{status: :killed}, false), do: true
  defp recordable?(_result, _controlled?), do: false

  # Duplicates are harmless: a footprint is keyed by file and function.
  defp refs(mutant, functions, ctx),
    do: [own(mutant) | Enum.filter(functions, &under?(&1, ctx.paths))]

  # The entry of a planned item, in a list, or none: a result without test files rests on
  # nothing that could bring it down, and an incomplete footprint is not recorded.
  defp finish(_mutant, _result, _refs, [], _inputs, _scans, _ctx), do: []

  defp finish(mutant, result, refs, files, {whole, exports}, scans, ctx) do
    footprint = Footprint.recorded(scans, refs, whole, exports)

    if Footprint.complete?(footprint, refs) and Enum.all?(files, &Map.has_key?(ctx.tests, &1)) do
      [
        %{
          "file" => mutant.file,
          "status" => Atom.to_string(result.status),
          # A verified mark is this run's: a later run reusing the result measured nothing.
          "result" => Codec.encode(%{result | verified: false}),
          "footprint" => footprint,
          "tests" => Map.new(files, &{&1, Map.fetch!(ctx.tests, &1)}),
          "run_id" => ctx.run_id,
          "commit" => ctx.commit
        }
      ]
    else
      []
    end
  end

  defp own(%Mutant{file: file, module: module, function: {fun, arity}}),
    do: {file, module, fun, arity}

  defp result_files(%Result{status: :killed, killed_by: %{file: file}}), do: [file]
  # A file named twice is harmless: the entry keeps each file once.
  defp result_files(%Result{tests: tests}), do: Enum.map(tests, & &1.file)

  @doc "Whether the source of a function `{file, module, fun, arity}` is under one of `paths`."
  @spec under?(Footprint.function_ref(), [String.t()]) :: boolean()
  def under?({file, _module, _fun, _arity}, paths),
    do:
      Enum.any?(
        paths,
        &String.starts_with?(file, String.trim_trailing(&1, "/") <> "/")
      )

  @doc "`cache` with `entries` (by mutant key) put in, replacing any earlier entry."
  @spec put(t(), %{String.t() => entry()}) :: t()
  def put(%__MODULE__{} = cache, entries),
    do: %{cache | entries: Map.merge(cache.entries, entries)}
end
