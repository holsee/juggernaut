defmodule Juggernaut.Peer.Runner do
  @moduledoc """
  Runs one job in a booted worker (design notes §10.5): the selected tests, with one
  switch on, through ExUnit again in the same VM.

  A job is a map:

    * `only_test_ids` - a `MapSet` of `{module, test_name}`. ExUnit silently runs nothing
      for a list (`docs/dependencies/exunit.md`), so anything else is refused;
    * `switch` - the switch on while the tests run (`0` for none, `-1` to probe);
    * `seed`, `timeout_ms` (per test), `max_failures` (a positive integer or
      `:infinity`);
    * `footprint` - `true` to measure which of the project's functions the tests ran
      (`Juggernaut.Peer.Footprint`), for the result cache;
    * `order` - the modules in the order to name them to ExUnit (`modules/2`); the
      selected modules it leaves out follow, sorted;
    * `left` - `true` to report, under `left`, what the job leaves that the restore could
      not put back (the same check as `residue`, after the job instead of before), so the
      host can recycle the worker before the next job rather than run that job again; the
      check costs a read of the project's servers and tables, so only the probe asks;
    * `load_pending` - `true` to load first the test files the boot left for later
      (`Juggernaut.Peer.Boot.load_pending/0`; a boot-lane job's runs after its first).

  `run_job/1`:

    0. with `load_pending`, loads the test files the boot left; a file that fails to load
       gives `status: :load_error` (with the `message`), and no test runs;
    1. checks the selection against the boot inventory (every id known);
    2. configures every ExUnit key the job relies on (settings persist between runs),
       with `Juggernaut.Peer.Formatter` as the only formatter, sets the switch, runs
       only the selected tests' modules, in the job's order (`modules/2`), and sets the
       switch back to 0. A probe job (switch `-1`) runs between
       `Juggernaut.Peer.Recorder.start_job/2` (this process as the job's root, the app's
       GenServers watched) and `finish_job/0`;
    3. checks that ExUnit ran exactly the tests selected (fewer only once
       `max_failures` stopped it);
    4. puts back the state the job changed (`Juggernaut.Peer.Snapshot.restore/1`);
    5. checks health against the boot fingerprint (`Juggernaut.Peer.Health.check/3`).

  The result has `status: :ok`, `:load_error` or `:harness_error` (with a `message`;
  never a verdict),
  the outcome of each test that ran, `unfinished` (the tests ExUnit started but never
  reported finished, in start order: an async module's test still running when
  `max_failures` stopped the run), the counts, what was restored, `residue` (what
  earlier jobs left that a restore cannot put back, found before this job ran:
  `Juggernaut.Peer.Snapshot.residue/1`), `lasting` (what changed under the lasting
  supervisors since boot, before this job ran: `Juggernaut.Peer.Health.lasting_residue/2`),
  `left` (the `residue` check again after the job, when it asked; else `[]`),
  the drift reasons,
  the job's clock in microseconds, memory and atom counts after the job, and `hits`: a
  probe job's `{site, label}` pairs (`Juggernaut.Peer.Recorder`), `[]` for any other, and
  `footprint`: the functions run (or `:incomplete`) when measured, else `nil`.
  Steps 4 and 5 run whatever steps 1 to 3 gave.

  This module runs inside workers and is never mutated.
  """

  alias Juggernaut.Peer.Boot
  alias Juggernaut.Peer.Footprint
  alias Juggernaut.Peer.Formatter
  alias Juggernaut.Peer.Health
  alias Juggernaut.Peer.Recorder
  alias Juggernaut.Peer.Snapshot
  alias Juggernaut.Peer.Switch
  alias Juggernaut.Peer.TestOutput

  @collect_ms 5_000

  # The named ETS table of what the running job has started and not finished.
  @running Juggernaut.Peer.Running

  @type job :: %{
          required(:only_test_ids) => MapSet.t({module(), atom()}),
          optional(:switch) => integer(),
          optional(:seed) => non_neg_integer(),
          optional(:timeout_ms) => pos_integer(),
          optional(:max_failures) => pos_integer() | :infinity,
          optional(:footprint) => boolean(),
          optional(:order) => [module()],
          optional(:load_pending) => boolean()
        }

  @defaults %{
    switch: 0,
    seed: 0,
    timeout_ms: 60_000,
    max_failures: 1,
    footprint: false,
    order: [],
    left: false,
    load_pending: false
  }

  @doc "Runs `job` (see the module doc)."
  @spec run_job(map()) :: map()
  def run_job(job) do
    started = System.monotonic_time(:microsecond)
    job = Map.merge(@defaults, job)
    # Before the state is read: the load takes the snapshot and fingerprint again.
    loaded = load(job.load_pending)
    state = Boot.state()
    # What earlier jobs left that the restore could not put back, before this job runs.
    residue = Snapshot.residue(state.snapshot)
    lasting = Map.get(state, :lasting, [])
    lasting_residue = Health.lasting_residue(Map.get(state, :lasting_counts, %{}), lasting)
    outcome = loaded_outcome(loaded, job, state)
    restored = Snapshot.restore(state.snapshot)
    drift = Health.check(state.fingerprint, state.apps, lasting: lasting)

    Map.merge(outcome, %{
      restored: restored,
      residue: residue,
      lasting: lasting_residue,
      left: left(job.left, state),
      drift: drift,
      us: System.monotonic_time(:microsecond) - started,
      memory: :erlang.memory(:total),
      atoms: :erlang.system_info(:atom_count)
    })
  end

  defp load(false), do: :ok

  defp load(true) do
    Boot.load_pending()
  rescue
    error -> {:error, Exception.format(:error, error, __STACKTRACE__)}
  catch
    kind, reason -> {:error, Exception.format(kind, reason, __STACKTRACE__)}
  end

  defp loaded_outcome(:ok, job, state), do: guarded(fn -> run_selected(job, state) end)

  defp loaded_outcome({:error, message}, _job, _state),
    do: %{harness(message) | status: :load_error}

  # What the job leaves that the restore could not put back, when the job asks (`left`).
  defp left(false, _state), do: []
  defp left(true, state), do: Snapshot.residue(state.snapshot)

  defp guarded(fun) do
    fun.()
  rescue
    error -> harness("the job raised: " <> Exception.format(:error, error, __STACKTRACE__))
  catch
    kind, reason -> harness("the job failed: " <> Exception.format(kind, reason, __STACKTRACE__))
  end

  defp run_selected(job, state) do
    with {:ok, ids} <- selection(job.only_test_ids, state.tests) do
      {{outcomes, unfinished, stopped?}, hits, footprint} = execute(ids, job, state.apps)

      with %{} = result <- counted(MapSet.size(ids), outcomes, stopped?),
           do: Map.merge(result, %{unfinished: unfinished, hits: hits, footprint: footprint})
    end
    |> case do
      {:error, message} -> harness(message)
      result -> result
    end
  end

  defp harness(message) do
    %{
      status: :harness_error,
      message: message,
      outcomes: [],
      unfinished: [],
      counts: nil,
      max_failures?: false,
      hits: [],
      footprint: nil
    }
  end

  @doc """
  `{:ok, ids}` when `ids` is a non-empty `MapSet` of tests in the inventory `tests`,
  else `{:error, message}`.
  """
  @spec selection(term(), map()) :: {:ok, MapSet.t()} | {:error, String.t()}
  def selection(%MapSet{} = ids, tests) do
    unknown = Enum.reject(ids, &Map.has_key?(tests, &1))

    cond do
      MapSet.size(ids) == 0 ->
        {:error, "the job selects no tests"}

      unknown != [] ->
        {:error, "the job selects unknown tests: #{inspect(Enum.take(unknown, 5))}"}

      true ->
        {:ok, ids}
    end
  end

  def selection(other, _tests) do
    {:error,
     "only_test_ids must be a MapSet of {module, test name} " <>
       "(ExUnit runs nothing for anything else), got: #{inspect(other, limit: 5)}"}
  end

  defp execute(ids, job, apps) do
    ref = make_ref()
    table = running_table()
    leader = Process.group_leader()
    {:ok, output} = TestOutput.start(leader)

    ExUnit.configure(
      only_test_ids: ids,
      max_failures: job.max_failures,
      seed: job.seed,
      timeout: job.timeout_ms,
      formatters: [Formatter],
      autorun: false,
      juggernaut_collector: self(),
      juggernaut_job: ref,
      juggernaut_running: table,
      juggernaut_output: output
    )

    modules = modules(ids, job.order)

    {{_summary, hits}, footprint} =
      try do
        # The tests ExUnit starts inherit the device, which keeps what each writes.
        Process.group_leader(self(), output)

        Footprint.measure(job.footprint, apps, fn ->
          switched(job.switch, apps, fn -> ExUnit.run(modules) end)
        end)
      after
        # Gone before the health check, which would take them for drift: the boot had none.
        Process.group_leader(self(), leader)
        TestOutput.stop(output)
        if table, do: :ets.delete(table)
      end

    {collect(ref, %{outcomes: [], started: [], stopped?: false}), hits, footprint}
  end

  # The job's table of what runs now (`Juggernaut.Peer.Formatter`), named so a second call
  # into the peer finds it while the job runs; deleted when the run ends. With another
  # job's table in this VM (only in Juggernaut's own tests) this job is not tracked.
  defp running_table do
    :ets.new(@running, [:named_table, :public, :set])
  rescue
    ArgumentError -> nil
  end

  @doc """
  The tests the job now running in this peer has started and not finished, and the
  modules likewise, each in the order they started (`Juggernaut.Peer.Formatter` keeps
  them in `table`). The worker asks for them when a job passes its deadline, before it
  stops the peer, so a timeout names the test that hung; a module with no test running is
  in its `setup_all` or `on_exit`. Nothing when no job runs.
  """
  @spec running(:ets.table()) :: %{running: [{module(), atom()}], running_modules: [module()]}
  def running(table \\ @running) do
    entries =
      try do
        :ets.tab2list(table)
      rescue
        ArgumentError -> []
      end

    sorted = entries |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))

    %{
      running: for({:test, id} <- sorted, do: id),
      running_modules: for({:module, m} <- sorted, do: m)
    }
  end

  @doc """
  The modules of the selected tests `ids`, the list `ExUnit.run/1` is given: those
  named in `order` first, in its order, then the others, sorted.

  ExUnit runs sync modules one at a time in exactly that order, and starts async ones in
  it, so the order must not depend on how many tests are selected: a `MapSet` of up to 32
  elements iterates in sorted order, a larger one in hash order. Given the same `order`,
  the modules of fewer of a run's tests (a kill's narrowed control,
  `Juggernaut.Runner.control_runs/1`) run in the order they ran in the whole run. The
  host gives the job's order (`Juggernaut.Runner.module_order/1`: the killer's and the
  hitting tests' modules first), so a kill comes after fewer modules (D2).
  """
  @spec modules(Enumerable.t({module(), atom()}), [module()]) :: [module()]
  def modules(ids, order \\ []) do
    selected = ids |> Enum.map(&elem(&1, 0)) |> MapSet.new()
    named = order |> Enum.uniq() |> Enum.filter(&MapSet.member?(selected, &1))
    rest = selected |> MapSet.difference(MapSet.new(named)) |> Enum.sort()
    named ++ rest
  end

  @doc """
  Runs `fun` with `switch` on and returns `{fun's result, hits}`. A probe switch runs it
  between `Juggernaut.Peer.Recorder.start_job/2` (the calling process as the job's
  root, `apps`' GenServers watched) and `finish_job/0`, whose hits are returned; any
  other switch gives `[]`. The switch is set back to 0, and a probe's debug functions
  removed, even when `fun` raises, throws or exits.
  """
  @spec switched(integer(), [atom()], (-> result)) :: {result, [{pos_integer(), term()}]}
        when result: term()
  def switched(switch, apps, fun) do
    probe? = switch == Switch.probe()
    if probe?, do: Recorder.start_job(self(), apps)
    Switch.set(switch)

    try do
      result = fun.()
      Switch.set(0)
      {result, if(probe?, do: Recorder.finish_job(), else: [])}
    after
      # Already done when `fun` returned (finishing again finds nothing); not when it raised.
      Switch.set(0)
      if probe?, do: Recorder.finish_job()
    end
  end

  defp collect(ref, acc) do
    receive do
      {:juggernaut_started, ^ref, id} ->
        collect(ref, %{acc | started: [id | acc.started]})

      {:juggernaut_test, ^ref, outcome} ->
        collect(ref, %{acc | outcomes: [outcome | acc.outcomes]})

      {:juggernaut_max_failures, ^ref} ->
        collect(ref, %{acc | stopped?: true})

      {:juggernaut_suite_finished, ^ref} ->
        collected(acc)
    after
      @collect_ms -> throw({:formatter, "the formatter did not report the end of the run"})
    end
  end

  defp collected(%{outcomes: outcomes, started: started, stopped?: stopped?}) do
    finished = MapSet.new(outcomes, & &1.id)
    unfinished = started |> Enum.reverse() |> Enum.reject(&MapSet.member?(finished, &1))
    {Enum.reverse(outcomes), unfinished, stopped?}
  end

  @doc """
  The job's result from what the formatter reported, or `{:error, message}` when ExUnit
  ran a different number of tests than `selected` (fewer is fine once `max_failures`
  stopped the run).
  """
  @spec counted(non_neg_integer(), [Formatter.outcome()], boolean()) ::
          map() | {:error, String.t()}
  def counted(selected, outcomes, stopped?) do
    counts = counts(selected, outcomes)
    reported = counts.run + counts.excluded + counts.skipped

    if reported == selected or (stopped? and reported < selected),
      do: %{
        status: :ok,
        message: nil,
        outcomes: outcomes,
        counts: counts,
        max_failures?: stopped?
      },
      else: {:error, "selected #{selected} tests, ExUnit reported #{reported}"}
  end

  defp counts(selected, outcomes) do
    by_state = Enum.frequencies_by(outcomes, & &1.state)
    failed = Map.get(by_state, :failed, 0) + Map.get(by_state, :invalid, 0)

    %{
      selected: selected,
      run: Map.get(by_state, :passed, 0) + failed,
      failed: failed,
      excluded: Map.get(by_state, :excluded, 0),
      skipped: Map.get(by_state, :skipped, 0)
    }
  end
end
