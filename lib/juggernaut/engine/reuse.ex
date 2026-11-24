defmodule Juggernaut.Engine.Reuse do
  @moduledoc """
  What a run takes from earlier work and leaves for later runs (`DESIGN.md` §7.3, §7.4):
  triage claims and the per-mutant result cache, as `Juggernaut.Engine` uses them.

    * `start/2`, when the run starts: the cache mode of the lane and request
      (`Juggernaut.Cache.mode/3`), the triage file, and whether this run may write the
      cache: the gate lane with the cache on, a commit, and a tree clean under `paths`,
      the test paths, `config/`, `priv/` and `mix.lock` (the clean-HEAD rule). Only such
      a run measures footprints;
    * `triage/3`, before compile: the mutants whose claim applies become `equivalent`
      results and are not compiled; every claim on a mutant of the run is surfaced;
    * `lookup/5`, after the probe: the cache is loaded under the run's globals, the tests
      are checked for weakening since each entry's commit, and the jobs whose entry
      stands become reused results instead of jobs (`[:juggernaut, :cache, :lookup]`);
    * `record/4`, once the run is recorded: the new results of the jobs that ran are
      written to the cache, only if the tree is still clean at the same commit, so the
      hashes recorded are those of the code that was tested.
  """

  alias Juggernaut.Cache
  alias Juggernaut.Cache.Weakening
  alias Juggernaut.Error
  alias Juggernaut.Store.Layout
  alias Juggernaut.Telemetry
  alias Juggernaut.Triage

  @type t :: %{
          mode: Cache.mode(),
          writable?: boolean(),
          commit: String.t() | nil,
          triage: Triage.t(),
          claims: [map()],
          weakening: [map()],
          cache: Cache.t() | nil,
          tests: %{String.t() => String.t()}
        }

  @doc """
  The reuse state of a run of `request` (`:root`, `:config`, `:lane`, `:cache`, `:git`)
  with test paths `test_paths`, or the config error of a malformed triage file.
  """
  @spec start(map(), [String.t()]) :: {:ok, t()} | {:error, Error.t()}
  def start(request, test_paths) do
    mode = Cache.mode(request.lane, request.config.cache, Map.get(request, :cache, true))

    with {:ok, triage} <- Triage.read(request.root) do
      commit = if mode == :read_write, do: clean_commit(request, test_paths)

      {:ok,
       %{
         mode: mode,
         writable?: commit != nil,
         commit: commit,
         triage: triage,
         claims: [],
         weakening: [],
         cache: nil,
         tests: %{}
       }}
    end
  end

  @doc """
  The full commit when the project at `request.root` is clean under what cached results
  rest on, else `nil`. Clean means `git status` lists nothing there and the project's
  `mix.exs` is tracked: a project inside a directory its repository ignores (whose files
  git status never lists) is never clean. Without git, or before the first commit, `nil`.
  """
  @spec clean_commit(map(), [String.t()]) :: String.t() | nil
  def clean_commit(request, test_paths) do
    specs = inputs(request.config.paths, test_paths)

    with {:ok, ""} <- request.git.(["status", "--porcelain", "--" | specs], request.root),
         {:ok, "mix.exs" <> _tracked} <- request.git.(["ls-files", "--", "mix.exs"], request.root),
         {:ok, head} <- request.git.(["rev-parse", "HEAD"], request.root) do
      String.trim(head)
    else
      _dirty_or_no_git -> nil
    end
  end

  @doc "The pathspecs a run's results rest on: `paths`, the test paths, `config`, `priv`, `mix.lock`."
  @spec inputs([String.t()], [String.t()]) :: [String.t()]
  def inputs(paths, test_paths),
    do: Enum.uniq(paths ++ test_paths ++ ["config", "priv", "mix.lock"])

  @doc """
  Splits `mutants` by their triage claims: `{equivalent results, the mutants still to
  run}`, with the claims of the run kept in the state.
  """
  @spec triage(t(), [Juggernaut.Mutant.t()], Path.t()) ::
          {[Juggernaut.Result.t()], [Juggernaut.Mutant.t()], t()}
  def triage(%{triage: %Triage{entries: []}} = reuse, mutants, _root), do: {[], mutants, reuse}

  def triage(reuse, mutants, root) do
    {hashes, _cache} =
      Enum.map_reduce(mutants, %{}, fn mutant, cache ->
        {hash, cache} = Triage.function_hash(root, mutant, cache)
        {{mutant.id, hash}, cache}
      end)

    hashes = Map.new(hashes)
    outcome = Triage.classify(reuse.triage, mutants, &Map.fetch!(hashes, &1.id))
    equivalent = MapSet.new(outcome.results, & &1.mutant_id)
    live = Enum.reject(mutants, &MapSet.member?(equivalent, &1.id))
    {outcome.results, live, %{reuse | claims: outcome.claims}}
  end

  @doc """
  The jobs of `jobs` the cache answers: `{reused results, the jobs still to run, the
  state}`. `ctx` holds the run's `:root`, `:run_id`, `:store`, `:fingerprint`,
  `:test_paths`, `:git`, the index's `:current` hashes (`globals`, `tests`) and the boot
  `:inventory`. With the cache off, every job runs.
  """
  @spec lookup(t(), [map()], map()) :: {[Juggernaut.Result.t()], [map()], t()}
  def lookup(%{mode: :off} = reuse, jobs, _ctx), do: {[], jobs, reuse}

  def lookup(reuse, jobs, ctx) do
    globals = Cache.globals(ctx.root, ctx.fingerprint, ctx.current.globals)
    cache = Cache.load(Layout.cache_file(ctx.store), globals)
    weakened = Weakening.check(ctx.root, Cache.commits(cache), ctx.test_paths, ctx.git)
    invalid = MapSet.new(weakened.failed ++ Enum.map(weakened.findings, & &1.commit))

    outcome =
      Cache.lookup(cache, jobs, %{
        root: ctx.root,
        tests: ctx.current.tests,
        inventory: ctx.inventory,
        invalid_commits: invalid
      })

    Telemetry.cache_lookup(ctx.run_id, Map.take(outcome.stats, [:hits, :misses, :recorded_ms]))

    reuse = %{
      reuse
      | cache: cache,
        tests: ctx.current.tests,
        weakening: Enum.map(weakened.findings, &finding/1)
    }

    {Enum.map(outcome.reused, &elem(&1, 1)), outcome.misses, reuse}
  end

  defp finding(finding) do
    %{
      "kind" => Atom.to_string(finding.kind),
      "file" => finding.file,
      "detail" => finding.detail,
      "commit" => finding.commit
    }
  end

  @doc """
  Writes the cache entries of the `jobs` that ran in `run` (their results, with the
  footprints by mutant id), when this run may write and the tree is still clean at the
  commit it started on. `ctx` is as for `lookup/3` plus `:config`.
  """
  @spec record(t(), Juggernaut.Run.t(), [map()], map()) :: :ok | {:error, Error.t()}
  def record(%{writable?: true, cache: %Cache{} = cache} = reuse, run, jobs, ctx) do
    if clean_commit(ctx, ctx.test_paths) == reuse.commit,
      do: write(cache, reuse, run, jobs, ctx),
      else: :ok
  end

  def record(_reuse, _run, _jobs, _ctx), do: :ok

  defp write(cache, reuse, run, jobs, ctx) do
    record_ctx = %{
      root: ctx.root,
      tests: reuse.tests,
      run_id: run.id,
      commit: reuse.commit,
      paths: ctx.config.paths,
      controlled?: run.lane != :inner
    }

    entries =
      for %{mutant: mutant} <- jobs,
          result = run.results[mutant.id],
          result != nil,
          {:ok, entry} <- [
            Cache.entry(mutant, result, Map.get(ctx.footprints, mutant.id), record_ctx)
          ],
          into: %{},
          do: {mutant.key, entry}

    if entries == %{},
      do: :ok,
      else: Cache.write(Layout.cache_file(ctx.store), Cache.put(cache, entries))
  end
end
