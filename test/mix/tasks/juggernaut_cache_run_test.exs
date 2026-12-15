defmodule Mix.Tasks.JuggernautCacheRunTest do
  @moduledoc """
  The result cache and triage end to end (`DESIGN.md` §7.3, §7.4, E7) on a copy of
  `test/fixtures/plain_lib` committed to a git repository of its own: real workers
  measure the footprints, the cache is written on a clean tree and reused by the next
  run, and edits, weakened tests and triage claims change what is reused. The runs
  happen once, in order, in `setup_all`; the tests read their outcomes.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Cache
  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs
  alias Juggernaut.Telemetry

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @core "lib/plain_lib/core.ex"
  @text "lib/plain_lib/text.ex"
  @text_test "test/plain_lib/text_test.exs"

  setup_all do
    root = FixtureProject.copy!("plain_lib", "cache_plain_lib", git: true)

    # A test file whose every test is excluded is never probed, so the index never holds
    # it: a run the cache answers must not take it for stale (HOL-132).
    File.write!(Path.join(root, "test/plain_lib/skipped_test.exs"), """
    defmodule PlainLib.SkippedTest do
      use ExUnit.Case, async: true
      @moduletag :skip
      test "never runs", do: assert(PlainLib.Core.limit() == 10)
    end
    """)

    git!(root, ["add", "."])
    git!(root, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "skipped test"])

    cover = PoolHelpers.cover_root!("cache_plain_lib")
    Mix.shell(Mix.Shell.Process)
    Telemetry.attach_forwarder("cache-run-test", self())
    parent = self()

    on_exit(fn ->
      :telemetry.detach("cache-run-test")
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: &send(parent, {:progress, IO.iodata_to_binary(&1)})
    }

    store = Store.root(root)
    cache_file = Layout.cache_file(store)

    first = run(ctx, ~w(--full))
    first_cache = cache(cache_file)
    first_run = latest(store)
    second = run(ctx, ~w(--full))
    # The gate wrote its cached kills again, measured afresh (HOL-610).
    second_cache = cache(cache_file)
    lookups = drain_lookups()

    inner = run(ctx, ["--lane", "inner", "--files", @text])
    after_inner = cache(cache_file)
    no_cache = run(ctx, ["--no-cache", "--files", @core])
    release = run(ctx, ["--lane", "release", "--files", @core])

    edit!(root, @core, "def sign(0), do: :zero", "def sign(0), do: Function.identity(:zero)")
    edited = run(ctx, ["--files", @core])
    after_edit = cache(cache_file)
    git!(root, ["checkout", "--", @core])

    edit!(root, @text_test, "  test ", "  @tag :skip\n  test ")
    weakened = run(ctx, ["--files", @text])
    git!(root, ["checkout", "--", @text_test])

    survivor = pick(first_run, :survived, &(&1.file == @text))

    claim =
      CLI.run(Mix.Tasks.Juggernaut.Triage, [survivor, "--equivalent", "--reason", "same"], ctx)

    _claimed = drain(:info)
    triaged = run(ctx, ["--files", @text])

    # Gate runs with no cache to read, each changed once its pool is up (after the lookup,
    # before the cache is written): nothing changed, the tree made dirty, then the cache
    # directory's path made a file, so the write fails.
    File.rm_rf!(cache_file)
    clean = once_booted("clean", fn -> :ok end, ctx)
    clean_cache? = File.exists?(cache_file)
    File.rm_rf!(cache_file)
    core = Path.join(root, @core)
    dirtied = once_booted("dirty", fn -> File.write!(core, "# dirty\n", [:append]) end, ctx)
    git!(root, ["checkout", "--", @core])
    dirtied_cache? = File.exists?(cache_file)
    unwritable = once_booted("unwritable", fn -> File.write!(cache_file, "") end, ctx)
    unwritable_run = latest(store)
    File.rm_rf!(cache_file)

    %{
      root: root,
      first: first,
      first_cache: first_cache,
      first_run: first_run,
      second: second,
      second_cache: second_cache,
      lookups: lookups,
      inner: inner,
      after_inner: after_inner,
      no_cache: no_cache,
      release: release,
      edited: edited,
      after_edit: after_edit,
      weakened: weakened,
      survivor: survivor,
      claim: claim,
      triaged: triaged,
      clean: clean,
      clean_cache?: clean_cache?,
      dirtied: dirtied,
      dirtied_cache?: dirtied_cache?,
      unwritable: unwritable,
      unwritable_run: unwritable_run
    }
  end

  # A gate run of the core file with `change` made when its `pool_boot` phase ends: the
  # exit code and the summary, when the run printed one.
  defp once_booted(name, change, ctx) do
    handler = fn
      _event, _measurements, %{phase: :pool_boot}, _config -> change.()
      _event, _measurements, _meta, _config -> :ok
    end

    :ok = :telemetry.attach("cache-run-#{name}", [:juggernaut, :phase, :stop], handler, nil)

    try do
      argv = ["--files", @core, "--workers", "2", "--format", "agent", "--seed", "7"]
      code = CLI.run(Mix.Tasks.Juggernaut, argv, ctx)
      summaries = for json <- drain(:info), do: Jason.decode!(json)["summary"]
      _errors = drain(:error)
      %{code: code, summary: List.first(summaries)}
    after
      :telemetry.detach("cache-run-#{name}")
    end
  end

  defp git!(root, args) do
    {out, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    out
  end

  defp edit!(root, file, from, to) do
    path = Path.join(root, file)
    content = File.read!(path)
    true = String.contains?(content, from)
    File.write!(path, String.replace(content, from, to, global: false))
  end

  defp run(ctx, argv) do
    code = CLI.run(Mix.Tasks.Juggernaut, argv ++ ~w(--workers 2 --format agent --seed 7), ctx)
    [json] = drain(:info)
    _errors = drain(:error)
    %{code: code, summary: Jason.decode!(json)["summary"], progress: drain_progress()}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  defp drain_progress do
    receive do
      {:progress, line} -> line <> "\n" <> drain_progress()
    after
      0 -> ""
    end
  end

  defp drain_lookups do
    receive do
      {:juggernaut_telemetry, [:juggernaut, :cache, :lookup], measurements, _meta} ->
        [measurements | drain_lookups()]

      {:juggernaut_telemetry, _event, _measurements, _meta} ->
        drain_lookups()
    after
      0 -> []
    end
  end

  # Every shard of the cache directory, decoded, by shard path; and every entry in them.
  defp cache(dir) do
    shards = dir |> Path.join("*/*.json") |> Path.wildcard()
    decoded = Map.new(shards, &{Path.relative_to(&1, dir), &1 |> File.read!() |> Jason.decode!()})
    entries = for {_path, shard} <- decoded, do: Cache.load(dir, shard["globals"]).entries
    %{"shards" => decoded, "entries" => Enum.reduce(entries, %{}, &Map.merge/2)}
  end

  defp latest(store) do
    {:ok, run} = Runs.load(store, {:latest, 0})
    run
  end

  defp pick(run, status, filter) do
    run.mutants
    |> Enum.filter(&(filter.(&1) and run.results[&1.id].status == status))
    |> Enum.map(& &1.id)
    |> Enum.sort()
    |> hd()
  end

  defp entries(context), do: context.first_cache["entries"]

  test "a clean gate run records its kills and survivors", context do
    counts = context.first.summary["counts"]
    entries = entries(context)

    assert counts["reused"] == 0

    assert context.first_cache["shards"]
           |> Map.values()
           |> Enum.map(& &1["format"])
           |> Enum.uniq() == [2]

    statuses = entries |> Map.values() |> Enum.frequencies_by(& &1["status"])
    assert statuses == %{"killed" => counts["killed"], "survived" => counts["survived"]}

    # Every kill rests on the function it mutated and on its killing test's file.
    keys = Map.new(context.first_run.mutants, &{&1.key, &1})

    for {key, %{"status" => "killed"} = entry} <- entries do
      mutant = keys[key]
      {fun, arity} = mutant.function
      own = "#{mutant.module}|#{fun}/#{arity}"
      assert Map.has_key?(entry["footprint"][mutant.file]["functions"], own)
      assert Map.keys(entry["tests"]) == [entry["result"]["killed_by"]["file"]]
    end
  end

  test "the next run reuses every recorded result, with its recorded time", context do
    first = context.first.summary
    second = context.second.summary

    recorded =
      entries(context) |> Map.values() |> Enum.map(& &1["result"]["duration_ms"]) |> Enum.sum()

    # A gate run measures each cached kill again by its normal job (HOL-610): the run
    # reuses, and its progress line counts, the other results; the kills are fresh.
    {killed, kept} =
      entries(context) |> Map.values() |> Enum.split_with(&(&1["result"]["status"] == "killed"))

    kills = length(killed)
    assert kills > 0
    kept_ms = kept |> Enum.map(& &1["result"]["duration_ms"]) |> Enum.sum()
    assert second["counts"]["reused"] == length(kept)
    assert second["reused"]["results"] == length(kept)
    assert second["reused"]["recorded_ms"] == kept_ms
    assert second["reused"]["basis"] == "recorded durations of the reused results"
    # The progress says so once the cache is looked up, not 0 at the plan (0.2.2).
    assert context.second.progress =~ "cache: #{length(kept)} results reused ("

    assert second["reused"]["verify"] == %{
             "verified" => kills,
             "remeasured" => kills,
             "failed" => 0,
             "errors" => 0
           }

    refute context.second.progress =~ ~r/plan: [^\n]* reused/

    assert Map.take(second["counts"], ~w(killed survived no_coverage)) ==
             Map.take(first["counts"], ~w(killed survived no_coverage))

    assert second["verdict"] == first["verdict"] and second["exit_code"] == first["exit_code"]
    # The first run looked up and found nothing; the second found everything.
    assert [%{hits: 0, recorded_ms: 0}, %{hits: hits, misses: 0, recorded_ms: ^recorded}] =
             context.lookups

    assert hits == map_size(entries(context))
  end

  test "a run the cache answers whole boots no pool (HOL-132)", context do
    first = context.first.summary["durations_ms"]["phases"]
    # In the inner lane: a gate run boots one to verify the cached kills (HOL-610).
    second = context.inner.summary["durations_ms"]["phases"]
    assert Map.has_key?(context.second.summary["durations_ms"]["phases"], "pool_boot")

    assert Map.has_key?(first, "pool_boot")
    refute Map.has_key?(second, "pool_boot")
    refute Map.has_key?(second, "mutants")
    assert Map.has_key?(second, "probe")
    assert second["probe"] < first["pool_boot"] + first["probe"]
    assert File.exists?(Layout.coverage_warm_file(Store.root(context.root)))
  end

  test "each run says why the cache missed and what it wrote, or why nothing", context do
    first = context.first.summary
    entries = map_size(entries(context))

    assert first["reused"]["miss"]["globals"] == "nothing has been cached yet"
    assert first["reused"]["miss"]["mutants"]["new"] > 0
    assert first["cache_written"] == %{"written" => true, "entries" => entries, "reason" => nil}

    second = context.second.summary
    assert second["reused"]["miss"] == %{"globals" => nil, "mutants" => %{}, "unkeyed" => []}

    # The kills it measured again are written again, as fresh results.
    kills = entries(context) |> Map.values() |> Enum.count(&(&1["result"]["status"] == "killed"))
    assert second["cache_written"] == %{"written" => true, "entries" => kills, "reason" => nil}

    assert context.inner.summary["cache_written"]["reason"] ==
             "the inner lane only reads the cache"

    assert context.no_cache.summary["reused"]["miss"] == nil
    assert context.no_cache.summary["cache_written"]["reason"] == "--no-cache"

    assert context.release.summary["cache_written"]["reason"] ==
             "the release lane neither reads nor writes the cache"

    assert context.edited.summary["reused"]["miss"]["mutants"]["code"] > 0

    assert context.dirtied.summary["cache_written"]["reason"] =~
             "the tree changed during the run: uncommitted changes in lib/plain_lib/core.ex"
  end

  test "writing the cache is a phase of its own, inside the recorded wall (E5-3)", context do
    # On notbot a 150 MB cache took 318 s after the run's files, in no phase and outside
    # the recorded wall.
    durations = context.first.summary["durations_ms"]

    assert Map.has_key?(durations["phases"], "cache")
    assert durations["wall"] >= durations["phases"] |> Map.values() |> Enum.sum()

    phases = Enum.map(context.first_run.phases, & &1.name)
    assert Enum.take(phases, -2) == [:cache, :report]
    cache = Enum.find(context.first_run.phases, &(&1.name == :cache))
    assert cache.started_ms + cache.duration_ms <= context.first_run.summary.wall_ms

    # A run that writes no cache has no such phase.
    for run <- [context.inner, context.no_cache, context.release],
        do: refute(Map.has_key?(run.summary["durations_ms"]["phases"], "cache"))
  end

  test "a gate run whose tree is dirty by the end writes no cache; its cache phase only checks",
       context do
    # The same run left clean writes the cache, in its phase.
    assert context.clean_cache?
    assert Map.has_key?(context.clean.summary["durations_ms"]["phases"], "cache")

    dirtied = context.dirtied
    assert dirtied.code in [0, 1]
    assert dirtied.summary["counts"]["reused"] == 0
    assert Map.has_key?(dirtied.summary["durations_ms"]["phases"], "mutants")
    # The phase holds the clean-tree check, which finds the tree dirty and writes nothing.
    assert Map.has_key?(dirtied.summary["durations_ms"]["phases"], "cache")
    refute context.dirtied_cache?
  end

  test "a cache that cannot be written ends the run as an infrastructure error, recorded",
       context do
    assert context.unwritable.code == 3
    run = context.unwritable_run

    assert run.summary.exit_code == 3
    assert run.summary.error =~ "cannot write"
    # Recorded with the phases it got through: the cache phase last, no report.
    assert run.phases |> Enum.map(& &1.name) |> List.last() == :cache
    refute Enum.any?(run.phases, &(&1.name == :report))
  end

  test "the inner lane reads the cache but never writes it", context do
    assert context.inner.summary["counts"]["reused"] > 0

    assert context.after_inner == context.second_cache
  end

  test "--no-cache and the release lane neither read nor reuse", context do
    assert context.no_cache.summary["counts"]["reused"] == 0
    assert context.release.summary["counts"]["reused"] == 0
  end

  test "an edit in a function brings down exactly the results resting on it", context do
    sign = "Elixir.PlainLib.Core|sign/1"
    core_keys = for m <- context.first_run.mutants, m.file == @core, into: MapSet.new(), do: m.key

    # A gate reuses no kill (HOL-610): the other results not resting on the edit.
    expected =
      Enum.count(entries(context), fn {key, entry} ->
        MapSet.member?(core_keys, key) and entry["result"]["status"] != "killed" and
          not Map.has_key?(entry["footprint"][@core]["functions"], sign)
      end)

    assert expected > 0
    assert context.edited.summary["counts"]["reused"] == expected
    # The tree was dirty: nothing was written.
    assert context.after_edit == context.second_cache
  end

  test "weakened tests stop reuse and are surfaced in the summary", context do
    summary = context.weakened.summary

    assert summary["counts"]["reused"] == 0
    assert [%{"kind" => "skip_tag", "file" => @text_test} | _] = summary["weakening"]
  end

  test "an applying triage claim makes the mutant equivalent and is surfaced", context do
    assert context.claim == 0
    summary = context.triaged.summary
    survivor = context.survivor

    assert summary["counts"]["equivalent"] == 1

    assert [%{"id" => ^survivor, "state" => "applies", "core" => false}] =
             summary["triage_claims"]
  end
end
