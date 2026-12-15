defmodule Juggernaut.Engine do
  @moduledoc """
  One mutation run from end to end (design notes §10.1), and `check/1` of named mutants.

  `run/1`, in timed phases (`Juggernaut.Telemetry.span_phase/3`, recorded as
  `Juggernaut.Phase`s):

    0. `:prepare` - what comes before the run's span: the checkout read (commit and
       dirty hash), the cache's start (the triage file, the clean-tree check and the
       digest of the files cached results rest on, which reads every tracked file outside
       the code and tests) and the checkout lock. It is timed from the request, so it has
       no telemetry span; its events follow `run_started`;
    1. `:plan` and `:mutate` - the scope's files and their mutants
       (`Juggernaut.Plan`); ignore errors (and, under `strict_ignores`, warnings) stop
       the run with exit 2; so does a plan of more mutants than `plan_limit` unless
       `--size-ok` (`Juggernaut.Plan.Size`); ignored mutants are results already, and so
       are those whose triage claim applies (`equivalent`, `Juggernaut.Engine.Reuse`); the
       ignore comments that are new since the base, or the last comparable run, are found
       for the summary (`Juggernaut.Ignore.Added`);
    2. `:compile` - the metamutants built and compiled in the sandbox
       (`Juggernaut.Schemata`); mutants that do not compile are `compile_error`, and those
       the compile budget gave up on before proving either way are `unproven`;
    3. `:pool_boot` - the warm pool (`Juggernaut.Pool`), sized by the config and
       `--workers` within the connection budget, booted and its partitions proven; a
       run outside the gate lane that the cache answers whole, at code, tests and config
       a pool last saw, boots none (`Juggernaut.Coverage.Warm`): its `probe` is the
       lookup alone, from the index, and it has no `pool_boot` or `mutants` phase. A gate
       run that reuses any result boots one (HOL-610), for its baseline and its cached
       kills' jobs;
    4. `:probe` - coverage (`Juggernaut.Coverage`, probing only what the index says is
       stale; the index is written back), the result cache (the jobs whose cached
       result stands are reused, `Juggernaut.Cache`), then the baseline (`Juggernaut.Pool.Baseline`)
       over every test a job will run (the whole suite when there are boot-lane
       mutants), which proves each worker and records the durations the schedule and
       the timeouts are calibrated from. In a gate run the baseline is planned from
       every mutant of the build, reused survivors included, as a `--no-cache` run plans
       it (HOL-610); the inner lane plans it from the jobs alone;
    5. `:mutants` - the jobs (`Juggernaut.Runner.Schedule`, `Juggernaut.Runner`), with
       control, and the reconfirmation of core survivors on a fresh worker, in the gate
       and release lanes; a boot-set mutant that tests run again after boot is tried
       here first (warm-first), never settled here: a kill only gives its tests a strike
       in the boot lane;
    6. `:boot_lane` - after the pool stops, each boot-set mutant on a fresh worker of its
       own (its strike's tests first), as many at once as
       `Juggernaut.Runner.BootLane.concurrency/2` allows, each slot with its own
       partition (with `spares`, a held worker per slot boots each job from a VM parked
       while the job before ran); the run records its boot set (`Run.boot_lane`);
    7. `:cache` - in a run that may write the result cache, the check that the tree is
       still clean at the commit the run started on (`git status`), then the entries of
       the jobs that ran;
    8. `:report` - the verdict (`Juggernaut.Verdict`); then the run files and the history
       line are written (`Juggernaut.Store`), after the run's clock stops.

  The checkout lock is held for the whole run and refreshed every minute. A phase that
  fails with an infrastructure error ends the run (exit 3); the run is still recorded,
  with the phases it got through, the results it had, `summary.error` and verdict
  `:error` (no cache entries), and the error's details name it (`run_id`).
  `--budget` counts from the start of the run. The previous killer of each mutant comes
  from the latest scored run.

  `check/1` runs named mutants of the latest scored run again, the gate lane's way
  (control on, no reconfirmation, no cache), without recording a run.
  """

  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Config
  alias Juggernaut.Coverage
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Coverage.Warm
  alias Juggernaut.Engine.Checkout
  alias Juggernaut.Engine.Harness
  alias Juggernaut.Engine.Reconfirm
  alias Juggernaut.Engine.Request
  alias Juggernaut.Engine.Reuse
  alias Juggernaut.Engine.Verify
  alias Juggernaut.Error
  alias Juggernaut.Ignore
  alias Juggernaut.MutantId
  alias Juggernaut.Phase
  alias Juggernaut.Plan
  alias Juggernaut.Plan.Git
  alias Juggernaut.Plan.Size
  alias Juggernaut.Pool
  alias Juggernaut.Pool.Env
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Runner
  alias Juggernaut.Runner.BootLane
  alias Juggernaut.Runner.Schedule
  alias Juggernaut.Sandbox
  alias Juggernaut.Sandbox.Watch
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Runs
  alias Juggernaut.Store.Unfinished
  alias Juggernaut.Telemetry
  alias Juggernaut.TestLanes
  alias Juggernaut.TestRef
  alias Juggernaut.Triage
  alias Juggernaut.Verdict
  alias Juggernaut.View
  alias Juggernaut.WarmSafe

  @progress {__MODULE__, :progress}
  @boot_reason "it runs while the app starts or the tests load"
  @warm_unwritten %{written: false, entries: 0, reason: "a warm run does not write the cache"}
  # The inventory's warnings a run tells (HOL-176): a route that matched no call in a full
  # scan, core patterns that name nothing (under `unmatched_core: :warn`), exclude globs
  # that exclude nothing (HOL-186), `mutare:ignore` comments honoured through the default
  # prefixes (HOL-217), the files that widened a `--changed` scope to the core
  # (HOL-212), the changed tests the coverage index does not know, followed by name
  # (HOL-299), and the lines whose mutants have no clear place (HOL-601). Its ignore warnings
  # stop it only under strict_ignores (`check_ignores/2`).
  @plan_warnings [
    :unused_route,
    :unmatched_core,
    :unused_exclude,
    :deprecated_ignore_prefix,
    :widened_to_core,
    :not_widened,
    :test_followed_by_name,
    :unclear_column
  ]

  @typedoc """
  What to run. Required: `:root`, `:config`, `:lane`, `:scope`. Optional: `:env`
  (`System.get_env/0`), `:argv`, `:seed` (random), `:workers`, `:max_mutants`,
  `:budget_ms`, `:fail_fast` (default: on in the inner lane only), `:strict_ignores`,
  `:plan_opts` (`Juggernaut.Plan.resolve/3`), `:deps_path` (the project's
  dependencies, default `deps`), `:path_deps` (the directories of its path dependencies,
  which the result cache rests on; default none: `mix juggernaut` passes
  `Mix.Tasks.Juggernaut.path_deps/0`, and an API caller that leaves it out gets no
  path-dependency key, so a change to one reuses stale results), `:worker_opts` (extra `Juggernaut.Pool.Worker`
  options), `:git` (a git runner), `:on_event` (called with each run event of
  `t:Juggernaut.View.Stream.event/0` as it happens: `run_started`, `phase_started`,
  `phase_finished`, `plan`, `mutant`, `run_finished`), `:record?` (write the run files, default
  true), `:reconfirm?` (reconfirm core survivors, default true), `:cache` (use the result
  cache as the lane allows, default true; `Juggernaut.Cache.mode/3`), `:inventory_filter`
  (narrows the inventory), `:warm_safe` (settle the boot-set mutants of functions declared
  warm-safe on a warm worker, `Juggernaut.WarmSafe`; default true, never in the release
  lane). Validated by `Juggernaut.Engine.Request`: a missing, unknown
  or mistyped key is a usage error.
  """
  @type request :: Request.t()

  @doc "Runs mutation testing (see the module doc)."
  @spec run(request()) :: {:ok, Run.t()} | {:error, Error.t()}
  def run(request) do
    with {:ok, request} <- Request.validate(request, :run), do: validated_run(request)
  end

  defp validated_run(request) do
    t0 = now()
    request = defaults(request)
    store = Store.root(request.root)
    specs = Reuse.checkout_inputs(request.config.paths, test_paths(request.config))
    checkout = Checkout.read(request.root, request.git, specs)

    run =
      Run.new(
        lane: request.lane,
        scope: request.scope,
        env: request.env,
        argv: request.argv,
        seed: request.seed,
        config_fingerprint: request.config.fingerprint,
        commit: checkout.commit,
        dirty?: checkout.dirty?,
        dirty_hash: checkout.dirty_hash
      )

    with {:ok, reuse} <- Reuse.start(request, test_paths(request.config)),
         {:ok, warm_safe} <- warm_safe(request) do
      state = %{
        run: run,
        request: request,
        store: store,
        phases: [],
        mutants: [],
        planned: [],
        # A plan error is a usage or config error, never recorded with a summary, so:
        # juggernaut:ignore[boolean] a summary reads it only once the plan step has set it
        base_is_head: false,
        new_ignores: {[], nil},
        reuse: reuse,
        t0: t0,
        warm_safe: warm_safe,
        cache_written: nil,
        verify: nil,
        warm_fingerprint: nil,
        takeover: nil,
        index_moved_aside: nil
      }

      locked(store, run.id, request, fn takeover, layout ->
        moved = Layout.moved_index(layout) || request[:index_moved_aside]
        marked(%{state | takeover: takeover, index_moved_aside: moved})
      end)
    end
  end

  # The warm-safe declarations a run honours: none in the release lane or when the
  # request turns them off (`--verify`), which then reads no file.
  defp warm_safe(%{lane: :release}), do: {:ok, %WarmSafe{}}
  defp warm_safe(%{warm_safe: false}), do: {:ok, %WarmSafe{}}
  defp warm_safe(request), do: WarmSafe.read(request.root)

  defp spanned(%{run: run} = state) do
    meta = %{run_id: run.id, lane: run.lane, scope: run.scope.kind}

    Telemetry.span_run(meta, fn ->
      state = %{state | phases: [prepared(state)]}
      Process.put(@progress, state)

      result =
        try do
          state |> pipeline() |> record_failure()
        after
          Process.delete(@progress)
        end

      {result, stop_meta(result)}
    end)
  end

  # The `:prepare` phase: from the request to the run's span (design notes §15).
  defp prepared(state), do: %Phase{name: :prepare, started_ms: 0, duration_ms: now() - state.t0}

  # A run ended by an infrastructure error (exit 3) is recorded with the phases it got
  # through, the results it had and the error, so `profile` and `report` can show where
  # its time went. The state is the one the last phase left (`phase/3`).
  # A run that records nothing (a check) returns the error as it is: no run id names it.
  defp record_failure({:error, %Error{type: :infrastructure} = error}) do
    case Process.get(@progress) do
      %{request: %{record?: false}} -> {:error, error}
      state -> recorded_failure(state, error)
    end
  end

  defp record_failure(result), do: result

  defp recorded_failure(state, error) do
    written = %{written: false, entries: 0, reason: "the run ended with an error"}

    {summary, unscored} = summarize(state)

    summary = %{
      summary
      | verdict: :error,
        exit_code: 3,
        error: error.message,
        cache_written: written
    }

    run = finished_run(state, %{recycles: []}, summary, unscored)

    case record(state, run) do
      :ok -> {:error, %{error | details: Map.put(error.details, :run_id, run.id)}}
      {:error, _not_recorded} -> {:error, error}
    end
  end

  defp stop_meta({:ok, %Run{summary: summary}}),
    do: %{verdict: summary.verdict, exit_code: summary.exit_code, counts: summary.counts}

  defp stop_meta({:error, error}),
    do: %{verdict: :error, exit_code: ExitCode.of(error), counts: %{}}

  @doc false
  # The request's optional keys filled in (`t:request/0`).
  @spec defaults(map()) :: map()
  def defaults(request) do
    Map.merge(
      %{
        env: System.get_env(),
        argv: [],
        seed: :rand.uniform(999_999),
        workers: nil,
        max_mutants: nil,
        budget_ms: nil,
        fail_fast: request.lane == :inner,
        strict_ignores: false,
        plan_opts: [],
        deps_path: Path.join(request.root, "deps"),
        path_deps: [],
        worker_opts: [],
        git: &Checkout.quiet/2,
        on_event: fn _event -> :ok end,
        record?: true,
        reconfirm?: true,
        verify?: true,
        cache: true,
        inventory_filter: &{:ok, &1},
        lock?: true,
        force_unlock: false,
        size_ok: false,
        fail_on_empty: false,
        warm_safe: true,
        harness: Harness
      },
      request
    )
  end

  defp locked(_store, _run_id, %{lock?: false}, fun), do: fun.(nil, :current)

  defp locked(store, run_id, request, fun) do
    with {:ok, layout} <- Layout.ensure(store),
         {:ok, lock} <- Lock.acquire(store, run_id, force: request.force_unlock) do
      refresher = spawn_link(fn -> refresh(lock) end)

      try do
        fun.(Lock.takeover_message(lock), layout)
      after
        Process.unlink(refresher)
        Process.exit(refresher, :kill)
        Lock.release(lock)
      end
    end
  end

  # A run that records nothing (a check) is none that `latest` could mean.
  defp marked(%{request: %{record?: false}} = state), do: spanned(state)

  defp marked(state),
    do: Unfinished.track(state.store, state.run.id, fn -> spanned(state) end)

  defp refresh(lock) do
    Process.sleep(Lock.heartbeat_ms())
    Lock.refresh(lock)
    refresh(lock)
  end

  defp pipeline(state) do
    state.request.on_event.({:run_started, state.run})

    # The `:prepare` phase, timed before the run's span (`prepared/1`), is told first.
    [prepare] = state.phases
    state.request.on_event.({:phase_started, prepare.name})
    state.request.on_event.({:phase_finished, prepare})

    Enum.each(
      takeover_warnings(state) ++ moved_aside_warnings(state) ++ state.reuse.warnings,
      &state.request.on_event.({:warning, &1})
    )

    told(state)

    with {:ok, state} <- plan(state),
         {:ok, outcome, state} <- test_mutants(state.mutants, state) do
      finish(outcome, state)
    end
  end

  # A checkout lock taken over from a run that is gone (or removed by --force-unlock) is
  # said once the run has started, so every output format shows it.
  defp takeover_warnings(%{takeover: nil}), do: []

  defp takeover_warnings(%{takeover: message}),
    do: [%{code: :lock_takeover, message: message, file: nil, line: nil}]

  # A coverage index lost to a store moved aside (by this run, or by the warm server as it
  # started) is said once the run has started, so every output format shows it, and is kept
  # in the run's scope, so its documents name it (HOL-320).
  defp moved_aside_warnings(%{index_moved_aside: nil}), do: []

  defp moved_aside_warnings(%{index_moved_aside: index}),
    do: [
      %{
        code: :index_moved_aside,
        message: View.index_moved_aside_line(index),
        file: nil,
        line: nil
      }
    ]

  # The warm server hands its lost index to its runs until one has said it (HOL-320).
  defp told(%{index_moved_aside: index, request: %{index_told: told}}) when is_binary(index),
    do: told.()

  defp told(_state), do: :ok

  defp plan(state) do
    %{config: config, scope: scope, lane: lane} = request = state.request

    # What widened the plan is told before the inventory's checks, so a widened plan they
    # refuse (plan_limit, an ignore comment in a core file) says why it grew (HOL-212).
    with {{:ok, plan}, state} <-
           phase(state, :plan, fn -> Plan.resolve(config, scope, request.plan_opts) end),
         :ok <- Enum.each(plan.warnings, &request.on_event.({:warning, &1})),
         {{:ok, inventory}, state} <-
           phase(state, :mutate, fn -> inventoried(plan, config, lane, state) end) do
      warnings = Enum.filter(inventory.warnings -- plan.warnings, &(&1.code in @plan_warnings))
      Enum.each(warnings, &request.on_event.({:warning, &1}))
      Enum.each(claim_warnings(inventory, state), &request.on_event.({:warning, &1}))

      scope =
        plan.scope
        |> unmatched_core(warnings)
        |> widened(plan.warnings)
        |> index_moved_aside(state)

      {:ok,
       %{
         state
         | run: %{state.run | scope: scope},
           mutants: inventory.mutants,
           planned: plan.files,
           new_ignores: inventory.new_ignores,
           base_is_head: plan.base_is_head
       }}
    else
      {{:error, error}, _state} -> {:error, error}
    end
  end

  # HOL-601: only a run that plans every mutant can say that a claim names none.
  defp claim_warnings(inventory, state) do
    if whole?(state.request),
      do: Triage.unmatched_warnings(state.reuse.triage, inventory.mutants),
      else: []
  end

  defp index_moved_aside(scope, %{index_moved_aside: nil}), do: scope

  defp index_moved_aside(scope, %{index_moved_aside: index}),
    do: Map.put(scope, :index_moved_aside, index)

  # The core patterns that named nothing go in the run's scope, so its documents list them.
  defp unmatched_core(scope, warnings) do
    case for(%{code: :unmatched_core, patterns: patterns} <- warnings, do: patterns) do
      [] -> scope
      # juggernaut:ignore[map_keyword] a resolved scope has no unmatched_core yet
      [patterns] -> Map.put(scope, :unmatched_core, patterns)
    end
  end

  # What widened a `--changed` scope goes in the run's scope, so its documents say why
  # core files are in it, or that it could not be widened (HOL-212).
  defp widened(scope, warnings) do
    case for(%{code: code, by: by} <- warnings, do: %{by: by, core: code == :widened_to_core}) do
      [] -> scope
      # juggernaut:ignore[map_keyword] a resolved scope has no widened key yet
      [widened] -> Map.put(scope, :widened, widened)
    end
  end

  defp inventoried(plan, config, lane, state) do
    with {:ok, inventory} <- inventory(plan, config, lane, state.request),
         do: {:ok, Map.put(inventory, :new_ignores, new_ignores(inventory, plan, state))}
  end

  # HOL-597: the planned files' ignore comments that are new. A run that records nothing (a
  # check) has no report to name them in.
  defp new_ignores(_inventory, _plan, %{request: %{record?: false}}), do: {[], nil}

  defp new_ignores(inventory, plan, %{request: request} = state) do
    git = Keyword.get(request.plan_opts, :git, &Git.run/2)

    inventory.files
    |> Ignore.Added.find(%{
      root: request.root,
      prefixes: request.config.ignore_prefixes,
      # Git would warn of every file whose line endings it may convert.
      git: fn args, root -> git.(["-c", "core.safecrlf=false" | args], root) end,
      scope: plan.scope,
      base: request.config.base,
      argv: request.argv,
      records: History.read(state.store).records
    })
    |> compared(request)
  end

  # A comparison that failed decides no run: the run says it did not compare, and why.
  defp compared({[], nil, why}, request) do
    request.on_event.(
      {:warning,
       %{
         code: :new_ignores_not_compared,
         message:
           "new ignore comments were not compared " <>
             String.trim_trailing(why, ".") <>
             ", so the reports say that nothing was compared (new_ignores_since is null)",
         file: nil,
         line: nil
       }}
    )

    {[], nil}
  end

  defp compared(found, _request), do: found

  defp inventory(plan, config, lane, request) do
    with {:ok, inventory} <- Plan.inventory(plan, config, lane),
         :ok <- check_ignores(inventory, request.strict_ignores || config.strict_ignores),
         {:ok, inventory} <- request.inventory_filter.(inventory),
         :ok <- check_size(inventory, request, plan) do
      {:ok, inventory}
    end
  end

  # The size guard (`plan_limit`): a plan larger than it is refused unless `--size-ok`.
  defp check_size(inventory, request, plan) do
    widened = for %{code: :widened_to_core, by: by} <- plan.warnings, do: by

    Size.check(inventory, request.config.plan_limit,
      size_ok: request.size_ok,
      max_mutants: request.max_mutants,
      # juggernaut:ignore[collection] a plan has one widened_to_core warning at most
      widened: List.first(widened),
      history: fn -> History.read(Store.root(request.root)).records end
    )
  end

  @doc """
  `:ok`, or the usage error listing ignore-comment errors and, when `strict?`, the
  ignore warnings (a route that matched no call, a core pattern that names nothing, an
  exclude glob that excludes nothing and what widened a `--changed` scope stay warnings).
  """
  @spec check_ignores(Plan.inventory(), boolean()) :: :ok | {:error, Error.t()}
  def check_ignores(%{errors: errors, warnings: warnings}, strict?) do
    ignore_warnings =
      if strict?, do: Enum.reject(warnings, &(&1.code in @plan_warnings)), else: []

    case errors ++ ignore_warnings do
      [] -> :ok
      issues -> {:error, ignore_error(issues)}
    end
  end

  defp ignore_error(issues) do
    lines = Enum.map_join(issues, "\n", &"  #{&1.file}:#{&1.line}: #{&1.message}")

    details = %{
      issues: Enum.map(issues, &Map.update!(&1, :code, fn code -> Atom.to_string(code) end))
    }

    Error.usage("invalid ignore comments:\n" <> lines, details)
  end

  # Everything between the inventory and the boot lane.
  defp test_mutants(mutants, state) do
    {ignored, live} = Enum.split_with(mutants, & &1.ignore)
    state.request.on_event.({:plan, plan_event(mutants, ignored)})
    state = put_results(state, Enum.map(ignored, &ignored_result/1), true)
    {equivalent, live, reuse} = Reuse.triage(state.reuse, live, state.request.root)
    state = put_results(%{state | reuse: reuse}, equivalent, true)

    with {:ok, build, state} <- compile(live, state),
         Enum.each(
           index_warnings(build, state.request),
           &state.request.on_event.({:warning, &1})
         ),
         {:ok, outcome, state} <- reused_or_pooled(build, state) do
      {:ok, outcome, %{state | mutants: merge_switches(mutants, build.mutants)}}
    end
  end

  # HOL-132: when the cache answers every job, the pool is not booted at all. The boot
  # info a pool would give (the test inventory and the boot set) comes from the last runs
  # at the same code, tests and config (`Juggernaut.Coverage.Warm`), and the selections
  # from a coverage index that needs no probe. Otherwise the run boots its pool as before.
  defp reused_or_pooled(build, state) do
    state = %{state | warm_fingerprint: warm_fingerprint(build, state)}
    started_ms = now() - state.t0

    case unpooled(build, state) do
      {:ok, plan} -> {:ok, %{plan: nil, recycles: []}, settle(plan, started_ms, state)}
      :pool -> pooled(build, state)
    end
  end

  # Only a run that reads the cache can be answered by it.
  defp warm_fingerprint(%{mutants: []}, _state), do: nil
  defp warm_fingerprint(_build, %{reuse: %{mode: :off}}), do: nil

  defp warm_fingerprint(_build, state),
    do: Warm.fingerprint(state.request.config, test_paths(state.request.config))

  # juggernaut:ignore[clause_drop] Warm.read/2 finds no record for a nil fingerprint, so it pools anyway
  defp unpooled(_build, %{warm_fingerprint: nil}), do: :pool

  defp unpooled(build, state) do
    store = state.store
    keys = Enum.map(build.mutants, & &1.key)

    with %{} = warm <- Warm.read(Layout.coverage_warm_file(store), state.warm_fingerprint),
         %MapSet{} = boot <- Warm.boot_keys(warm, keys),
         # A boot-set mutant is never cached (`Cache.entries/2`), so the lookup would miss it too.
         # juggernaut:ignore[conditional] the lookup in answered/6 misses a boot-set mutant
         true <- MapSet.size(boot) == 0,
         %Index{} = index <- Index.read(Layout.coverage_index_file(store)),
         current = warm_current(build, warm, state.request),
         inventory = Coverage.inventory(warm.tests),
         {:files, stale} <- Index.stale(index, current),
         false <- Enum.any?(Map.keys(stale), &Map.has_key?(inventory, &1)) do
      answered(build, warm, index, current, inventory, state)
    else
      _no_record_boot_set_or_stale -> :pool
    end
  end

  defp warm_current(build, warm, request) do
    current_hashes(build, warm, request)
    |> Map.put(:keys, Index.keys_by_source(build.mutants))
    |> Map.put(:key_functions, Index.key_functions(build.mutants))
  end

  # The plan when the cache answers every job and none goes to the boot lane, else :pool.
  # Only the runnable test files are probed (`Juggernaut.Coverage.run/2`), so a test file
  # whose every test is excluded is never in the index and does not count as stale.
  defp answered(build, warm, index, current, inventory, state) do
    request = state.request
    selections = Coverage.selections(build.mutants, Index.labels(index), MapSet.new(), inventory)
    # `Schedule.plan/2` orders each job's tests itself.
    runnable = inventory |> Map.values() |> Enum.concat()

    schedule =
      Schedule.plan(build.mutants,
        selections: selections,
        tests: runnable,
        durations: %{},
        killers: %{},
        timeout: TestLanes.timeout(request.config, :unit),
        integration: TestLanes.integration(warm.tests, request.config),
        integration_timeout: TestLanes.timeout(request.config, :integration)
      )

    # A run told one lookup: this one only when it answers the run (else the pooled run
    # looks up again, in `baseline/6`).
    ctx = Map.put(reuse_ctx(state, current, warm.tests), :tell?, false)
    {reused, misses, reuse} = Reuse.lookup(state.reuse, schedule.jobs, ctx)

    # The boot set was checked in `unpooled/2`, so no job goes to the boot lane here. A gate
    # run needs workers for any reused result: a kill to measure again, or the baseline
    # its survivors' tests run in (HOL-610).
    if misses == [] and not pooled?(reused, reuse, request) do
      Reuse.told(reuse, state.run.id)
      {:ok, Map.merge(schedule, %{reused: reused, reuse: reuse})}
    else
      :pool
    end
  end

  defp pooled?(reused, reuse, request),
    do: reused != [] and Verify.wanted?(request, reuse.mode)

  # The mutants of the cached kills a run measures again: none yet in a run that verifies
  # them, nil in one that does not.
  defp verify_held(state) do
    if Verify.wanted?(state.request, state.reuse.mode), do: MapSet.new()
  end

  defp verify_counts(%{verify: nil}), do: nil
  defp verify_counts(state), do: Verify.counts(state.verify, state.run.results)

  defp reuse_ctx(state, current, inventory) do
    request = state.request

    %{
      root: request.root,
      run_id: state.run.id,
      store: state.store,
      fingerprint: request.config.fingerprint,
      test_paths: test_paths(request.config),
      git: request.git,
      current: current,
      inventory: inventory
    }
  end

  # The answered run's `probe` phase (coverage from the index and the cache lookup), timed
  # from `started_ms`, and its results.
  defp settle(plan, started_ms, state) do
    on_event = state.request.on_event

    phase = %Phase{
      name: :probe,
      started_ms: started_ms,
      duration_ms: now() - state.t0 - started_ms
    }

    on_event.({:phase_started, :probe})
    on_event.({:phase_finished, phase})
    reused_event(plan.reused, plan.reuse, on_event)
    reason = plan.reuse.unwritable || "every result came from the cache"
    written = %{written: false, entries: 0, reason: reason}
    state = %{state | phases: [phase | state.phases], reuse: plan.reuse, cache_written: written}
    state = %{state | verify: verify_held(state)}
    state = put_results(state, plan.reused, true)
    state = put_results(state, no_coverage_results(plan), true)
    Process.put(@progress, state)
    state
  end

  # The `:plan` event: every mutant of the inventory by file. Cache reuse is decided after
  # the probe, so it is reported by the `:reuse` event (`baseline/6`), per mutant
  # (`reused_from`) and in the summary, not here.
  defp plan_event(mutants, ignored) do
    %{
      mutants: length(mutants),
      by_file: Enum.frequencies_by(mutants, & &1.file),
      ignored: length(ignored)
    }
  end

  defp put_results(state, results, notify?) do
    results = Enum.map(results, &Verify.mark(&1, state.verify))

    if notify? do
      by_id = Map.new(state.mutants, &{&1.id, &1})
      Enum.each(results, &notify_result(state, &1, Map.fetch!(by_id, &1.mutant_id)))
    end

    results = Map.new(results, &{&1.mutant_id, &1})
    %{state | run: %{state.run | results: Map.merge(state.run.results, results)}}
  end

  defp notify_result(state, result, mutant) do
    result = Verify.mark(result, state.verify)
    state.request.on_event.({:mutant, mutant, result})

    Telemetry.mutant_stop(state.run.id, %{
      mutant_id: result.mutant_id,
      operator: mutant.operator,
      status: result.status,
      kill_kind: result.kill_kind,
      selection: result.selection,
      worker: result.worker,
      reused?: result.reused_from != nil,
      duration_ms: result.duration_ms,
      tests: length(result.tests)
    })
  end

  # Recycles are known once the jobs are done (`Worker.stats/1`), so they are reported then.
  defp notify_recycle(state, recycle) do
    state.request.on_event.(
      {:worker,
       %{worker: recycle.worker, state: :recycled, reason: recycle.reason, duration_ms: nil}}
    )
  end

  defp ignored_result(mutant),
    do: %Result{mutant_id: mutant.id, status: :ignored, reason: mutant.ignore.reason}

  defp merge_switches(mutants, switched) do
    switches = Map.new(switched, &{&1.id, &1.switch})
    Enum.map(mutants, &%{&1 | switch: Map.get(switches, &1.id)})
  end

  defp compile([], state), do: {:ok, %{mutants: [], excluded: []}, state}

  defp compile(live, state) do
    request = state.request

    {result, state} =
      phase(state, :compile, fn ->
        request.harness.build(request.root, inputs(request.root, live),
          sandbox: Sandbox.dir(request.root),
          deps_path: request.deps_path,
          paths: request.config.paths,
          bisect: request.config.bisect,
          bisect_file: request.config.bisect_file,
          build_key: state.reuse.build_key
        )
      end)

    with {:ok, build} <- result do
      # A mutant the build left unproven never ran: its origin is the build (`Result`).
      errors =
        for %{mutant: mutant, status: status, reason: reason} <- build.excluded,
            do: %Result{
              mutant_id: mutant.id,
              status: status,
              reason: reason,
              origin: origin(status)
            }

      {:ok, build, put_results(state, errors, true)}
    end
  end

  defp origin(:unproven), do: :build
  defp origin(:compile_error), do: nil

  defp inputs(root, mutants) do
    mutants
    |> Enum.group_by(& &1.file)
    |> Enum.sort()
    |> Enum.map(fn {file, file_mutants} ->
      %{file: file, source: File.read!(Path.join(root, file)), mutants: file_mutants}
    end)
  end

  defp pooled(%{mutants: []}, state), do: {:ok, %{plan: nil, recycles: []}, state}

  # The server's warm pool (design notes §12): reused, never stopped here; its workers load
  # the beams this run's compile changed before any job (`Juggernaut.Pool.Worker.reload/1`).
  defp pooled(build, state), do: watched(build, state, fn -> pool_run(build, state) end)

  # The sandbox is watched while the pool boots and the jobs run (`Juggernaut.Sandbox.Watch`):
  # checked before every boot and after every job, and put back from the project.
  defp watched(build, state, fun) do
    request = state.request
    sandbox = Sandbox.dir(request.root)
    # A watch left by a run that crashed holds the name: it watched another build.
    :ok = Watch.stop(sandbox)

    {:ok, _watch} =
      Watch.start_link(
        root: Path.expand(request.root),
        sandbox: sandbox,
        overrides: Map.get(build, :overrides, %{}),
        paths: request.config.paths,
        test_paths: test_paths(request.config)
      )

    try do
      fun.()
    after
      Watch.stop(sandbox)
    end
  end

  # A pool the server booted for this request is used as a cold run's is: its workers
  # loaded this build when they booted. A pool reused from an earlier request is warm: its
  # workers reload the beams this build changed, and the run does not write the cache
  # (`cache_phase/2`).
  defp pool_run(build, %{request: %{pool: provider}} = state) when is_function(provider, 1) do
    case provider.(state.request) do
      {:ok, pool, :fresh} -> with_pool(pool, build, state, :fresh)
      {:ok, pool, :reused} -> with_pool(pool, build, state, :warm)
      {:ok, pool} -> with_pool(pool, build, state, :warm)
      {:error, _error} = error -> error
    end
  end

  defp pool_run(build, state) do
    harness = state.request.harness

    with {:ok, pool_opts} <- pool_options(state.request) do
      {:ok, pool} = harness.start_pool(pool_opts)

      try do
        with_pool(pool, build, state, :cold)
      after
        harness.stop_pool(pool)
      end
    end
  end

  @doc """
  The `Juggernaut.Pool.start_link/1` options of a run's request: the size within the
  connection budget (at most `request.workers`), the worker environment and the sandbox.
  The server starts its warm pool with them and `reserve` 1: its pool stays up through
  the boot lane, which then has one peer's room left in the budget for its boot worker
  (`Juggernaut.Runner.BootLane.concurrency/2`). A run's own pool stops before its boot
  lane and reserves none.
  """
  @spec pool_options(map(), non_neg_integer()) :: {:ok, keyword()} | {:error, Error.t()}
  def pool_options(request, reserve \\ 0) do
    with {:ok, opts} <- Pool.options(request.config, System.schedulers_online(), reserve) do
      size = min(request.workers || opts[:size], opts[:size])

      {:ok,
       Keyword.merge(opts, [size: size, controller_env: request.env] ++ worker_opts(request))}
    end
  end

  defp boot_opts(config),
    do: %{
      setup: config.worker_setup,
      lasting: config.lasting_supervisors,
      lasting_servers: config.lasting_servers
    }

  defp worker_opts(request) do
    [sandbox: Sandbox.dir(request.root), boot: boot_opts(request.config)] ++
      request.worker_opts
  end

  defp with_pool(pool, build, state, temperature) do
    harness = state.request.harness
    {booted, state} = phase(state, :pool_boot, fn -> ready(harness, pool, temperature) end)

    with {:ok, infos} <- booted,
         workers = harness.workers(pool),
         seen = seen_recycles(harness, workers),
         {:ok, plan, state} <- probe(build, workers, infos, state, temperature) do
      state = %{state | run: %{state.run | workers: length(workers)}}
      {state, {plan, main}} = phase_with_state(state, :mutants, &run_jobs(plan, workers, &1))
      recycles = new_recycles(harness, workers, seen)
      Enum.each(recycles, &notify_recycle(state, &1))
      live = if temperature == :cold, do: 0, else: length(workers)

      outcome = %{
        plan: plan,
        main: main,
        recycles: recycles,
        live: live,
        warm: temperature == :warm,
        tests: test_inputs(infos),
        boot: boot_footprint(infos)
      }

      {:ok, outcome, state}
    end
  end

  defp ready(harness, pool, :warm) do
    with {:ok, _infos} <- harness.await(pool),
         :ok <- reload_all(harness, harness.workers(pool)),
         do: harness.await(pool)
  end

  defp ready(harness, pool, _cold_or_fresh), do: harness.await(pool)

  defp reload_all(harness, workers) do
    Enum.reduce_while(workers, :ok, fn {_index, pid}, :ok ->
      case harness.reload(pid) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # A warm pool's workers carry the recycles of earlier runs; a run reports its own.
  defp seen_recycles(harness, workers),
    do: Map.new(workers, fn {index, pid} -> {index, length(harness.stats(pid).recycles)} end)

  defp new_recycles(harness, workers, seen) do
    Enum.flat_map(workers, fn {index, pid} ->
      Enum.drop(harness.stats(pid).recycles, Map.fetch!(seen, index))
    end)
  end

  # Coverage, the cache lookup, then the baseline over every test the jobs will run (in a
  # gate run, every test a `--no-cache` run's jobs would run, `baseline_mutants/4`). A warm
  # run reads the coverage index and the warm record and writes neither (`cache_phase/2`).
  defp probe(build, workers, infos, state, temperature) do
    info = infos |> Enum.min_by(&elem(&1, 0)) |> elem(1)
    index_file = Layout.coverage_index_file(state.store)

    {result, state} =
      phase(state, :probe, fn ->
        current = current_hashes(build, info, state.request)

        with {:ok, coverage} <- coverage(build, workers, info, current, index_file, state.request),
             :ok <- write_index(index_file, coverage.index, temperature),
             :ok <- write_warm(build, info, state, temperature) do
          baseline(build, coverage, workers, info, current, state)
        end
      end)

    with {:ok, plan} <- result do
      state = put_results(%{state | reuse: plan.reuse, verify: plan.verify}, plan.reused, true)
      {:ok, plan, put_results(state, no_coverage_results(plan), true)}
    end
  end

  # What this run's pool told it, for a later run the cache answers whole (HOL-132).
  defp write_index(_index_file, _index, :warm), do: :ok
  defp write_index(index_file, index, _cold_or_fresh), do: Index.write(index_file, index)

  defp write_warm(_build, _info, _state, :warm), do: :ok
  defp write_warm(_build, _info, %{warm_fingerprint: nil}, _temperature), do: :ok

  defp write_warm(build, info, state, _cold_or_fresh) do
    site_mutants = Coverage.site_mutants(build.sites, build.mutants)

    record = %{
      fingerprint: state.warm_fingerprint,
      tests: info.tests,
      keys: MapSet.new(build.mutants, & &1.key),
      boot_keys: Coverage.boot_keys(info.boot_sites, site_mutants)
    }

    path = Layout.coverage_warm_file(state.store)

    case Warm.write(path, record) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot write #{path}: #{inspect(reason)}", %{
           category: "filesystem",
           retry: false
         })}
    end
  end

  # `Index.current/4` reads, and parses, what it is given: each file once, not once for each
  # of its mutants or tests (HOL-587).
  defp current_hashes(build, info, request) do
    tests = info.tests |> Map.values() |> Enum.map(& &1.file) |> Enum.uniq()
    sources = build.mutants |> Enum.map(& &1.file) |> Enum.uniq()
    excluded = for {_id, %{file: file, excluded?: true}} <- info.tests, do: file

    request.root
    |> Index.current(test_paths(request.config), tests, sources)
    |> Map.merge(%{whole: whole(build, request), excluded: excluded})
  end

  # The rules that chose the mutants of a run that has those of every file that can be
  # mutated, so that a test it probes is known whole under them (HOL-461), else nil: also
  # when the build left one unproven, as any test may run its code unseen.
  defp whole(build, request) do
    if whole?(request) and unseen(build) == [], do: Config.mutant_rules(request.config)
  end

  # The inner lane leaves out the mutants of arid code.
  defp whole?(%{scope: %{kind: :full}, lane: lane}), do: lane != :inner
  defp whole?(_request), do: false

  # The functions the build left `unproven` mutants of, each with its file: no site of those
  # is in the build, so no probe sees which tests run them. One of the same function that is
  # proven does not show it, as a test may run its guard and not its body.
  defp unseen(build) do
    for %{mutant: mutant, status: :unproven} <- build.excluded,
        uniq: true,
        do: {mutant.file, mutant.module, mutant.function}
  end

  defp index_warnings(build, request) do
    case whole?(request) && unseen(build) do
      [_ | _] = unseen -> [index_warning(Enum.sort(unseen))]
      _none -> []
    end
  end

  defp index_warning(unseen) do
    named =
      unseen
      |> Enum.take(5)
      |> Enum.map_join(", ", fn {file, module, {name, arity}} ->
        "#{inspect(module)}.#{name}/#{arity} in #{file}"
      end)

    more = if length(unseen) > 5, do: " and #{length(unseen) - 5} more", else: ""

    %{
      code: :index_not_whole,
      message:
        "this --full run adds no whole test to the coverage index: the build left mutants " <>
          "of #{named}#{more} unproven, so no probe sees which tests run them. A " <>
          "changed test the index does not know whole is still followed by name, or " <>
          "refused under --require-index. Fix the cause (not_scored gives it; " <>
          "usually a macro to list in raw_calls) or ignore those mutants, then run " <>
          "--full again",
      file: nil,
      line: nil
    }
  end

  defp coverage(build, workers, info, current, index_file, request) do
    request.harness.coverage(build.mutants,
      workers: workers,
      info: info,
      sites: build.sites,
      current: current,
      index: Index.read(index_file),
      seed: request.seed
    )
  end

  defp baseline(build, coverage, workers, info, current, state) do
    request = state.request
    # juggernaut:ignore[call_removal] order only: `Schedule.plan/2` orders each job's tests itself
    runnable = info.tests |> Coverage.inventory() |> Map.values() |> Enum.concat() |> Enum.sort()

    opts = [
      selections: coverage.selections,
      tests: runnable,
      durations: %{},
      killers: killers(state.store),
      timeout: TestLanes.timeout(request.config, :unit),
      integration: TestLanes.integration(info.tests, request.config),
      integration_timeout: TestLanes.timeout(request.config, :integration),
      warm_safe: WarmSafe.settled(state.warm_safe, request.lane, build.mutants, current.functions)
    ]

    {reused, _jobs, reuse} =
      Reuse.lookup(
        state.reuse,
        Schedule.plan(build.mutants, opts).jobs,
        reuse_ctx(state, current, info.tests)
      )

    split = split_reused(reused, reuse, request)
    # The held kills are told with their fresh results, as each result is.
    reused_event(split.kept, reuse, request.on_event)

    kept = MapSet.new(split.kept, & &1.mutant_id)
    mutants = Enum.reject(build.mutants, &MapSet.member?(kept, &1.id))
    # A held kill's mutant is a miss whose job strikes its cached killer first, as a run
    # whose history named that killer would (`killers/1`).
    opts = Keyword.update!(opts, :killers, &Map.merge(&1, Verify.killers(split.held, mutants)))

    needed =
      needed_tests(
        Schedule.plan(baseline_mutants(build, mutants, reuse, request), opts),
        runnable
      )

    for warning <- shared_tmp_warnings(needed, info.tests, length(workers)),
        do: request.on_event.({:warning, warning})

    with {:ok, measured} <-
           request.harness
           |> run_baseline(workers, needed, seed: request.seed, inventory: info.tests)
           |> hinted(workers) do
      # juggernaut:ignore[map_keyword] opts always holds :durations, so put and replace are one
      opts = Keyword.put(opts, :durations, measured.durations)

      {:ok,
       mutants
       |> Schedule.plan(opts)
       |> Map.merge(%{
         runnable: runnable,
         inventory: info.tests,
         durations: measured.durations,
         coverage: coverage,
         schedule_opts: opts,
         reused: split.kept,
         verify:
           if(Verify.wanted?(request, reuse.mode), do: MapSet.new(split.held, & &1.mutant_id)),
         reuse: reuse,
         current: current
       })}
    end
  end

  # HOL-610: in the gate lane (the release lane reads no cache), the cached kills are held
  # (`Juggernaut.Engine.Verify`): each is measured again by its normal job; elsewhere every
  # reused result is kept.
  defp split_reused(reused, reuse, request) do
    if Verify.wanted?(request, reuse.mode),
      do: Verify.split(reused),
      else: %{kept: reused, held: []}
  end

  # HOL-610: a gate run's baseline is a --no-cache run's, the plan of every mutant, its
  # reused survivors' tests included: a failing test the cache cannot see (an environment,
  # a file on disk) stops it as it stops a run with no cache. Elsewhere the baseline runs
  # only the tests the jobs need.
  defp baseline_mutants(build, mutants, reuse, request) do
    if Verify.wanted?(request, reuse.mode), do: build.mutants, else: mutants
  end

  # A run that reads no cache tells no reuse.
  defp reused_event(reused, reuse, on_event) do
    if reuse.mode != :off do
      recorded_ms = reused |> Enum.map(& &1.duration_ms) |> Enum.sum()
      on_event.({:reuse, %{reused: length(reused), recorded_ms: recorded_ms}})
    end
  end

  defp needed_tests(%{boot: [_ | _]}, runnable), do: runnable

  defp needed_tests(%{jobs: jobs}, _runnable),
    do: jobs |> Enum.flat_map(& &1.tests) |> Enum.uniq()

  # HOL-177: the workers share one working directory, and so the `tmp/` ExUnit gives a
  # `@tag :tmp_dir` test: two workers running one at once break each other's files.
  defp shared_tmp_warnings(needed, inventory, workers) when workers > 1 do
    files =
      for id <- needed,
          %{tags: tags, file: file} <- [inventory[id]],
          :tmp_dir in tags,
          do: file

    for [_ | _] <- [files] do
      %{
        code: :tmp_dir,
        message:
          "#{View.count(length(files), "test the jobs run uses", "tests the jobs run use")} " <>
            "@tag :tmp_dir (in #{files |> Enum.uniq() |> Enum.join(", ")}), but the " <>
            "#{workers} workers share one working directory and so one tmp/: two " <>
            "workers running such a test at once break each other's files, which reads " <>
            "as false kills or a flaky baseline. Run with --workers 1, or give each " <>
            "partition its own directory (MIX_TEST_PARTITION; see \"Tests that write " <>
            "files\" in the configuration guide)",
        file: nil,
        line: nil
      }
    end
  end

  defp shared_tmp_warnings(_needed, _inventory, _workers), do: []

  # A flaky baseline with more than one worker may be tests sharing files (HOL-177).
  defp hinted({:error, %Error{message: "flaky baseline" <> _} = error}, [_, _ | _]),
    # juggernaut:ignore[map_keyword] a baseline error has no hint, so put and put_new are one
    do: {:error, %{error | details: Map.put(error.details, :hint, Error.shared_files_hint())}}

  defp hinted(result, _workers), do: result

  defp run_baseline(_harness, _workers, [], _opts), do: {:ok, %{durations: %{}}}
  defp run_baseline(harness, workers, tests, opts), do: harness.baseline(workers, tests, opts)

  defp no_coverage_results(plan) do
    for {mutant, reason} <- plan.no_coverage,
        do: %Result{mutant_id: mutant.id, status: :no_coverage, selection: :none, reason: reason}
  end

  @doc """
  The previous killer of each mutant key, from the latest scored run under `store`
  (`Runs.load_scored/1` skips a run that ended with exit 3; `%{}` when there is none).
  """
  @spec killers(Path.t()) :: %{String.t() => {module(), atom()}}
  def killers(store) do
    case Runs.load_scored(store) do
      {:ok, run} ->
        keys = Map.new(run.mutants, &{&1.id, &1.key})

        for {id, %Result{status: :killed, killed_by: %TestRef{module: m, name: n}}} <-
              run.results,
            Map.has_key?(keys, id),
            into: %{},
            do: {keys[id], {m, n}}

      {:error, _none} ->
        %{}
    end
  end

  @doc """
  The test paths of a config: `:project` is the Mix project's, as `Juggernaut.Config.test_paths/1`
  gives them.
  """
  @spec test_paths(Config.t()) :: [String.t()]
  defdelegate test_paths(config), to: Config

  # The main jobs (with the mutants of the cached kills a gate run measures again,
  # HOL-610), then the reconfirmation of core survivors. A core survivor is notified once,
  # with its final result, after the reconfirmation. Gives the plan the jobs ran from with
  # the main dispatch.
  defp run_jobs(plan, workers, state) do
    request = state.request
    hold? = Reconfirm.wanted?(request, nil)

    main =
      request.harness.run_jobs(
        plan.jobs,
        workers,
        runner_opts(state, plan, request.lane != :inner, hold?)
      )

    state = put_results(state, Map.values(main.results), false)
    held = for job <- plan.jobs, hold?, held?(main.results, job), do: job.mutant.id

    state =
      if Reconfirm.wanted?(request, main.stopped),
        do: put_results(state, reconfirm(plan, workers, main.results, state), false),
        else: state

    {put_results(state, Enum.map(held, &state.run.results[&1]), true), {plan, main}}
  end

  defp held?(results, job), do: Reconfirm.candidate?(results[job.mutant.id], job.mutant)

  defp runner_opts(state, plan, control?, hold?) do
    request = state.request

    [
      inventory: plan.inventory,
      seed: request.seed,
      control?: control?,
      footprint?: state.reuse.writable?,
      max_mutants: request.max_mutants,
      budget_ms: remaining_budget(state),
      fail_fast: fail_fast(state),
      sandbox_check: fn -> Watch.take(Sandbox.dir(request.root)) end,
      on_result: fn {result, job} ->
        unless hold? and Reconfirm.candidate?(result, job.mutant),
          do: notify_result(state, result, job.mutant)
      end
    ]
  end

  defp fail_fast(%{request: %{fail_fast: true}} = state),
    do: {state.mutants, state.run.results, state.request.config}

  defp fail_fast(_state), do: nil

  defp remaining_budget(%{request: %{budget_ms: nil}}), do: nil
  defp remaining_budget(state), do: max(state.request.budget_ms - (now() - state.t0), 0)

  defp reconfirm(plan, workers, results, state) do
    opts =
      state
      # juggernaut:ignore[boolean] holding only changes on_result, which the merge below replaces
      |> runner_opts(plan, true, false)
      |> Keyword.merge(
        max_mutants: nil,
        fail_fast: nil,
        footprint?: false,
        on_result: &Runner.ignore/1
      )

    state.request.harness.reconfirm(plan, workers, results, opts)
  end

  # The result cache is written in its own `:cache` phase before the verdict (the
  # `:report` phase), so its time is in the phases and in the recorded wall (E5-3: on
  # a large Phoenix app a 150 MB cache took 318 s after the run's files, in no phase);
  # the run files are written once the verdict is recorded.
  defp finish(outcome, state) do
    state = boot_lane(outcome, state)

    with {:ok, state} <- cache_phase(state, outcome) do
      {{summary, unscored}, state} = phase(state, :report, fn -> summarize(state) end)
      run = finished_run(state, outcome, summary, unscored)

      with :ok <- record(state, run) do
        state.request.on_event.({:run_finished, run})
        {:ok, run}
      end
    end
  end

  # Only a run that may write the cache has the phase. It holds the clean-tree check (git
  # status over the project, seconds on a large tree: E6-3 found it in no phase) and the
  # write, when the check passes.
  defp cache_phase(state, outcome) do
    case {cache_ctx(state, outcome), Map.get(outcome, :warm, false)} do
      # A warm run's workers may measure on state their boot left behind that no reload
      # sees (a module moved between files, a persisted attribute): it reads the cache and
      # never writes it, and says so in any lane (round 7d). A verdict comes from a cold
      # run.
      {_ctx, true} ->
        {:ok, %{state | cache_written: warm_unwritten(state)}}

      {nil, false} ->
        {:ok, %{state | cache_written: unwritten(state)}}

      {ctx, false} ->
        write = fn -> Reuse.record(state.reuse, state.run, outcome.plan.jobs, ctx) end
        cached(phase(state, :cache, write))
    end
  end

  defp cached({{:ok, written}, state}), do: {:ok, %{state | cache_written: written}}
  defp cached({{:error, _error} = error, _state}), do: error

  # A run that records nothing, such as a check, says nothing of the cache.
  defp warm_unwritten(%{request: %{record?: false}}), do: nil
  defp warm_unwritten(_state), do: @warm_unwritten

  # What a run that has no cache phase wrote: nothing, and why (none for a run that
  # records nothing, such as a check).
  defp unwritten(%{request: %{record?: false}}), do: nil
  defp unwritten(%{cache_written: %{} = written}), do: written
  defp unwritten(state), do: Reuse.skipped(state.reuse)

  # What the cache is written with, or nil when this run cannot write: it records
  # nothing, ran no plan, or the cache is not writable (not a lane that writes, or the
  # tree was not clean when the run started). Whether the tree is still clean is checked
  # in the phase (`Reuse.recordable?/2`).
  defp cache_ctx(%{request: %{record?: false}}, _outcome), do: nil
  defp cache_ctx(_state, %{plan: nil}), do: nil

  defp cache_ctx(state, %{main: main} = outcome) do
    request = state.request

    ctx = %{
      root: request.root,
      config: request.config,
      git: request.git,
      path_deps: request.path_deps,
      store: state.store,
      test_paths: test_paths(request.config),
      footprints: main.footprints,
      boot: Map.get(outcome, :boot, :incomplete),
      compile_inputs: fn -> compile_inputs(request, outcome.tests) end
    }

    if Reuse.writable?(state.reuse), do: ctx
  end

  # The compile-time inputs of the sandbox's files (Mix's graph, read in the sandbox) and
  # of the test files (traced by the workers as they loaded them), named from the root
  # (HOL-183). A pool whose workers traced nothing gives none.
  defp compile_inputs(_request, nil),
    do: {:error, "the workers did not trace their test files' compile-time dependencies"}

  defp compile_inputs(request, tests) do
    sandbox = Sandbox.dir(request.root)

    with {:ok, project} <-
           request.harness.compile_inputs(sandbox, request.root, deps_path: request.deps_path) do
      externals =
        Map.new(tests.externals, fn {file, paths} ->
          {file,
           paths
           |> Enum.map(&CompileInputs.relative(&1, sandbox, request.root))
           |> CompileInputs.listed()}
        end)

      {:ok, CompileInputs.merge(project, CompileInputs.new(tests.graph, externals))}
    end
  end

  @doc """
  The functions the workers ran as they started (`Juggernaut.Peer.Boot`), over the boot
  `infos` of every worker (`{index, info}`), which every cached result rests on: their
  union, or `:incomplete` when one of them could not count them, or there is none. A
  harness that does not count them gives none.
  """
  @spec boot_footprint([{pos_integer(), map()}]) ::
          [Juggernaut.Peer.Footprint.function_ref()] | :incomplete
  def boot_footprint(infos) do
    footprints = Enum.map(infos, fn {_index, info} -> Map.get(info, :boot_footprint, []) end)

    if footprints != [] and Enum.all?(footprints, &is_list/1),
      do: footprints |> Enum.concat() |> Enum.uniq(),
      else: :incomplete
  end

  # What the first worker traced while its test files loaded (`Juggernaut.Peer.Boot`):
  # every worker loads the same files.
  defp test_inputs(infos) do
    # juggernaut:ignore[collection, integer] any worker's will do: each loads the same test files
    {_index, info} = Enum.min_by(infos, &elem(&1, 0))
    Map.get(info, :compile)
  end

  # Every boot-set mutant is decided in the boot lane, run on as many fresh workers at once
  # as `BootLane.concurrency/2` allows; a warm-first kill only gives its job a strike.
  defp boot_lane(%{plan: %{boot: [_ | _]} = plan, main: main} = outcome, state) do
    strikes = strikes(plan, main.deferred)
    {state, lane} = phase_with_state(state, :boot_lane, &run_boot_lane(strikes, outcome, &1))
    %{state | run: %{state.run | boot_lane: boot_record(plan, main, strikes, lane, state)}}
  end

  defp boot_lane(_outcome, state), do: state

  # By mutant id, the tests of each warm-first job whose kill gives a strike
  # (`Runner.strikes?/1`).
  defp strikes(plan, deferred) do
    for job <- plan.jobs,
        job[:warm_first],
        result = deferred[job.mutant.id],
        Runner.strikes?(result),
        into: %{},
        do: {job.mutant.id, job.tests}
  end

  # What the run records of its boot set (`Run.boot_lane`): how many mutants it had, how
  # many a warm worker tried and killed (and the job time that took), how many the boot
  # lane ran, how many of those a strike killed, and at what concurrency and why.
  defp boot_record(plan, main, strikes, lane, state) do
    warm = for job <- plan.jobs, job[:warm_first], do: job.mutant.id
    tried = for id <- warm, result = main.deferred[id], do: result

    %{
      boot_set: length(plan.boot),
      warm_tried: Enum.count(tried, &(&1.status != :pending)),
      warm_killed: map_size(strikes),
      warm_ms: tried |> Enum.map(& &1.duration_ms) |> Enum.sum(),
      boot_lane: lane.jobs,
      strike_killed: Enum.count(strikes, &struck?(&1, state.run.results)),
      concurrency: lane.concurrency,
      reason: lane.reason,
      warm: warm_outcomes(plan, tried)
    }
  end

  # Each warm attempt that was killed or survived, with the hash of its function as the
  # run saw it: the evidence of `Juggernaut.WarmSafe.pairs/2`.
  defp warm_outcomes(plan, tried) do
    by_id = Map.new(plan.boot, &{&1.id, &1})

    for %Result{status: status, mutant_id: id} <- tried,
        status in [:killed, :survived],
        mutant = by_id[id],
        into: %{},
        do: {id, %{status: status, hash: function_hash(plan.current, mutant)}}
  end

  defp function_hash(current, mutant) do
    hashes = Map.fetch!(current.functions, mutant.file)
    Footprint.resolve(hashes, WarmSafe.function_key(mutant))
  end

  # A boot-lane kill by one of the tests of its strike.
  defp struck?({id, tests}, results) do
    case results[id] do
      %Result{status: :killed, killed_by: %TestRef{module: module, name: name}} ->
        {module, name} in tests

      _other ->
        false
    end
  end

  # Dispatch that stopped in the main jobs stops the boot lane too.
  defp run_boot_lane(_strikes, %{plan: plan, main: %{stopped: stopped}}, state)
       when is_binary(stopped) do
    lane = %{jobs: 0, concurrency: 0, reason: "not run: #{stopped}"}
    {put_results(state, boot_pending(plan.boot, lane.reason), false), lane}
  end

  defp run_boot_lane(strikes, %{plan: plan, main: main, live: live}, state) do
    request = state.request
    control? = request.lane != :inner
    jobs = boot_jobs(plan, main.deferred, strikes, request)
    {jobs, cut} = boot_share(jobs, request.max_mutants, main.results)
    pool = %{jobs: length(jobs), pool: state.run.workers, live: live}
    {concurrency, reason} = BootLane.concurrency(request.config, pool)
    lane = %{jobs: length(jobs), concurrency: concurrency, reason: reason}
    request.on_event.({:boot_lane, lane})
    opts = state |> runner_opts(plan, control?, false) |> Keyword.put(:max_mutants, nil)

    results =
      boot_results(request.harness, jobs, {concurrency, reason}, opts, request.config.spares)

    # juggernaut:ignore[operand_swap] the two lists hold different mutants, so their order is moot
    {put_results(state, results ++ cut, false), lane}
  end

  # With no room in the connection budget for a boot worker the lane does not run: its
  # mutants are pending, with the reason.
  defp boot_results(_harness, jobs, {0, reason}, _opts, _spares?),
    do: boot_pending(Enum.map(jobs, & &1.mutant), "not run: " <> reason)

  defp boot_results(harness, jobs, {concurrency, _reason}, opts, spares?)
       when jobs == [] or not spares? do
    slots = for slot <- 1..concurrency, do: {:boot, slot}
    Map.values(harness.run_jobs(jobs, slots, opts).results)
  end

  # With spares, each slot has a held worker that parks the next job's VM while the
  # current job runs (`BootLane.start_held/2`). A parked VM holds no connection, so the
  # lane's budget is the same.
  defp boot_results(harness, [job | _] = jobs, {concurrency, _reason} = lane, opts, true) do
    # Every job carries the same lane options; the held workers take theirs from the first.
    held = harness.start_held(Enum.to_list(1..concurrency), job.boot)

    try do
      jobs
      # juggernaut:ignore[map_keyword] a job's lane options never hold :held before this
      |> Enum.map(&%{&1 | boot: Keyword.put(&1.boot, :held, held)})
      |> then(&boot_results(harness, &1, lane, opts, false))
    after
      harness.stop_held(held)
    end
  end

  defp boot_pending(mutants, reason) do
    for mutant <- mutants,
        do: %Result{mutant_id: mutant.id, status: :pending, selection: :boot, reason: reason}
  end

  # The suite runs in its test lanes (its unit tests, then its integration tests), each
  # with its lane's timeouts, with the modules sorted (design notes §10.6).
  defp boot_jobs(plan, deferred, strikes, request) do
    lanes = Schedule.lanes(plan.runnable, plan.schedule_opts)

    lane = [
      tests: plan.runnable,
      integration: lanes.integration,
      files: Map.new(plan.inventory, fn {id, test} -> {id, test.file} end),
      worker: boot_worker_opts(request),
      slot_env: &Env.render(request.config.env, {:boot, &1}, request.env),
      seed: request.seed,
      timeout_ms: lanes.timeout_ms,
      deadline_ms: lanes.deadline_ms,
      integration_timeouts: lanes.integration_timeouts
    ]

    for mutant <- plan.boot do
      strike = Map.get(strikes, mutant.id, [])

      Map.merge(lanes, %{
        mutant: mutant,
        selection: :boot,
        reason: boot_reason(deferred[mutant.id]),
        tests: plan.runnable,
        strike: nil,
        cost_ms: 0,
        # juggernaut:ignore[map_keyword] the lane options never hold :strike before this
        boot: if(strike == [], do: lane, else: Keyword.put(lane, :strike, strike))
      })
    end
  end

  # A boot-lane mutant's reason says what its warm-first attempt found, when it had one.
  @doc false
  @spec boot_reason(Result.t() | nil) :: String.t()
  def boot_reason(nil), do: @boot_reason

  def boot_reason(%Result{} = warm),
    do:
      "#{@boot_reason}; on a warm worker #{View.count(length(warm.tests), "test", "tests")} " <>
        warm_outcome(warm)

  defp warm_outcome(%Result{status: :survived}), do: "ran without killing it"

  defp warm_outcome(%Result{status: :killed, kill_kind: :timeout}),
    do: "killed it only by a timeout"

  defp warm_outcome(%Result{status: :killed}),
    do:
      "killed it, so its tests ran first here (a warm kill is no verdict: the app booted " <>
        "with the mutant off)"

  defp warm_outcome(%Result{reason: reason}), do: "gave no verdict: #{reason}"

  @doc """
  The boot-lane jobs that `--max-mutants` (`max`, or `nil`) still allows after the main
  jobs' `results` (design notes §10.6: the boot lane gets what is left of N), and a
  pending result for each one it does not, naming the user's N.
  """
  @spec boot_share([map()], pos_integer() | nil, %{String.t() => Result.t()}) ::
          {[map()], [Result.t()]}
  def boot_share(jobs, nil, _results), do: {jobs, []}

  def boot_share(jobs, max, results) do
    ran = Enum.count(results, fn {_id, result} -> result.status != :pending end)
    {allowed, cut} = Enum.split(jobs, max(max - ran, 0))
    reason = "not run: --max-mutants #{max}"

    pending =
      for job <- cut,
          do: %Result{
            mutant_id: job.mutant.id,
            status: :pending,
            selection: job.selection,
            reason: reason
          }

    {allowed, pending}
  end

  defp boot_worker_opts(request) do
    [
      sandbox: Sandbox.dir(request.root),
      boot: boot_opts(request.config),
      env: Env.render(request.config.env, {:boot, 1}, request.env),
      schedulers: request.config.worker_schedulers
    ] ++ request.worker_opts
  end

  # The summary, and the core files planned whole that scored no mutant, which the run's
  # scope keeps so every document names them (`finished_run/4`).
  defp summarize(state) do
    unscored = unscored_core(state)
    Enum.each(unscored_warnings(unscored), &state.request.on_event.({:warning, &1}))

    summary =
      Verdict.summarize(state.mutants, state.run.results, state.request.config,
        lane: state.run.lane,
        wall_ms: now() - state.t0,
        fail_on_empty: state.request.fail_on_empty,
        unscored_core: unscored,
        base_is_head: state.base_is_head
      )

    {new_ignores, new_ignores_since} = state.new_ignores

    {%{
       summary
       | new_ignores: new_ignores,
         new_ignores_since: new_ignores_since,
         triage_claims: state.reuse.claims,
         weakening: state.reuse.weakening,
         # juggernaut:ignore[map_keyword] Verdict's reused has no :miss or :verify, so put and put_new are one
         reused:
           Map.merge(summary.reused, %{miss: state.reuse.miss, verify: verify_counts(state)}),
         cache_written: state.cache_written
     }, unscored}
  end

  # HOL-185: the core files planned whole that scored no core mutant (`Plan.unscored_core/3`).
  defp unscored_core(state) do
    scored =
      for %{core?: true} = mutant <- state.mutants,
          # A mutant with no result is pending, and so not scored.
          %Result{} = result <- [Map.get(state.run.results, mutant.id)],
          Result.scored?(result),
          into: MapSet.new(),
          do: mutant.file

    Plan.unscored_core(state.request.config, state.planned, scored)
  end

  defp unscored_warnings([]), do: []

  defp unscored_warnings(files),
    do: [
      %{code: :unscored_core, message: View.unscored_core_message(files), file: nil, line: nil}
    ]

  defp finished_run(state, outcome, summary, unscored) do
    %{
      state.run
      | scope: unscored_scope(state.run.scope, unscored),
        mutants: state.mutants,
        summary: summary,
        finished_at: DateTime.truncate(DateTime.utc_now(), :millisecond),
        phases: Enum.reverse(state.phases),
        recycles: Enum.map(outcome.recycles, &Map.take(&1, [:worker, :reason]))
    }
  end

  # Like `unmatched_core`, the key is there only when some core file scored nothing.
  defp unscored_scope(scope, []), do: scope
  # juggernaut:ignore[map_keyword] a planned scope has no unscored_core yet
  defp unscored_scope(scope, files), do: Map.put(scope, :unscored_core, files)

  defp record(%{request: %{record?: false}}, _run), do: :ok

  defp record(state, run) do
    with :ok <- Runs.write(state.store, run), do: History.append(state.store, run)
  end

  # A phase: `fun`'s result and the state with the phase recorded.
  defp phase(state, name, fun) do
    started_ms = now() - state.t0
    state.request.on_event.({:phase_started, name})
    {result, ms} = Telemetry.span_phase(state.run.id, name, fun)
    phase = %Phase{name: name, started_ms: started_ms, duration_ms: ms}
    state.request.on_event.({:phase_finished, phase})
    state = %{state | phases: [phase | state.phases]}
    # Kept for a run that a later error ends: it is recorded as far as it got.
    Process.put(@progress, state)
    {result, state}
  end

  # A phase whose function takes and returns the state: `{state, value}`.
  defp phase_with_state(state, name, fun) do
    {{inner, value}, outer} = phase(state, name, fn -> fun.(state) end)
    state = %{inner | phases: outer.phases}
    Process.put(@progress, state)
    {state, value}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc """
  Runs the mutants named by `ids` (short ids, hash parts or unique prefixes) of the
  latest scored run again, now. Required: `:root`, `:config`, `:ids`; optional as
  `run/1`. Returns the named mutants as they are now, in the order named, their results,
  and what was done with those of the boot set (`Run.boot_lane`, `nil` without one).
  """
  @spec check(request()) ::
          {:ok,
           %{
             mutants: [Juggernaut.Mutant.t()],
             results: %{String.t() => Result.t()},
             boot_lane: Run.boot_lane() | nil
           }}
          | {:error, Error.t()}
  def check(request) do
    with {:ok, request} <- Request.validate(request, :check), do: validated_check(request)
  end

  defp validated_check(request) do
    store = Store.root(request.root)

    with {:ok, previous} <- latest_run(store),
         {:ok, named} <- named(previous.mutants, request.ids) do
      # juggernaut:ignore[call_removal, collection_arity] Plan.resolve/3 dedups and sorts --files
      files = named |> Enum.map(& &1.file) |> Enum.uniq() |> Enum.sort()
      keys = MapSet.new(named, & &1.key)

      request =
        request
        # juggernaut:ignore[atom, call_removal] the run reads no :ids; dropping it keeps the request run/1's
        |> Map.delete(:ids)
        |> Map.merge(%{
          # juggernaut:ignore[atom] with reconfirm, cache and fail-fast set here, only :inner would change the run
          lane: :gate,
          # juggernaut:ignore[atom] a :files scope never reads its ref
          scope: %{kind: :files, ref: nil, files: files},
          record?: false,
          cache: false,
          reconfirm?: false,
          workers: min(request[:workers] || length(named), length(named)),
          inventory_filter: &keep_named(&1, keys, named)
        })

      with {:ok, run} <- validated_run(request) do
        by_key = Map.new(run.mutants, &{&1.key, &1})

        {:ok,
         %{
           mutants: Enum.map(named, &by_key[&1.key]),
           results: run.results,
           boot_lane: run.boot_lane
         }}
      end
    end
  end

  defp latest_run(store) do
    case Runs.load_scored(store) do
      {:ok, run} ->
        {:ok, run}

      {:error, _error} ->
        {:error,
         Error.usage("there is no recorded run to check mutants of; run mix juggernaut first")}
    end
  end

  @doc """
  The mutants `ids` name among `mutants`, in the order named (`Juggernaut.MutantId.find/2`),
  or the usage error for the first id that names none or more than one.
  """
  @spec named([Juggernaut.Mutant.t()], [String.t()]) ::
          {:ok, [Juggernaut.Mutant.t()]} | {:error, Error.t()}
  def named(mutants, ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case MutantId.find(mutants, id) do
        {:ok, mutant} -> {:cont, {:ok, acc ++ [mutant]}}
        {:error, reason} -> {:halt, {:error, id_error(id, reason)}}
      end
    end)
  end

  defp id_error(id, :unknown), do: Error.usage("unknown mutant id #{inspect(id)}", %{id: id})

  defp id_error(id, {:ambiguous, candidates}) do
    Error.usage(
      "ambiguous mutant id #{inspect(id)}: #{Enum.join(candidates, ", ")}",
      %{id: id, candidates: candidates}
    )
  end

  defp keep_named(inventory, keys, named) do
    found = Enum.filter(inventory.mutants, &MapSet.member?(keys, &1.key))
    found_keys = MapSet.new(found, & &1.key)

    case Enum.reject(named, &MapSet.member?(found_keys, &1.key)) do
      [] ->
        {:ok, %{inventory | mutants: found}}

      gone ->
        {:error,
         Error.usage(
           "#{Enum.map_join(gone, ", ", & &1.id)} no longer exist (their code changed); " <>
             "run mix juggernaut again"
         )}
    end
  end
end
