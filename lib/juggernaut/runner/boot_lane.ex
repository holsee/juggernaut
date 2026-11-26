defmodule Juggernaut.Runner.BootLane do
  @moduledoc """
  The boot lane (`DESIGN.md` §10.8): a mutant whose site runs while the app starts or the
  tests load is tested on a fresh worker booted with that mutant already on, since no
  job on a warm worker runs that code again.

  `run/2` starts a `Juggernaut.Pool.Worker` (index `:boot`) whose boot sets the switch
  before `app.start`, after marking a progress file (`Juggernaut.Peer.Boot.mark_switched/1`).
  How a failed boot counts (`boot_failure/2`):

    * it fails in the `start` or `tests` stage (the switch is on: the app does not
      start, or the test helpers or files do not load): a kill of kind `:boot`;
    * the peer is lost once the progress file is marked (the switch is on): it died
      (`System.halt/1`, a VM abort, exit 137) - a kill of kind `:crash` - or hung past
      the boot timeout - a kill of kind `:timeout` (`DESIGN.md` §10.7);
    * anything else fails before the switch is on (the `project` or `setup` stage, or a
      peer lost before the mark): nothing to do with the mutant, an infrastructure error.

  Otherwise the whole suite runs with the mutant on and `max_failures: 1` (its `:strike`
  first, when it has one: `strike_then_rest/4`), and the job's result, with the test
  lists of the runs it made, in order, under `:runs`, is returned for the runner to
  classify. With `:replay` (such a list of runs) those runs are made instead, in the same
  order, until one does not pass (`replay/3`): with switch 0, a struck kill's control.
  The worker is stopped and the progress file removed either way.
  """

  alias Juggernaut.Config
  alias Juggernaut.Error
  alias Juggernaut.Pool.Env
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Runner.Classify

  @mutant_stages [:start, :tests]

  @type outcome ::
          {:killed, :boot | :crash | :timeout, String.t()}
          | {:ran, map()}
          | {:error, Error.t()}

  @doc """
  Runs the mutant `switch` in the boot lane. Options:

    * `:tests` (required) - the runnable tests of the suite (`[{module, name}]`);
    * `:worker` (required) - `Juggernaut.Pool.Worker` options other than `:index`
      (`:sandbox`, `:env`, `:boot`, ...);
    * `:strike` (`[]`) - tests of `:tests` to run first, the rest only when they all pass
      (`strike_then_rest/4`);
    * `:replay` - the `:runs` of an earlier outcome, made again in the same order in place
      of the suite (`replay/3`; `:strike` is then ignored);
    * `:seed` (0), `:timeout_ms` (per test, 60 000), `:deadline_ms` (each run's, default
      the per-test timeout for each test of the suite);
    * `:slot` (1) and `:slot_env` - the runner's slot this boot takes, and a function of
      the slot giving the worker's `:env` (`Juggernaut.Pool.Env.render/3` with
      `{:boot, slot}`), so boots running at once in different slots each have their own
      test partition and database;
    * `:held` - `%{slot => pid}` from `start_held/2`: the slot's held worker boots the
      mutant from its parked spare (`Juggernaut.Pool.Worker.reboot/2`) in place of a new
      worker, and its peer is stopped after the job (`retire/1`). A slot with none gets a
      new worker, as with no `:held`.
  """
  @spec run(non_neg_integer(), keyword()) :: outcome()
  def run(switch, opts) do
    progress = progress_path()

    case Map.fetch(Keyword.get(opts, :held, %{}), Keyword.get(opts, :slot, 1)) do
      {:ok, held} -> held_run(held, switch, opts, progress)
      :error -> fresh_run(switch, opts, progress)
    end
  end

  defp held_run(worker, switch, opts, progress) do
    worker
    |> Worker.reboot(%{switch: switch, progress: progress})
    |> outcome(worker, switch, opts, progress)
  after
    Worker.retire(worker)
    File.rm(progress)
  end

  defp fresh_run(switch, opts, progress) do
    worker_opts = opts |> Keyword.fetch!(:worker) |> slot_env(opts)

    boot =
      worker_opts
      |> Keyword.get(:boot, %{})
      |> Map.merge(%{switch: switch, progress: progress})

    {:ok, worker} = Worker.start_link(Keyword.merge(worker_opts, index: :boot, boot: boot))

    try do
      worker |> Worker.ready() |> outcome(worker, switch, opts, progress)
    after
      # Unlinked first: the caller must not take the shutdown exit, the peer must.
      Process.unlink(worker)
      GenServer.stop(worker, :shutdown)
      File.rm(progress)
    end
  end

  @doc """
  Starts a held worker (`Juggernaut.Pool.Worker` with `hold: true` and `spare: :always`)
  for each of `slots`, linked to the caller, from the lane options `opts` (`:worker` and
  `:slot_env`, as `run/2` takes them): `%{slot => pid}`, for `run/2`'s `:held`. Each parks
  a spare at once, which holds no database connection, so every job of the slot finds a
  VM started and the project loaded. Stop them with `stop_held/1`.
  """
  @spec start_held([pos_integer()], keyword()) :: %{pos_integer() => pid()}
  def start_held(slots, opts) do
    Map.new(slots, fn slot ->
      worker_opts = opts |> Keyword.fetch!(:worker) |> slot_env(Keyword.put(opts, :slot, slot))

      {:ok, pid} =
        Worker.start_link(Keyword.merge(worker_opts, index: :boot, hold: true, spare: :always))

      {slot, pid}
    end)
  end

  @doc "Stops the held workers of `start_held/2`. `:ok`."
  @spec stop_held(%{pos_integer() => pid()}) :: :ok
  def stop_held(held) do
    Enum.each(held, fn {_slot, pid} ->
      # Unlinked first: the caller must not take the shutdown exit.
      Process.unlink(pid)
      GenServer.stop(pid, :shutdown)
    end)
  end

  defp slot_env(worker_opts, opts) do
    case Keyword.fetch(opts, :slot_env) do
      {:ok, env_for} -> Keyword.put(worker_opts, :env, env_for.(Keyword.get(opts, :slot, 1)))
      :error -> worker_opts
    end
  end

  defp progress_path do
    Path.join(System.tmp_dir!(), "juggernaut-boot-#{System.unique_integer([:positive])}")
  end

  defp outcome({:error, error}, _worker, _switch, _opts, progress),
    do: boot_failure(error, File.exists?(progress))

  defp outcome({:ok, _info}, worker, switch, opts, _progress) do
    tests = Keyword.fetch!(opts, :tests)
    timeout_ms = Keyword.get(opts, :timeout_ms, 60_000)

    job = %{
      switch: switch,
      seed: Keyword.get(opts, :seed, 0),
      timeout_ms: timeout_ms,
      max_failures: 1
    }

    deadline = Keyword.get(opts, :deadline_ms, timeout_ms * max(length(tests), 1))
    run = &Worker.run(worker, &1, deadline)

    case Keyword.fetch(opts, :replay) do
      {:ok, runs} -> replay(run, job, runs)
      :error -> strike_then_rest(run, job, tests, Keyword.get(opts, :strike, []))
    end
  end

  @doc """
  The boot-lane job's runs with the mutant on, through `run` (given `job` with its
  `only_test_ids` set; `Juggernaut.Pool.Worker.run/3` on the boot worker), as an
  `t:outcome/0`.

  With no `strike`, or one that is the whole suite, one run of `tests`. Otherwise the
  strike's tests (those of `tests`) run first: when that run kills, or gives no verdict,
  it is the outcome; when it passes, the rest of `tests` run, and their result, with the
  strike's outcomes and counts in front, is the outcome. So a survivor has run the whole
  suite with the mutant on, as with no strike. A result carries the test lists of the
  runs made, in order, under `:runs` (`[tests]`, `[strike]` or `[strike, rest]`).
  """
  @spec strike_then_rest(
          (map() -> {:ok, map()} | {:error, Error.t()}),
          map(),
          [{module(), atom()}],
          [{module(), atom()}]
        ) :: outcome()
  def strike_then_rest(run, job, tests, strike) do
    struck = MapSet.new(strike)

    case Enum.split_with(tests, &MapSet.member?(struck, &1)) do
      {[_ | _] = first, [_ | _] = rest} -> struck_run(run, job, first, rest)
      _whole_suite -> ran(run.(only(job, tests)), [tests])
    end
  end

  defp struck_run(run, job, strike, rest) do
    with {:ok, first} <- run.(only(job, strike)) do
      if Classify.job(first).status == :survived,
        do: then_rest(first, run.(only(job, rest)), [strike, rest]),
        else: ran({:ok, first}, [strike])
    end
  end

  defp then_rest(first, {:ok, %{status: :ok} = rest}, runs) do
    counts = Map.merge(first.counts, rest.counts, fn _key, a, b -> a + b end)
    ran({:ok, %{rest | outcomes: first.outcomes ++ rest.outcomes, counts: counts}}, runs)
  end

  defp then_rest(_first, other, runs), do: ran(other, runs)

  @doc """
  Makes `runs` (test lists, as an outcome's `:runs` gives them) again through `run`, in
  order, with `job`'s switch and seed, stopping at the first that does not pass: that
  run's result is the outcome, or the last run's when all pass. With switch 0 on a fresh
  boot it is a struck kill's control (`DESIGN.md` §10.8): the kill's tests in the kill's
  runs with its seed, so in the same order, with every mutant off.
  """
  @spec replay((map() -> {:ok, map()} | {:error, Error.t()}), map(), [[{module(), atom()}]]) ::
          outcome()
  def replay(run, job, [tests | more]) do
    case run.(only(job, tests)) do
      {:ok, result} when more != [] ->
        if Classify.job(result).status == :survived,
          do: replay(run, job, more),
          else: ran({:ok, result}, [tests])

      last ->
        ran(last, [tests])
    end
  end

  defp only(job, tests), do: Map.put(job, :only_test_ids, MapSet.new(tests))

  defp ran({:ok, result}, runs), do: {:ran, Map.put(result, :runs, runs)}
  defp ran({:error, error}, _runs), do: {:error, error}

  @doc """
  How many boot-lane workers run at once, and why, as `{n, reason}` (`DESIGN.md` §10.8).

  `lane` gives the boot-lane `jobs`, the run's `pool` size (its `workers` within the
  connection budget, `Juggernaut.Pool.Env.size/2`) and the pool workers still `live`
  while the lane runs (none in a run of its own, whose pool has stopped; the server's,
  which stay up). Every peer holds the same connections (`Env.per_worker/1`), whatever
  its kind, so:

    * with a `connections` budget, the lane gets what the live workers leave of it (the
      server's pool keeps one peer's room for it: `Juggernaut.Engine.pool_options/2`);
      it never goes over the budget, so when the live workers leave no room (a budget
      that fits one peer, which the server's pool holds) it gets 0 and the reason says
      what budget would give it one;
    * with no budget and no live worker, as many as the pool had: the pool's boot has
      already held that many peers' connections at once;
    * with no budget and live workers, one at a time: nothing says the database takes
      more (set `connections: [budget: N]` to allow more).

  Never more than the pool size or the jobs, never fewer than one but for a budget with
  no room left.
  """
  @spec concurrency(Config.t(), %{
          jobs: non_neg_integer(),
          pool: pos_integer(),
          live: non_neg_integer()
        }) :: {non_neg_integer(), String.t()}
  def concurrency(%Config{} = config, %{jobs: jobs, pool: pool, live: live}) do
    per_worker = Env.per_worker(config)
    {room, why} = room(Keyword.get(config.connections, :budget, :none), per_worker, pool, live)
    n = Enum.min([room, pool, max(jobs, 1)])

    {n, "#{n} at once (#{plural(jobs, "mutant")}, a pool of #{pool}): #{why}"}
  end

  defp room(:none, _per_worker, pool, 0),
    do:
      {pool,
       "no connection budget is set, so as many as the pool's workers, whose connections " <>
         "the pool's boot held at once"}

  defp room(:none, _per_worker, _pool, live),
    do:
      {1,
       "#{plural(live, "pool worker")} stay up and no connection budget is set, so one " <>
         "at a time (set connections: [budget: N] to run more)"}

  defp room(budget, per_worker, _pool, live) do
    fits = max(div(budget, per_worker) - live, 0)

    {fits,
     "a budget of #{budget} connections at #{per_worker} per worker" <>
       if(live > 0, do: ", less #{plural(live, "live pool worker")}", else: "") <>
       no_room(per_worker, live, fits)}
  end

  # The lane never goes over the budget: with no room left it does not run, and the
  # reason says what budget would give it one boot worker.
  defp no_room(_per_worker, _live, fits) when fits >= 1, do: ""

  defp no_room(per_worker, live, _fits),
    do:
      " leaves no room for a boot worker, so the boot lane does not run (a budget of " <>
        "#{per_worker * (live + 1)} gives it one: #{live + 1} peers at #{per_worker})"

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"

  @doc """
  How the boot-lane worker's boot `error` counts (see the module doc), given whether the
  switch was on (`switched?`: the progress file was marked) when the peer was lost.
  """
  @spec boot_failure(Error.t(), boolean()) :: outcome()
  def boot_failure(%Error{details: %{stage: stage}} = error, _switched?)
      when stage in @mutant_stages,
      do: {:killed, :boot, error.message}

  def boot_failure(%Error{details: %{stage: :peer, lost: :down}} = error, true),
    do: {:killed, :crash, error.message}

  def boot_failure(%Error{details: %{stage: :peer, lost: :timeout}} = error, true),
    do: {:killed, :timeout, error.message}

  def boot_failure(error, _switched?), do: {:error, error}
end
