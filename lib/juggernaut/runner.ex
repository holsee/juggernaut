defmodule Juggernaut.Runner do
  @moduledoc """
  Runs scheduled jobs on the warm pool and turns each into a `Juggernaut.Result`
  (design notes §10.6-§10.8).

  `run/3` keeps one job per worker: jobs are taken in queue order
  (`Juggernaut.Runner.Schedule.queue/1`, longest first) and each goes to the first idle
  worker. Each job runs in a process of its own, so a job that crashes the controller's
  side is a `harness_error` for that mutant, never the end of the run. One job:

    1. its strike, when it has one (`Juggernaut.Runner.Schedule`), then, unless the
       strike killed, the rest of its tests, with the mutant on and `max_failures: 1`;
       the result is classified by `Juggernaut.Runner.Classify`;
    2. a harness error recycles the worker and runs the job again, at most twice more;
       still failing, the mutant is a `harness_error` (exit 3). A worker that dies by a
       signal with the mutant on (F6: the OOM killer, CI, `pkill`) runs the job once
       more on its fresh worker (a boot-lane job boots again); dying by a signal again,
       `Juggernaut.Runner.Classify.died_twice/2` decides (a crash kill or `unproven`).
       The result's `signals` lists those deaths;
    3. a survivor whose runs found state that earlier jobs left on the worker and the
       snapshot could not put back (the peer's `residue`: a protected ETS table's
       contents, a project server's state) recycles the worker and runs again; the fresh
       worker's verdict stands (a reconfirmation, already fresh, is never run again);
    4. a kill that rests only on a timeout (per test or past the deadline), in every
       lane, is settled by `Juggernaut.Runner.Retime` (HOL-473): code that sets itself up
       on first use makes a test's first run on a VM slower than any later one, and
       nothing says which tests have paid that cost on a worker. Its tests run with
       every mutant off on the same worker (as a control does; in the gate and release
       lanes this is its control), then the mutant runs again there with the normal
       limits, and that verdict stands, but a timeout again stands only on a test that
       passed with no mutant on that VM first; else the whole job runs with no mutant
       and the mutant once more, and a third such timeout is `unproven` (origin
       `timeout`). The first run with no mutant that times out is made once more (a
       set-up that outlasts the limit on a fresh VM is done by then); a second leaves the
       mutant `unproven`; one that fails otherwise is a control that failed (below).
       Where no VM stays warm (the job drifts after every run), a timeout as the first
       job on a fresh VM, on a test a run with no mutant passed as the first job on
       another, stands;
    5. with `control?` (gate and release lanes), any other kill is controlled: the job's
       runs (strike, then rest) run again with the same tests and seed, so in the same
       order, with every mutant off on the same worker, the last narrowed to the tests
       the kill's run reported (`control_runs/1`). It passes: `control: :passed`. It
       fails (or a timeout kill's run with no mutant fails otherwise): the worker is
       recycled and the control runs first on the fresh worker, before anything the
       mutant could write. Failing there by ExUnit's per-test timeout, it runs once more
       on that worker, now warm (a fresh worker's first run pays for its dependencies'
       modules loading and for any first-use set-up). Failing there: `harness_error`
       "test fails without the mutant", `control: :failed`. Passing: the worker is
       recycled again, the mutant runs on it and that verdict stands (`:recovered`),
       settled as in 4 when it rests only on a timeout.
    6. with `footprint?` (a run that writes the cache), a kill by ExUnit's per-test
       timeout that 4 let stand has its killing run made once more, mutant on, with
       twice the limits (HOL-188). Timing out again, its footprint is kept. Passing, or
       failing to run, the evidence disagrees with itself (a stall the mutant did not
       cause, or a mutant that only slows its tests): the mutant is `unproven`, its
       reason says why, and it is not cached. As with two deaths by a signal from
       outside, the run is incomplete when it would fail with it counted as survived.

  Any mutant of code that runs once per VM (a set-up the run with no mutant has already
  done there), not only a loop, whose first run timed out can be scored survived, and one
  whose tests time out twice with no mutant is `unproven` even if it loops: both err
  toward the safe side.

  Dispatch stops early on `--max-mutants` (only the first N jobs are taken), `--budget`
  (no job starts once the budget is spent) and `--fail-fast` (no job starts once
  `Juggernaut.Verdict.failed_already?/3` holds). Jobs not run are `pending`, with the
  reason; jobs already running finish.

  The worker is reached through `:run_job` and `:recycle` functions
  (`Juggernaut.Pool.Worker.run/3` and `recycle/2` by default), so the dispatch logic is
  tested without peers. A worker whose calls answer an error (it failed to boot again
  after a recycle) takes no more jobs; jobs left with no worker are `harness_error`.
  """

  alias Juggernaut.Failures
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Result
  alias Juggernaut.Runner.BootLane
  alias Juggernaut.Runner.Classify
  alias Juggernaut.Runner.Retime
  alias Juggernaut.Runner.Schedule
  alias Juggernaut.TestRef
  alias Juggernaut.Verdict

  @retries 2

  @type worker :: {pos_integer(), term()}
  @type outcome :: %{
          results: %{String.t() => Result.t()},
          deferred: %{String.t() => Result.t()},
          stopped: String.t() | nil,
          footprints: %{String.t() => [Juggernaut.Peer.Footprint.function_ref()]}
        }

  @options NimbleOptions.new!(
             inventory: [type: {:map, :any, :any}, required: true],
             seed: [type: :non_neg_integer, default: 0],
             control?: [type: :boolean, default: false],
             footprint?: [type: :boolean, default: false],
             max_mutants: [type: {:or, [:non_neg_integer, nil]}, default: nil],
             budget_ms: [type: {:or, [:non_neg_integer, nil]}, default: nil],
             fail_fast: [
               type: {:or, [{:tuple, [{:list, :any}, {:map, :any, :any}, :any]}, nil]},
               default: nil
             ],
             clock: [type: {:fun, 0}, default: &__MODULE__.monotonic_ms/0],
             on_result: [type: {:fun, 1}, default: &__MODULE__.ignore/1],
             run_job: [type: {:fun, 3}, default: &Worker.run/3],
             recycle: [type: {:fun, 2}, default: &Worker.recycle/2],
             boot_run: [type: {:fun, 2}, default: &BootLane.run/2],
             sandbox_check: [type: {:fun, 0}, default: &__MODULE__.intact/0]
           )

  @doc false
  @spec monotonic_ms() :: integer()
  def monotonic_ms, do: System.monotonic_time(:millisecond)

  @doc false
  @spec ignore(term()) :: :ok
  def ignore(_term), do: :ok

  @doc false
  @spec intact() :: :ok
  def intact, do: :ok

  @doc """
  Runs `jobs` (in dispatch order) on `workers`. Options:

    * `:inventory` (required) - `%{test_id => %{file:, line:}}`, for test references;
    * `:seed` (0), `:control?` (false);
    * `:footprint?` (false) - measure each job's footprint (`Juggernaut.Peer.Footprint`):
      the outcome's `footprints` then holds, by mutant id, the functions every run of the
      job executed with the mutant on, for the jobs whose runs were all measured;
    * `:max_mutants`, `:budget_ms` - limits on dispatch (none by default);
    * `:fail_fast` - `{mutants, known_results, config}`: stop once the gate has failed,
      counting the results of mutants that never get a job (`known_results`);
    * `:clock` - milliseconds now (`System.monotonic_time/1`);
    * `:on_result` - called with each `{result, job}` as it arrives;
    * `:run_job`, `:recycle`, `:boot_run` - the worker calls (see the module doc);
    * `:sandbox_check` - asked after each job whether the sandbox the workers boot from
      is whole (`Juggernaut.Sandbox.Watch.take/1`, which puts back what is gone; whole by
      default). A job after which files the workers boot from were gone is a
      `harness_error` naming them (category `sandbox`), and the run goes on. When they
      could not be put back, or the same files go again, the run stops there: what is
      left is not run, rather than each later boot failing.

  A job with a `:boot` key (`Juggernaut.Runner.BootLane.run/2` options) is a boot-lane
  job: it runs on a fresh worker of its own through `:boot_run`, given its worker's slot
  (the workers are then `{:boot, slot}`: one boot at a time per slot, so as many run at
  once as there are slots). With `control?`, a boot-lane kill is
  held until its slot's control has passed: the first boot-lane job's suite run once
  through `:boot_run` with switch 0 in that slot, started there when the slot's first
  kill arrives (never in a slot with none), while the other slots go on. Each slot has
  its own database, which outlives the run, so a slot's control settles only that slot's
  kills. Passing, the slot's held kills and every later one are `control: :passed`;
  failing, each of them is a `harness_error` with `control: :failed` (one that rests only on
  a timeout is `unproven` when the control timed out), while survivors
  stand. The lane's control makes the suite's lane runs (its unit tests, then its
  integration tests: `Juggernaut.Runner.BootLane.lane_runs?/2`), so it covers a kill in
  either. A struck kill (its runs began with its strike, not with the lane runs) is not
  held: its runs are
  made again with switch 0 on a fresh boot in the same slot (`:boot_run` given
  `:replay`), since the lane's control never makes them and a test that needs an earlier
  test's state could fail first thing on a fresh boot; that control settles it the same
  way. Without `control?` every other boot-lane kill is `:skipped`. A boot-lane kill that
  rests only on a timeout has its own control in every lane, and `Retime` judges it like
  with like (the mutant's boot and the control's are each the first job on a fresh VM): it
  stands when the control passed the tests it rests on, is `unproven` when the control
  timed out too, and fails as any control does otherwise. (A boot that itself hangs ran no
  tests: without `control?` it has no control, and stands.) One the slot's control covers
  is held for it as above.

  A job with `warm_first: true` is a boot-set mutant tried on a warm worker first,
  controlled as any job's. Its result never settles the mutant: on a warm worker the app
  booted with the mutant off, so what boot built comes from the original code, and a test
  that compares a direct call with that state can fail warm and pass in a real boot. The
  result goes to the outcome's `deferred`, is not passed to `:on_result`, and the boot
  lane decides the mutant; a warm kill (`strikes?/1`) only makes its tests the boot-lane
  job's strike.
  A job with `fresh?: true` (a reconfirmation) recycles its worker first. Unknown or
  mistyped options raise `NimbleOptions.ValidationError`.
  """
  @spec run([map()], [worker()], keyword()) :: outcome()
  def run(jobs, workers, opts) do
    opts = NimbleOptions.validate!(opts, @options)
    {queue, cut} = limit(jobs, opts[:max_mutants])

    state = %{
      queue: queue,
      idle: workers,
      running: %{},
      results: pending(cut, "not run: --max-mutants #{opts[:max_mutants]}"),
      deferred: %{},
      footprints: %{},
      stopped: nil,
      limited: if(cut != [], do: "--max-mutants #{opts[:max_mutants]}"),
      started: opts[:clock].(),
      control: if(opts[:control?], do: %{}, else: :skipped),
      control_job: Enum.find(queue, &Map.has_key?(&1, :boot)),
      held: %{},
      lost: nil,
      restored: MapSet.new()
    }

    state = loop(state, opts)

    %{
      results: state.results,
      deferred: state.deferred,
      stopped: state.stopped || state.limited,
      footprints: state.footprints
    }
  end

  # The boot lane's control (design notes §10.8), one per slot: the lane's suite once on a
  # fresh boot worker in that slot with every mutant off, with the same tests and seed as
  # each boot-lane job, so in the same order. The warm pool's baseline is sharded and
  # never shows the whole suite passing in one VM, nor a boot partition at all; and each
  # slot has a database of its own that outlives the run, so a control on one slot proves
  # nothing of another's (R5 review: a row left in slot 2's database made every slot-2
  # job kill, accepted on slot 1's control). A slot's first kill by a test of the suite
  # asks for its control (`:wanted`); the slot's worker came back idle with that kill, so
  # the control starts on it before any other job, and its verdict settles the slot's
  # kills held meanwhile.
  defp launch_controls(%{control: :skipped} = state, _opts), do: state

  defp launch_controls(state, opts) do
    Enum.reduce(state.control, state, fn
      {slot, :wanted}, acc -> launch_control(acc, slot, opts)
      _settled_or_pending, acc -> acc
    end)
  end

  defp launch_control(state, slot, opts) do
    case Enum.split_with(state.idle, &match?({_index, ^slot}, &1)) do
      {[worker], idle} ->
        parent = self()
        job = state.control_job

        {pid, ref} =
          spawn_monitor(fn ->
            send(parent, {:control_done, self(), boot_baseline(job, worker, opts)})
          end)

        running = Map.put(state.running, pid, {ref, {:control, slot}, worker})
        control = Map.put(state.control, slot, :pending)
        %{state | idle: idle, running: running, control: control}

      {[], _idle} ->
        state
    end
  end

  defp boot_baseline(job, {_index, slot}, opts) do
    boot = job.boot |> Keyword.delete(:strike) |> Keyword.put(:slot, slot)
    outcome = opts[:boot_run].(0, boot)

    case {baseline(outcome, opts), boot_clean(outcome).result} do
      {{:failed, reason}, :timed_out} -> {:timed_out, reason}
      {verdict, _result} -> verdict
    end
  end

  # A struck boot-lane kill (one whose runs were not the whole suite in one run: its
  # strike alone, or its strike then the rest) has runs the lane's control never makes,
  # so a test that passes only after state an earlier test left could fail first thing on
  # a fresh boot and kill there. Its own control makes those runs again with switch 0 on
  # a fresh boot, in the same slot: that boot-lane outcome (`baseline/2` makes it the
  # verdict); nil when the lane's control covers the kill (or nothing is controlled). As a
  # warm job's control, its last run is narrowed to the tests the kill's run reported
  # (`control_runs/1`). In the inner lane, which controls nothing, a kill that rests only
  # on a timeout has its own control too (HOL-473).
  defp struck_control(
         %{status: :killed} = verdict,
         {:ran, %{runs: runs} = result},
         boot_opts,
         opts
       ) do
    wanted? =
      if opts[:control?],
        do: not BootLane.lane_runs?(runs, boot_opts),
        else: timeout_kill?(verdict)

    if wanted? do
      {earlier, [last]} = Enum.split(runs, -1)
      replay = control_runs(Enum.map(earlier, &{&1, nil}) ++ [{last, result}])
      opts[:boot_run].(0, Keyword.put(boot_opts, :replay, replay))
    end
  end

  defp struck_control(_verdict, _outcome, _boot_opts, _opts), do: nil

  # A boot-lane kill's own control as its verdict. For a kill that rests only on a
  # timeout, `Retime.next/1` decides as for a warm job: the mutant's boot and the
  # control's are each the first job on a fresh VM, so like is compared with like. The
  # kill stands when the tests it rests on passed in the control; a control that timed
  # out leaves it `unproven`; one that failed otherwise fails as any control does.
  defp boot_control(verdict, {:ran, result}, control_outcome, opts) do
    case {timeout_kill?(verdict), boot_clean(control_outcome)} do
      {true, %{result: :timed_out}} ->
        {:unproven,
         "the timeout kill could not be checked: its tests timed out on a fresh boot with " <>
           "no mutant too"}

      {true, %{result: :passed} = clean} ->
        # The control's boot and the mutant's are each the first job on a fresh VM.
        tests = result |> Map.get(:runs, []) |> List.last([])
        mutant = %{vm: :mutant, cold: true, timed_out: timed_out_tests(verdict, tests, result)}

        case Retime.next([{:clean, clean}, {:mutant, mutant}]) do
          :stands ->
            :passed

          _rerun ->
            {:unproven,
             "the timeout kill could not be checked: the tests it rests on did not run in " <>
               "its control"}
        end

      _other ->
        baseline(control_outcome, opts)
    end
  end

  defp boot_clean({:ran, result}) do
    case Classify.job(result) do
      %{status: :survived} ->
        %{passed: [{:control, true, Enum.concat(Map.get(result, :runs, []))}], result: :passed}

      %{status: :killed, kill_kind: :timeout} ->
        %{passed: [], result: :timed_out}

      _failed ->
        %{passed: [], result: :failed}
    end
  end

  defp boot_clean(_outcome), do: %{passed: [], result: :failed}

  # The stage clocks of a boot that ran (`Juggernaut.Runner.BootLane`), as a list: none
  # for an outcome that did not boot or ran no control.
  defp boot_ms({:ran, %{boot_ms: clocks}}), do: [clocks]
  defp boot_ms(_outcome), do: []

  defp own_control(result, nil), do: result
  defp own_control(result, :passed), do: %{result | control: :passed}

  defp own_control(result, {:unproven, reason}),
    do: %{result | status: :unproven, origin: :timeout, reason: reason, control: nil}

  defp own_control(result, {:failed, reason}),
    do: control_failed_result(result, "the kill's own control failed: " <> reason)

  # A switch-0 boot-lane outcome as a control's verdict.
  defp baseline({:ran, result}, opts),
    do: baseline_verdict(Classify.job(result), opts[:inventory])

  defp baseline({:killed, _kind, message}, _opts),
    do: {:failed, "the app does not start without the mutant: " <> message}

  defp baseline({:error, error}, _opts), do: {:failed, error.message}

  defp baseline_verdict(%{status: :survived}, _inventory), do: :passed

  # The failure's first line goes in the reason, so a harness error says why the control
  # failed, not only which test (E9-1).
  defp baseline_verdict(%{killed_by: {_module, _name} = test, reason: reason}, inventory),
    do:
      {:failed,
       "test fails without the mutant: " <>
         failing_test(test, inventory) <> " (" <> first_line(reason) <> ")"}

  defp baseline_verdict(verdict, _inventory),
    do: {:failed, "the tests fail without the mutant: " <> verdict.reason}

  # A slot's control that timed out cannot say whether a kill that rests only on a timeout
  # came from the mutant, so it is never scored (HOL-473); it fails any other kill.
  defp lane_timed_out(%Result{kill_kind: :timeout} = result, reason),
    do:
      own_control(
        result,
        {:unproven,
         "the timeout kill could not be checked: the boot lane's control timed out with no " <>
           "mutant too: " <> reason}
      )

  defp lane_timed_out(result, reason), do: lane_control_failed(result, reason)

  defp lane_control_failed(result, reason),
    do: control_failed_result(result, "the boot lane's control failed: " <> reason)

  defp control_failed_result(result, reason),
    do: %{
      result
      | status: :harness_error,
        kill_kind: nil,
        killed_by: nil,
        control: :failed,
        reason: reason
    }

  # A slot's control verdict: `:passed`, `{:timed_out, reason}` or `{:failed, reason}`; the
  # slot's held kills follow it.
  defp control_done(state, slot, verdict, opts) do
    {held, rest} = Map.pop(state.held, slot, [])
    state = %{state | control: Map.put(state.control, slot, verdict), held: rest}

    held
    |> Enum.reverse()
    |> Enum.reduce(state, fn {job, result}, acc -> record_boot(acc, job, slot, result, opts) end)
  end

  defp limit(jobs, nil), do: {jobs, []}
  defp limit(jobs, n), do: Enum.split(jobs, n)

  defp pending(jobs, reason) do
    Map.new(jobs, fn job ->
      {job.mutant.id,
       %Result{
         mutant_id: job.mutant.id,
         status: :pending,
         selection: job.selection,
         reason: reason
       }}
    end)
  end

  defp loop(state, opts) do
    state = state |> launch_controls(opts) |> dispatch(opts)

    if state.running == %{} do
      finish(state)
    else
      state |> await(opts) |> loop(opts)
    end
  end

  # No kill is still held here: a boot slot always comes back idle (a boot-lane job
  # answers `worker_ok?` true, and a crashed job's worker is put back) with the kill that
  # wants its control, and `launch_controls/2` runs before `dispatch/2`, so a wanted
  # control has always started on its slot and has answered before `running` is empty.
  defp finish(%{queue: []} = state), do: state

  defp finish(%{lost: lost} = state) when is_binary(lost),
    do: %{state | queue: [], results: Map.merge(state.results, pending(state.queue, lost))}

  defp finish(%{idle: []} = state) do
    results =
      Map.new(state.queue, fn job ->
        {job.mutant.id,
         %Result{
           mutant_id: job.mutant.id,
           status: :harness_error,
           selection: job.selection,
           reason: "no worker left to run it"
         }}
      end)

    %{state | queue: [], results: Map.merge(state.results, results)}
  end

  defp finish(state) do
    reason = "not run: #{state.stopped}"
    %{state | queue: [], results: Map.merge(state.results, pending(state.queue, reason))}
  end

  defp dispatch(%{queue: [job | rest], idle: [worker | idle], stopped: nil} = state, opts) do
    case stop_reason(state, opts) do
      nil ->
        parent = self()

        {pid, ref} =
          spawn_monitor(fn -> send(parent, {:job_done, self(), execute(job, worker, opts)}) end)

        running = Map.put(state.running, pid, {ref, job, worker})
        dispatch(%{state | queue: rest, idle: idle, running: running}, opts)

      reason ->
        %{state | stopped: reason}
    end
  end

  defp dispatch(state, _opts), do: state

  defp stop_reason(state, opts) do
    cond do
      budget_spent?(state, opts) -> "the budget of #{opts[:budget_ms]} ms was spent"
      failed?(state, opts[:fail_fast]) -> "--fail-fast: the gate has failed"
      true -> nil
    end
  end

  defp budget_spent?(state, opts) do
    budget = opts[:budget_ms]
    budget != nil and opts[:clock].() - state.started >= budget
  end

  defp failed?(_state, nil), do: false

  defp failed?(state, {mutants, known, config}),
    do: Verdict.failed_already?(mutants, Map.merge(known, state.results), config)

  defp await(state, opts) do
    receive do
      {:control_done, pid, verdict} ->
        {{ref, {:control, slot}, worker}, running} = Map.pop!(state.running, pid)
        Process.demonitor(ref, [:flush])
        state = %{state | running: running, idle: state.idle ++ [worker]}
        control_done(state, slot, verdict, opts)

      {:job_done, pid, {result, worker_ok?, footprint}} ->
        {{ref, job, worker}, running} = Map.pop!(state.running, pid)
        Process.demonitor(ref, [:flush])
        state = put_footprint(%{state | running: running}, result, footprint)
        state |> record(job, worker, result, worker_ok?, opts) |> check_sandbox(job, opts)

      {:DOWN, _ref, :process, pid, reason} when is_map_key(state.running, pid) ->
        {{_ref, job, worker}, running} = Map.pop!(state.running, pid)
        crashed(%{state | running: running}, job, worker, inspect(reason, limit: 20), opts)
    end
  end

  defp crashed(state, {:control, slot}, worker, reason, opts) do
    state = %{state | idle: state.idle ++ [worker]}
    control_done(state, slot, {:failed, "its process crashed: " <> reason}, opts)
  end

  defp crashed(state, job, worker, reason, opts) do
    result = harness(job, worker, "the job's process crashed: " <> reason)
    record(state, job, worker, result, true, opts)
  end

  # A job after which the sandbox has lost files the workers boot from carries the loss, as
  # a harness error that names the files (HOL-157); the check has put them back, so the
  # run goes on (HOL-162). It stops, and no job starts after it, when they could not be put
  # back or the same files go again after being put back. Other files gone are put back
  # by the check and are no one's fault: tests may tidy their own files.
  defp check_sandbox(%{lost: nil} = state, job, opts) do
    case opts[:sandbox_check].() do
      {:lost, files, not_restored} -> sandbox_lost(state, job, files, not_restored, opts)
      _ok_or_restored -> state
    end
  end

  defp check_sandbox(state, _job, _opts), do: state

  defp sandbox_lost(state, job, files, not_restored, opts) do
    again = Enum.filter(files, &MapSet.member?(state.restored, &1))

    {outcome, stop?} =
      cond do
        not_restored != [] -> {"; they could not be put back: #{named(not_restored)}", true}
        again != [] -> {"; they were put back after an earlier job and went again", true}
        true -> {"; they were put back and the run went on", false}
      end

    result = %Result{
      mutant_id: job.mutant.id,
      status: :harness_error,
      selection: job.selection,
      reason:
        "the sandbox lost #{length(files)} files the workers boot from by the end of " <>
          "#{job.mutant.id}'s job (its mutant, or a job running beside it, removed them): " <>
          named(files) <> outcome
    }

    state = put_result(state, job, result, opts)

    if stop?,
      do: %{
        state
        | lost: "not run: the sandbox lost files after #{job.mutant.id}",
          stopped: state.stopped || "the sandbox lost files"
      },
      else: %{state | restored: MapSet.union(state.restored, MapSet.new(files))}
  end

  defp named(files) do
    shown = files |> Enum.take(5) |> Enum.join(", ")
    if length(files) > 5, do: "#{shown} and #{length(files) - 5} more", else: shown
  end

  defp put_footprint(state, _result, nil), do: state

  defp put_footprint(state, result, footprint),
    do: %{state | footprints: Map.put(state.footprints, result.mutant_id, footprint)}

  defp record(state, job, worker, result, worker_ok?, opts) do
    idle = if worker_ok?, do: state.idle ++ [worker], else: state.idle
    state = %{state | idle: idle}

    cond do
      Map.has_key?(job, :boot) -> record_boot(state, job, elem(worker, 1), result, opts)
      Map.get(job, :warm_first, false) -> defer(state, result)
      true -> put_result(state, job, result, opts)
    end
  end

  @doc """
  Whether a warm-first job's `result` gives its boot-lane job a strike (its tests run
  first there): a kill, controlled where the lane controls (a failed control is a
  `harness_error`), other than a timeout (a slow test is worth no head start).
  """
  @spec strikes?(Result.t()) :: boolean()
  def strikes?(%Result{status: :killed, kill_kind: kind}), do: kind != :timeout
  def strikes?(%Result{}), do: false

  defp defer(state, result),
    do: %{state | deferred: Map.put(state.deferred, result.mutant_id, result)}

  defp put_result(state, job, result, opts) do
    opts[:on_result].({result, job})
    %{state | results: Map.put(state.results, result.mutant_id, result)}
  end

  # A boot-lane result from `slot`. A kill with no control of its own (`struck_control/4`)
  # stands only once its slot's control has passed: it is held until then, and the slot's
  # first one asks for the control. Anything else is recorded as it is: a survivor ran the
  # whole suite with the mutant on and nothing failed, and a struck kill's own control
  # (on its own slot) has settled it.
  defp record_boot(state, job, slot, %Result{status: :killed, control: nil} = result, opts) do
    case slot_control(state, slot) do
      :passed -> put_result(state, job, %{result | control: :passed}, opts)
      :skipped -> put_result(state, job, %{result | control: :skipped}, opts)
      {:failed, reason} -> put_result(state, job, lane_control_failed(result, reason), opts)
      {:timed_out, reason} -> put_result(state, job, lane_timed_out(result, reason), opts)
      :idle -> hold(state, slot, job, result, :wanted)
      wanted_or_pending -> hold(state, slot, job, result, wanted_or_pending)
    end
  end

  defp record_boot(state, job, _slot, result, opts), do: put_result(state, job, result, opts)

  defp slot_control(%{control: :skipped}, _slot), do: :skipped
  defp slot_control(%{control: controls}, slot), do: Map.get(controls, slot, :idle)

  defp hold(state, slot, job, result, control),
    do: %{
      state
      | held: Map.update(state.held, slot, [{job, result}], &[{job, result} | &1]),
        control: Map.put(state.control, slot, control)
    }

  @doc false
  # One job on one worker: `{result, whether the worker can take another job, the
  # functions its runs with the mutant on executed (nil when not all were measured)}`.
  @spec execute(map(), worker(), keyword()) :: {Result.t(), boolean(), list() | nil}
  def execute(%{boot: boot_opts} = job, {_index, slot} = worker, opts) do
    started = opts[:clock].()
    # juggernaut:ignore[map_keyword] a job's boot options never hold :slot; the runner sets it
    boot_opts = Keyword.put(boot_opts, :slot, slot)
    {outcomes, verdict} = boot_attempts(job.mutant.switch, boot_opts, opts)
    outcome = List.last(outcomes)

    # The boot lane merges its runs' outcomes into one result, which lists the tests of
    # each run it made (`:runs`): the last is the one that settled it.
    runs =
      case outcome do
        {:ran, result} -> [{last_boot_run(result, boot_opts), result}]
        _not_run -> []
      end

    control_outcome = struck_control(verdict, outcome, boot_opts, opts)
    control = control_outcome && boot_control(verdict, outcome, control_outcome, opts)
    result = build(job, worker, verdict, runs, nil, opts[:clock].() - started, opts)
    boots = Enum.flat_map(outcomes ++ [control_outcome], &boot_ms/1)
    {own_control(%{result | boots: boots}, control), true, nil}
  end

  def execute(job, {_index, pid} = worker, opts) do
    started = opts[:clock].()
    fresh? = Map.get(job, :fresh?, false)
    if fresh?, do: recycle!(pid, "a fresh worker to reconfirm", opts)
    {verdict, runs} = run_mutant(job, pid, opts, job.strike)
    {verdict, runs} = cold_survivor(verdict, runs, job, pid, fresh?, opts)
    {verdict, runs, control} = control(verdict, runs, job, pid, opts)

    {verdict, footprint} =
      confirmed(footprint(runs, opts[:footprint?]), verdict, runs, job, pid, opts)

    result = build(job, worker, verdict, runs, control, opts[:clock].() - started, opts)
    {result, true, footprint}
  catch
    {:worker, message} -> {harness(job, worker, message), false, nil}
  end

  # A boot-lane job's outcomes and verdict. A boot whose worker died by a signal with the
  # mutant on (while it started, or ran the suite) boots the mutant once more, on a fresh
  # worker as every boot-lane job's is (F6); dying by a signal again,
  # `Classify.died_twice/2` decides.
  defp boot_attempts(switch, boot_opts, opts) do
    first = opts[:boot_run].(switch, boot_opts)

    case boot_signal(first) do
      nil ->
        {[first], Classify.boot(first)}

      died ->
        again = opts[:boot_run].(switch, boot_opts)

        case boot_signal(again) do
          nil -> {[first, again], %{Classify.boot(again) | signals: [died]}}
          second -> {[first, again], Classify.died_twice(died, second)}
        end
    end
  end

  defp boot_signal({:died, signal, _message}), do: signal
  defp boot_signal({:ran, result}), do: signal(result)
  defp boot_signal(_outcome), do: nil

  defp last_boot_run(%{runs: [_ | _] = runs}, _boot_opts), do: List.last(runs)
  defp last_boot_run(_result, boot_opts), do: Keyword.fetch!(boot_opts, :tests)

  # The union of the measured runs' footprints; nil when one was not measured, or was
  # incomplete (a timeout, a dead worker, a module loaded again).
  defp footprint(_runs, false), do: nil

  defp footprint(runs, true) do
    footprints = Enum.map(runs, fn {_tests, result} -> Map.get(result, :footprint) end)

    if Enum.all?(footprints, &is_list/1),
      do: footprints |> Enum.concat() |> Enum.uniq(),
      else: nil
  end

  # `{verdict, footprint}` of a run that may be cached (HOL-188): a stall the mutant did
  # not cause (a loaded host, a GC pause) can pass ExUnit's per-test timeout once, so a
  # kill by it has its killing run made again, mutant on, with twice the limits. Timing
  # out again, the kill stands with its footprint. Otherwise the evidence disagrees with
  # itself, so the mutant is unproven (review C-2, as two deaths by a signal from outside
  # are), its reason says why (C-8), and it is not cached. A run past its deadline has no
  # footprint, so it is never cached anyway.
  defp confirmed(nil, verdict, _runs, _job, _pid, _opts), do: {verdict, nil}

  defp confirmed(
         footprint,
         %{status: :killed, kill_kind: :timeout} = verdict,
         runs,
         job,
         pid,
         opts
       ) do
    {tests, _result} = List.last(runs)
    {timeout_ms, deadline_ms} = limits(job, tests)
    request = request(job, tests, job.mutant.switch, 2 * timeout_ms, opts)
    test = test_ref(verdict.killed_by, opts[:inventory], nil, nil).id

    again =
      case opts[:run_job].(pid, %{request | footprint: false}, 2 * deadline_ms) do
        {:ok, result} -> Classify.job(result)
        {:error, error} -> %{reason: "the confirmation's worker failed: " <> error.message}
      end

    case again do
      # Killed another way, the kill stands; only a timeout again is cached as one.
      %{status: :killed, kill_kind: kind} ->
        {verdict, if(kind == :timeout, do: footprint)}

      %{status: :survived} ->
        unproven(
          verdict,
          "the timeout kill did not repeat: #{test} timed out, then passed with twice " <>
            "the limits, so a stall the mutant did not cause may have killed it"
        )

      %{reason: reason} ->
        unproven(
          verdict,
          "the timeout kill could not be confirmed: #{test} timed out, then " <> reason
        )
    end
  end

  defp confirmed(footprint, verdict, _runs, _job, _pid, _opts), do: {verdict, footprint}

  # An unconfirmed timeout kill: its origin is `:timeout`, which the gate reads to judge it
  # by the rule `incomplete` (`Juggernaut.Verdict`, review-0.6.0-c R2-3), and it keeps its
  # kind and the test that timed out, so the reader can find it.
  defp unproven(verdict, reason),
    do: {%{verdict | status: :unproven, reason: reason, origin: :timeout}, nil}

  # A survivor on a worker that entered its runs holding state earlier jobs left (the
  # peer's `residue`: a memo, a server's state) may have been spared by that state: it
  # runs again on a fresh worker, whose verdict stands.
  defp cold_survivor(%{status: :survived} = verdict, runs, job, pid, false, opts) do
    case residue(runs) do
      [] ->
        {verdict, runs}

      reasons ->
        recycle!(pid, "a survivor on a worker holding earlier jobs' state: " <> hd(reasons), opts)
        {again, again_runs} = run_mutant(job, pid, opts, job.strike)
        {died_before(again, verdict), again_runs}
    end
  end

  defp cold_survivor(verdict, runs, _job, _pid, _fresh?, _opts), do: {verdict, runs}

  # A verdict from running the mutant again keeps the deaths by signal of the runs it
  # replaces: they happened in this job.
  defp died_before(again, earlier), do: %{again | signals: earlier.signals ++ again.signals}

  # State under a lasting supervisor (`lasting`) may spare a mutant as a memo can; the
  # probe ignores it, a survivor does not.
  defp residue(runs) do
    Enum.flat_map(runs, fn {_tests, result} ->
      Map.get(result, :residue, []) ++ Map.get(result, :lasting, [])
    end)
  end

  # The mutant's runs (`attempt/6`): its verdict and the runs that settled it.
  defp run_mutant(job, pid, opts, strike) do
    {:ok, verdict, runs} = attempt(job, pid, opts, strike, @retries)
    {verdict, runs}
  end

  # A kill that rests only on a timeout (HOL-473) is settled by `Retime.next/1` from what
  # its job has seen: runs of its tests with no mutant (the first is its control) and runs
  # of the mutant again, on the same worker, until a timeout rests on tests that passed
  # with no mutant on that VM first (the kill stands), the mutant gives another verdict
  # (it stands), or nothing can show it (`unproven`). A run with no mutant that fails
  # otherwise is a control that failed (`recovered/6`).
  defp retimed(seen, verdict, runs, control, job, pid, opts) do
    case Retime.next(seen) do
      :stands ->
        {verdict, runs, if(verdict.status == :killed, do: control)}

      :unproven ->
        {timeout_unproven(verdict, seen, opts[:inventory]), runs, control}

      :failed ->
        recovered(verdict, runs, job, pid, opts, seen)

      :mutant ->
        {again, again_runs} = run_mutant(job, pid, opts, job.strike)
        again = died_before(again, verdict)
        seen = seen ++ [seen_mutant(again, again_runs)]
        retimed(seen, again, again_runs, control, job, pid, opts)

      {:clean, scope} ->
        {clean, _failure} = clean(clean_runs(scope, runs, job), job, pid, opts)
        control = if clean.result == :passed, do: control || :passed, else: control
        retimed(seen ++ [{:clean, clean}], verdict, runs, control, job, pid, opts)
    end
  end

  defp timeout_kill?(verdict), do: match?(%{status: :killed, kill_kind: :timeout}, verdict)

  # What a run of the mutant shows `Retime`: its VM, whether it was the first job there,
  # and the tests a timeout kill rests on (the test that timed out; past the deadline,
  # what was still running, or every test of the run when the worker could not say).
  defp seen_mutant(verdict, runs) do
    {tests, result} = List.last(runs)

    {:mutant,
     %{
       vm: Map.get(result, :vm),
       cold: Map.get(result, :cold, false),
       timed_out: if(timeout_kill?(verdict), do: timed_out_tests(verdict, tests, result))
     }}
  end

  defp timed_out_tests(%{killed_by: {_module, _name} = test}, _tests, _result), do: [test]

  defp timed_out_tests(_verdict, tests, result) do
    case Map.get(result, :running, []) do
      [] -> tests
      running -> running
    end
  end

  # The runs with no mutant `Retime` asks for: the kill's runs replayed as a control
  # replays them, or the job's runs in full.
  defp clean_runs(:kill, runs, _job), do: control_runs(runs)

  defp clean_runs(:job, _runs, job),
    do: Schedule.stages(job.tests, integration(job), job.strike)

  defp timeout_unproven(verdict, seen, inventory) do
    reason =
      case List.last(seen) do
        {:clean, _clean} ->
          "the timeout kill could not be checked: the job's tests timed out twice with no " <>
            "mutant, so no worker where they pass in time could be had"

        {:mutant, %{timed_out: tests}} ->
          "the timeout kill rests on " <>
            Enum.map_join(tests, ", ", &failing_test(&1, inventory)) <>
            ", which never passed with no mutant on the worker it timed out on, in " <>
            "three runs of the mutant"
      end

    %{verdict | status: :unproven, reason: reason, origin: :timeout}
  end

  # The mutant's run: the strike first, then the rest; retried on a harness error. A run
  # whose worker died by a signal (F6) is made once more: the worker recycled itself
  # after the death (`Juggernaut.Pool.Worker.recycle_reason/1`), so it is a fresh one.
  # Dying by a signal again, `Classify.died_twice/2` decides; else that run's verdict
  # stands. The verdict carries the signals (`:signals`).
  defp attempt(job, pid, opts, strike, retries, signals \\ []) do
    runs = mutant_runs(job, pid, opts, strike)
    last = runs |> List.last() |> elem(1)
    verdict = %{Classify.job(last) | signals: signals}

    case {signal(last), signals} do
      {nil, _signals} ->
        retry_harness(verdict, runs, job, pid, opts, strike, retries)

      {first, []} ->
        attempt(job, pid, opts, strike, retries, [first])

      {second, [first]} ->
        {:ok, Classify.died_twice(first, second), runs}
    end
  end

  defp retry_harness(%{status: :harness_error} = verdict, _runs, job, pid, opts, strike, n)
       when n > 0 do
    recycle!(pid, "harness error: #{verdict.reason}", opts)
    attempt(job, pid, opts, strike, n - 1, verdict.signals)
  end

  defp retry_harness(verdict, runs, _job, _pid, _opts, _strike, _retries),
    do: {:ok, verdict, runs}

  # The signal a run's worker died by (`Juggernaut.Pool.Signal`), or nil.
  defp signal(%{status: :down, signal: signal}), do: signal
  defp signal(_result), do: nil

  # The job's runs (`Schedule.stages/3`): the unit lane's (its strike, then the rest), then
  # the integration lane's, each made only when the one before passed.
  defp mutant_runs(job, pid, opts, strike) do
    case Schedule.stages(job.tests, integration(job), strike) do
      [] -> [run_tests(job, pid, job.tests, job.mutant.switch, opts)]
      stages -> staged_runs(stages, job, pid, opts)
    end
  end

  defp staged_runs(stages, job, pid, opts) do
    Enum.reduce_while(stages, [], fn tests, runs ->
      run = run_tests(job, pid, tests, job.mutant.switch, opts)
      next = if Classify.job(elem(run, 1)).status == :survived, do: :cont, else: :halt
      {next, runs ++ [run]}
    end)
  end

  defp integration(job), do: Map.get(job, :integration, [])

  # Every run of a job, its control's included, names the modules in the order of the
  # job's tests (`module_order/1`), so a control replays the kill's modules in its order.
  defp run_tests(job, pid, tests, switch, opts) do
    {timeout_ms, deadline_ms} = limits(job, tests)

    case opts[:run_job].(pid, request(job, tests, switch, timeout_ms, opts), deadline_ms) do
      {:ok, result} -> {tests, result}
      {:error, error} -> throw({:worker, "the worker failed: " <> error.message})
    end
  end

  defp request(job, tests, switch, timeout_ms, opts),
    do: %{
      only_test_ids: MapSet.new(tests),
      order: module_order(job.tests),
      switch: switch,
      seed: opts[:seed],
      timeout_ms: timeout_ms,
      max_failures: 1,
      footprint: opts[:footprint?] and switch != 0
    }

  @doc """
  The per-test timeout and the deadline (ms) of a run of `tests` in `job` (E3): its
  integration lane's (`integration_timeouts`) when every test of the run is one of the
  job's integration tests, else the job's own (its unit lane's).
  """
  @spec limits(map(), [{module(), atom()}]) :: {pos_integer(), pos_integer()}
  def limits(job, tests) do
    case Map.get(job, :integration_timeouts) do
      {_timeout_ms, _deadline_ms} = lane ->
        if Schedule.integration_run?(tests, integration(job)),
          do: lane,
          else: {job.timeout_ms, job.deadline_ms}

      nil ->
        {job.timeout_ms, job.deadline_ms}
    end
  end

  @doc """
  The modules of a job's `tests` in the order the tests are scheduled (each module where
  its first test is): the order a worker names them to ExUnit in
  (`Juggernaut.Peer.Runner.modules/2`). With the killer and the tests that hit the site
  first (`Juggernaut.Runner.Schedule.order/4`), their modules start first.
  """
  @spec module_order([{module(), atom()}]) :: [module()]
  def module_order(tests), do: tests |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

  defp recycle!(pid, reason, opts) do
    case opts[:recycle].(pid, reason) do
      :ok -> :ok
      {:error, error} -> throw({:worker, "the worker failed: " <> error.message})
    end
  end

  # A kill that rests only on a timeout is settled by `retimed/7` in every lane: its first
  # run with no mutant is its control. Any other kill is controlled in the gate and
  # release lanes (`control?`). A verification of a cached kill (`:verify`, HOL-610) that
  # times out stands as a timeout kill, which verifies nothing: the mutant is measured
  # fresh, and no run after the cut-off one decides it (review round 2, E1/E2).
  defp control(
         %{status: :killed, kill_kind: :timeout} = verdict,
         runs,
         %{selection: :verify},
         _pid,
         _opts
       ),
       do: {verdict, runs, nil}

  defp control(%{status: :killed, kill_kind: :timeout} = verdict, runs, job, pid, opts),
    do: retimed([seen_mutant(verdict, runs)], verdict, runs, nil, job, pid, opts)

  defp control(%{status: :killed} = verdict, runs, job, pid, opts) do
    if opts[:control?],
      do: controlled(verdict, runs, job, pid, opts),
      else: {verdict, runs, :skipped}
  end

  defp control(verdict, runs, _job, _pid, _opts), do: {verdict, runs, nil}

  defp controlled(verdict, runs, job, pid, opts) do
    case control_run(runs, job, pid, opts) do
      :passed -> {verdict, runs, :passed}
      {:failed, _test, _result} -> recovered(verdict, runs, job, pid, opts, [])
    end
  end

  # A control that fails on the worker the mutant just ran on may only see what the
  # mutant left there (a wrong value in a memo), so it runs again first thing on a fresh
  # worker. Failing there, the test fails without the mutant (exit 3). Passing, the
  # mutant runs once more on a fresh worker of its own (a kill on a worker that held
  # earlier jobs' state may come from that state), and that verdict stands, settled by
  # `retimed/7` with what the job had `seen` when it rests only on a timeout.
  defp recovered(verdict, runs, job, pid, opts, seen) do
    recycle!(pid, "the control failed: the job's tests fail without the mutant", opts)

    case runs |> control_run(job, pid, opts) |> warm_again(runs, job, pid, opts) do
      :passed ->
        recycle!(
          pid,
          "the control passed on a fresh worker: the mutant runs there again",
          opts
        )

        {again, again_runs} = run_mutant(job, pid, opts, nil)
        again = died_before(again, verdict)

        if timeout_kill?(again) and job.selection != :verify do
          seen = seen ++ [seen_mutant(again, again_runs)]
          retimed(seen, again, again_runs, :recovered, job, pid, opts)
        else
          {again, again_runs, :recovered}
        end

      {:failed, test, result} ->
        {control_failed(verdict, test, result, opts[:inventory]), runs, :failed}
    end
  end

  # A fresh worker's first run pays for its dependencies' modules loading and for any
  # first-use set-up (the project's own modules are loaded at boot), so a test timed by
  # warm runs can pass its per-test timeout there once (HOL-272). A control that fails
  # there by that timeout runs once more on the same worker, now warm; only a second
  # failure fails the control. A failure of any other kind stands.
  defp warm_again({:failed, _test, result} = failed, runs, job, pid, opts) do
    if timed_out?(result), do: control_run(runs, job, pid, opts), else: failed
  end

  defp warm_again(passed, _runs, _job, _pid, _opts), do: passed

  defp timed_out?(%{status: :ok} = result), do: Classify.job(result).kill_kind == :timeout
  defp timed_out?(_result), do: false

  defp past_or_timed_out?(%{status: :timeout}), do: true
  defp past_or_timed_out?(result), do: timed_out?(result)

  # The control's failure, recorded with the result: why the run failed without the
  # mutant (its failing tests and their failures, what it ran past its deadline, how its
  # worker died), so a control failure says why, not only that it failed (HOL-159).
  defp control_failed(verdict, test, result, inventory) do
    why = control_failure(result, inventory)
    reason = "test fails without the mutant: " <> failing_test(test, inventory)

    Map.merge(verdict, %{
      status: :harness_error,
      kill_kind: nil,
      reason: if(why["message"] == "", do: reason, else: reason <> "; " <> why["message"]),
      control_failure: why
    })
  end

  defp control_failure(%{status: :ok, outcomes: outcomes}, inventory) do
    failed = Enum.filter(outcomes, &(&1.state in [:failed, :invalid]))
    named = Failures.details(failed, &failing_test(&1, inventory))

    why(
      "ok",
      failed |> Failures.first() |> String.replace_prefix("; ", ""),
      named.tests,
      named.failures,
      []
    )
  end

  defp control_failure(%{status: :timeout} = result, inventory) do
    running = Enum.map(Map.get(result, :running, []), &failing_test(&1, inventory))

    message =
      if running == [],
        do: "the control passed its deadline",
        else: "the control passed its deadline while running " <> Enum.join(running, ", ")

    why("timeout", message, [], [], running)
  end

  # A worker killed by a signal (the OOM killer, CI, pkill) is named, so its category
  # says a retry can help (`Juggernaut.Error.reason_category/1`).
  defp control_failure(%{status: :down} = result, _inventory),
    do:
      why(
        "down",
        "the control's worker died" <> by_signal(result) <> ": #{result.reason}",
        [],
        [],
        []
      )

  defp control_failure(result, _inventory),
    do: why(to_string(result.status), Map.get(result, :message) || "", [], [], [])

  defp by_signal(result) do
    case signal(result) do
      nil -> ""
      signal -> " by " <> signal
    end
  end

  defp why(status, message, tests, failures, running) do
    %{
      "status" => status,
      "message" => message,
      "tests" => tests,
      "failures" =>
        Enum.map(failures, &Map.new(&1, fn {key, value} -> {to_string(key), value} end)),
      "running" => running
    }
  end

  defp first_line(message),
    do: message |> to_string() |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 300)

  defp failing_test(nil, _inventory), do: "the job's tests"
  defp failing_test(test, inventory), do: test_ref(test, inventory, nil, nil).id

  # The control replays the job's runs (the strike, then the rest when it ran) with the
  # same tests and seed, so the same order, and every mutant off: a kill that an earlier
  # test of the run caused (state it leaked) fails here too and is never scored. The last
  # run is narrowed to the tests the kill reported (`control_runs/1`). `:passed`, or
  # `{:failed, the first failing test or nil, the run's result}`.
  defp control_run(runs, job, pid, opts) do
    case clean(control_runs(runs), job, pid, opts) do
      {_clean, nil} -> :passed
      {_clean, {test, result}} -> {:failed, test, result}
    end
  end

  # Runs of `test_lists` with every mutant off, each made only when the one before passed:
  # `{%{passed:, result:}, failure}` as `Retime` reads them (each run that passed, with
  # its VM, whether it was the first job there and its tests; whether all passed, one
  # timed out, per test or past its deadline, or one failed otherwise), and `failure`,
  # `{the first failing test or nil, the run's result}` of the run that did not pass.
  defp clean(test_lists, job, pid, opts) do
    Enum.reduce_while(test_lists, {%{passed: [], result: :passed}, nil}, fn tests, {clean, nil} ->
      {_tests, result} = run_tests(job, pid, tests, 0, opts)

      case clean_result(result) do
        :passed ->
          run = {Map.get(result, :vm), Map.get(result, :cold, false), tests}
          {:cont, {%{clean | passed: clean.passed ++ [run]}, nil}}

        how ->
          {:halt, {%{clean | result: how}, {failed_test(result), result}}}
      end
    end)
  end

  defp clean_result(%{status: :ok, counts: %{failed: 0}}), do: :passed

  defp clean_result(result),
    do: if(past_or_timed_out?(result), do: :timed_out, else: :failed)

  @doc """
  The test lists a kill's control runs, in order, from the kill's runs (`{tests, result}`,
  `result` `nil` when not known): every run in full but the last, which is narrowed to
  the tests its result shows ran: those it reported finished (`outcomes`) and those
  ExUnit started but never reported (`unfinished`: an async module's test still running
  when `max_failures` stopped the run), when it reported any.

  The kill's run stopped at its first failure (`max_failures: 1`), so the tests ExUnit
  never started never ran with the mutant on, and replaying them made a `suite` kill's
  control cost a whole suite run (E5-1). A started test that was not reported did run
  with the mutant on and could have leaked the state that killed, so it is replayed.
  The order is unchanged: ExUnit shuffles a module's whole test list with the seed and
  only then drops the tests not selected, and a worker names the modules to ExUnit in
  the job's order (`module_order/1`, `Juggernaut.Peer.Runner.modules/2`) whatever the
  subset, so sync modules run in the same relative order (`docs/dependencies/exunit.md`,
  "Selecting tests"). A kill with no outcomes (a passed deadline, a dead worker) replays
  its runs in full.
  """
  @spec control_runs([{[test], map() | nil}]) :: [[test]] when test: {module(), atom()}
  def control_runs(runs) do
    {earlier, [{last, result}]} = Enum.split(runs, -1)
    Enum.map(earlier, &elem(&1, 0)) ++ [reported(last, result)]
  end

  defp reported(tests, %{outcomes: [_ | _] = outcomes} = result) do
    ids = MapSet.new(Enum.map(outcomes, & &1.id) ++ Map.get(result, :unfinished, []))

    case Enum.filter(tests, &MapSet.member?(ids, &1)) do
      [] -> tests
      ran -> ran
    end
  end

  defp reported(tests, _result), do: tests

  defp failed_test(%{status: :ok} = result), do: Classify.job(result).killed_by
  defp failed_test(_result), do: nil

  defp build(job, {index, _pid}, verdict, runs, control, duration_ms, opts) do
    %Result{
      mutant_id: job.mutant.id,
      status: verdict.status,
      kill_kind: verdict.kill_kind,
      test_lane: test_lane(verdict, runs, job),
      selection: job.selection,
      tests: Enum.flat_map(runs, &test_refs(&1, opts[:inventory])),
      killed_by: verdict.killed_by && test_ref(verdict.killed_by, opts[:inventory], nil, nil),
      duration_ms: duration_ms,
      worker: index,
      control: control,
      reason: reason(verdict, job),
      control_failure: Map.get(verdict, :control_failure),
      signals: verdict.signals,
      origin: verdict.origin
    }
  end

  @doc """
  The test lane of a kill (`Juggernaut.TestLanes`): `:integration` when the run that
  killed (the last of a job's runs, which stop at the first that does not pass) was its
  integration lane's, so every unit test of the job had passed first; else `:unit`.
  `nil` for anything but a kill, and for a kill no test made (`:boot`: the app did not
  start). `runs` are `{tests, result}`, as the runner makes them.
  """
  @spec test_lane(map(), [{list(), term()}], map()) :: :unit | :integration | nil
  def test_lane(%{status: :killed, kill_kind: kind}, [_ | _] = runs, job) when kind != :boot do
    {tests, _result} = List.last(runs)
    if Schedule.integration_run?(tests, integration(job)), do: :integration, else: :unit
  end

  def test_lane(_verdict, _runs, _job), do: nil

  defp reason(%{status: :survived}, job), do: job.reason
  defp reason(verdict, _job), do: verdict.reason

  defp harness(job, {index, _pid}, message) do
    %Result{
      mutant_id: job.mutant.id,
      status: :harness_error,
      selection: job.selection,
      worker: index,
      reason: message
    }
  end

  defp test_refs({_tests, %{outcomes: [_ | _] = outcomes}}, inventory) do
    for outcome <- outcomes,
        do: test_ref(outcome.id, inventory, div(outcome.time_us, 1000), outcome_state(outcome))
  end

  defp test_refs({tests, _result}, inventory),
    do: Enum.map(tests, &test_ref(&1, inventory, nil, nil))

  defp outcome_state(%{state: :invalid}), do: :failed
  defp outcome_state(%{state: state}), do: state

  @doc "A test reference for `{module, name}` from the boot inventory."
  @spec test_ref({module(), atom()}, map(), non_neg_integer() | nil, TestRef.outcome() | nil) ::
          TestRef.t()
  def test_ref({module, name} = id, inventory, duration_ms, outcome) do
    %{file: file, line: line} = Map.get(inventory, id, %{file: "unknown", line: 1})

    %TestRef{
      id: "#{file}:#{line}",
      module: module,
      name: name,
      file: file,
      line: line,
      duration_ms: duration_ms,
      outcome: outcome
    }
  end
end
