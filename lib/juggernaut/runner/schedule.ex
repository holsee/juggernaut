defmodule Juggernaut.Runner.Schedule do
  @moduledoc """
  Turns each mutant's selection into a job and orders the jobs (design notes §10.6,
  §10.7). Pure: the durations come from the baseline, the previous killers from the
  last run.

  A job's tests are ordered with the previous killer first, then the tests the probe saw
  hit the site (`hits` of a `:suite` or `:file` selection; every test of a `:tests` one),
  then the rest, each group by ascending recorded duration (the cheapest first). ExUnit
  decides the order of tests inside a module (shuffled by the seed); a worker names the
  modules to it in the order of the job's tests (`Juggernaut.Peer.Runner.modules/2`), so
  the modules of the killer and of the hits start first. The order is made firmer by a
  *strike*: a first run of the strike tests alone, and the rest only when the strike
  does not kill.

    * a previous killer among the job's tests is the strike;
    * otherwise, a selection of the tests that hit the site (`:tests`) with at least
      three tests strikes with the cheapest of them, since most mutants of code that many
      tests reach die to any of them;
    * otherwise, a `:suite` or `:file` selection whose hits are some but not all of its
      tests strikes with the hits: a site that runs outside any test (a cast, a
      `setup_all`) is still most often killed by the tests that call it (D2);
    * otherwise there is no strike: the job runs every test at once.

  Test lanes (E1, `Juggernaut.TestLanes`): a job's unit tests come first and its
  integration tests (`:integration`) after them, each lane ordered as above, and its
  runs are staged (`stages/3`): the unit lane's (its strike, then the rest), then, only
  when every one of them passed, the integration lane's (its own strike, then the rest).
  So a mutant that only an integration test kills was run against every unit test of
  its selection first. A job with no integration test runs as before.

  Timeouts are calibrated from the baseline, per lane (E3): each test's ExUnit timeout is
  `max(min_ms, multiplier × the slowest selected test of the lane)`, and the lane's
  deadline is `max(that timeout, multiplier × the lane's estimated cost)`, where the cost
  is the sum of its selected tests' recorded durations (`Juggernaut.Pool.Worker` adds
  its slack). The unit lane uses the `:timeout` option, the integration lane
  `:integration_timeout`; a job's `timeout_ms` and `deadline_ms` are its unit lane's (its
  integration lane's when it has no unit test), and `integration_timeouts` the
  integration lane's.

  Jobs are dispatched longest first (LPT) by estimated cost, ties by mutant id, each to
  the first idle worker.

  A boot-set mutant (`:boot`) is listed for the boot lane, and when tests run its code
  again after boot (its selection's `warm` is `:tests`, `:file` or `:suite`) it also gets
  a warm-first job (`warm_first: true`, selection `:warm_first`) with those tests, whose
  result only gives the boot-lane job a strike (`Juggernaut.Runner.strikes?/1`). When its
  function is in `:warm_safe` (a declaration that applies, `Juggernaut.WarmSafe`), that
  warm job is an ordinary one instead (selection `:warm_first`, no `warm_first` flag): its
  result is the verdict, and the mutant is not listed for the boot lane.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.WarmSafe

  @strike_min 3

  @type test_id :: {module(), atom()}
  @type job :: %{
          mutant: Mutant.t(),
          selection: :tests | :file | :suite | :warm_first | :reconfirm | :verify,
          reason: String.t() | nil,
          tests: [test_id()],
          strike: [test_id()] | nil,
          integration: [test_id()],
          integration_timeouts: {pos_integer(), pos_integer()} | nil,
          cost_ms: non_neg_integer(),
          timeout_ms: pos_integer(),
          deadline_ms: pos_integer()
        }
  @type timeout_config :: [multiplier: number(), min_ms: pos_integer()]

  @doc """
  The jobs of `mutants` (each with its `selection` by mutant id,
  `Juggernaut.Coverage.Selection`), sorted for dispatch (`queue/1`), plus the mutants
  for the boot lane and those no test covers. Options (all required):

    * `:selections` - `%{mutant_id => selection}`;
    * `:tests` - every runnable test, for a `:suite` selection;
    * `:durations` - µs by test id (the baseline);
    * `:killers` - the previous killer by mutant key;
    * `:timeout` - `[multiplier:, min_ms:]` from the config;
    * `:integration` - the integration tests (a set; optional, default none);
    * `:integration_timeout` - the integration lane's timeout config (optional, default
      `:timeout`; `Juggernaut.TestLanes.timeout/2`).

  Optional: `:warm_safe`, the functions (`Juggernaut.WarmSafe.function_key/1`) whose
  boot-set mutants are settled on a warm worker (none by default).
  """
  @spec plan([Mutant.t()], keyword()) :: %{
          jobs: [job()],
          boot: [Mutant.t()],
          no_coverage: [{Mutant.t(), String.t()}]
        }
  def plan(mutants, opts) do
    selections = Keyword.fetch!(opts, :selections)
    warm_safe = Keyword.get(opts, :warm_safe, MapSet.new())

    {jobs, boot, none} =
      Enum.reduce(mutants, {[], [], []}, fn mutant, {jobs, boot, none} ->
        case Map.fetch!(selections, mutant.id) do
          %{selection: :boot} = chosen ->
            {settled, lane} = boot_jobs(mutant, chosen, warm_safe, opts)
            {settled ++ jobs, lane ++ boot, none}

          %{selection: :none, reason: reason} ->
            {jobs, boot, [{mutant, reason} | none]}

          selection ->
            {[job(mutant, selection, opts) | jobs], boot, none}
        end
      end)

    %{jobs: queue(jobs), boot: Enum.reverse(boot), no_coverage: Enum.reverse(none)}
  end

  @warm_reason "it runs while the app starts or the tests load: tried first on a warm " <>
                 "worker with the tests that run it again"

  @warm_safe_reason "it runs while the app starts or the tests load, and its function is " <>
                      "declared warm-safe: settled on a warm worker with the tests that run " <>
                      "it again (the release lane boots it fresh)"

  # A boot-set mutant's jobs and whether it goes to the boot lane: one of a warm-safe
  # function that tests run again after boot is an ordinary job and skips the lane; any
  # other gets its warm-first job, when tests run it again, and the lane.
  defp boot_jobs(mutant, %{warm: %{selection: selection} = warm}, warm_safe, opts)
       when selection in [:tests, :file, :suite] do
    job = job(mutant, warm, opts)

    if warm_safe?(warm_safe, mutant),
      do: {[%{job | selection: :warm_first, reason: @warm_safe_reason}], []},
      else:
        {[Map.put(%{job | selection: :warm_first, reason: @warm_reason}, :warm_first, true)],
         [mutant]}
  end

  defp boot_jobs(mutant, _boot, _warm_safe, _opts), do: {[], [mutant]}

  defp warm_safe?(warm_safe, mutant),
    do: MapSet.size(warm_safe) > 0 and MapSet.member?(warm_safe, WarmSafe.function_key(mutant))

  @doc "One mutant's job from its selection (see `plan/2` for the options)."
  @spec job(Mutant.t(), map(), keyword()) :: job()
  def job(mutant, %{selection: selection, tests: tests} = chosen, opts) do
    durations = Keyword.fetch!(opts, :durations)
    tests = if tests == :all, do: Keyword.fetch!(opts, :tests), else: tests
    killer = Map.get(Keyword.fetch!(opts, :killers), mutant.key)
    hits = Map.get(chosen, :hits, [])
    lanes = lanes(order(tests, durations, killer, hits), opts)

    Map.merge(lanes, %{
      mutant: mutant,
      selection: selection,
      reason: Map.get(chosen, :reason),
      strike: lane_strikes(unit(lanes), lanes.integration, killer, selection, hits),
      cost_ms: cost_ms(lanes.tests, durations)
    })
  end

  @doc """
  `tests` (in order) split into their lanes, with each lane's timeouts (see the module
  doc; options as `plan/2`): `tests` with the unit tests first, `integration` (the
  integration tests, in order), `timeout_ms` and `deadline_ms` (the unit lane's, or the
  integration lane's when there is no unit test), and `integration_timeouts` (`nil` when
  there is no integration test).
  """
  @spec lanes([test_id()], keyword()) :: %{
          tests: [test_id()],
          integration: [test_id()],
          timeout_ms: pos_integer(),
          deadline_ms: pos_integer(),
          integration_timeouts: {pos_integer(), pos_integer()} | nil
        }
  def lanes(tests, opts) do
    durations = Keyword.fetch!(opts, :durations)
    set = Keyword.get(opts, :integration, MapSet.new())
    {unit, integration} = Enum.split_with(tests, &(not MapSet.member?(set, &1)))
    unit_timeout = Keyword.fetch!(opts, :timeout)
    integration_timeout = Keyword.get(opts, :integration_timeout, unit_timeout)
    integration_timeouts = lane_timeouts(integration, durations, integration_timeout)

    {timeout_ms, deadline_ms} =
      lane_timeouts(unit, durations, unit_timeout) || integration_timeouts ||
        timeouts([], durations, unit_timeout)

    %{
      tests: unit ++ integration,
      integration: integration,
      timeout_ms: timeout_ms,
      deadline_ms: deadline_ms,
      integration_timeouts: integration_timeouts
    }
  end

  # The unit tests of a lanes map: those before its integration tests.
  defp unit(lanes), do: Enum.take(lanes.tests, length(lanes.tests) - length(lanes.integration))

  # A lane with no test has no timeouts (a job with no test at all is timed as a unit
  # lane with no recorded duration).
  defp lane_timeouts([], _durations, _config), do: nil
  defp lane_timeouts(tests, durations, config), do: timeouts(tests, durations, config)

  # Each lane's strike (`strike/4`), together: `stages/3` splits it by lane again.
  defp lane_strikes(unit, integration, killer, selection, hits) do
    case Enum.concat(
           strike(unit, killer, selection, hits) || [],
           strike(integration, killer, selection, hits) || []
         ) do
      [] -> nil
      strikes -> strikes
    end
  end

  @doc """
  The runs a job makes, in order, each a list of tests (design notes §10.6): its unit
  tests (those of `tests` not in `integration`) and then its integration tests, each lane
  split into the tests of `strike` that are in it, then the rest of the lane. A lane with
  no test makes no run, and a lane that is all strike or none of it makes one. The
  runner makes them until one does not pass.
  """
  @spec stages([test_id()], [test_id()] | MapSet.t(), [test_id()] | nil) :: [[test_id()]]
  def stages(tests, integration, strike) do
    integration = MapSet.new(integration)
    struck = MapSet.new(strike || [])
    {unit, integration} = Enum.split_with(tests, &(not MapSet.member?(integration, &1)))
    lane_stages(unit, struck) ++ lane_stages(integration, struck)
  end

  defp lane_stages([], _struck), do: []

  defp lane_stages(tests, struck) do
    case Enum.split_with(tests, &MapSet.member?(struck, &1)) do
      {[_ | _] = first, [_ | _] = rest} -> [first, rest]
      _all_or_none -> [tests]
    end
  end

  @doc """
  Whether a run of `tests` is an integration lane's: every one of them is in
  `integration` (a list or set). An empty run is no lane's.
  """
  @spec integration_run?([test_id()] | MapSet.t(), [test_id()] | MapSet.t()) :: boolean()
  def integration_run?(tests, integration) do
    integration = MapSet.new(integration)
    not Enum.empty?(tests) and Enum.all?(tests, &MapSet.member?(integration, &1))
  end

  @doc """
  `tests` with `killer` first (when it is one of them), then those of `hits`, then the
  rest, each group by ascending recorded duration (an unknown duration counts as 0), ties
  by id.
  """
  @spec order([test_id()], %{test_id() => non_neg_integer()}, test_id() | nil, [test_id()]) ::
          [test_id()]
  def order(tests, durations, killer, hits \\ []) do
    hit = MapSet.new(hits)

    tests
    |> Enum.uniq()
    |> Enum.sort_by(&{&1 != killer, not MapSet.member?(hit, &1), Map.get(durations, &1, 0), &1})
  end

  @doc "The strike of an ordered job (see the module doc), or `nil`."
  @spec strike([test_id()], test_id() | nil, atom(), [test_id()]) :: [test_id()] | nil
  def strike(tests, killer, selection, hits \\ [])

  def strike([killer, _ | _], killer, _selection, _hits), do: [killer]

  def strike([cheapest | _] = tests, _killer, :tests, _hits) when length(tests) >= @strike_min,
    do: [cheapest]

  def strike(tests, _killer, selection, [_ | _] = hits) when selection in [:suite, :file] do
    hit = MapSet.new(hits)

    case Enum.split_with(tests, &MapSet.member?(hit, &1)) do
      {[_ | _] = struck, [_ | _]} -> struck
      _all_or_none -> nil
    end
  end

  def strike(_tests, _killer, _selection, _hits), do: nil

  @doc "The estimated cost of running `tests`: their recorded durations summed, in ms."
  @spec cost_ms([test_id()], %{test_id() => non_neg_integer()}) :: non_neg_integer()
  def cost_ms(tests, durations) do
    tests |> Enum.map(&Map.get(durations, &1, 0)) |> Enum.sum() |> us_to_ms()
  end

  @doc """
  `{per-test timeout, job deadline}` in ms for `tests` (see the module doc).
  """
  @spec timeouts([test_id()], %{test_id() => non_neg_integer()}, timeout_config()) ::
          {pos_integer(), pos_integer()}
  def timeouts(tests, durations, config) do
    multiplier = Keyword.fetch!(config, :multiplier)
    min_ms = Keyword.fetch!(config, :min_ms)
    slowest = tests |> Enum.map(&Map.get(durations, &1, 0)) |> Enum.max(fn -> 0 end)
    timeout_ms = max(min_ms, ceil(multiplier * us_to_ms(slowest)))
    deadline_ms = max(timeout_ms, ceil(multiplier * cost_ms(tests, durations)))
    {timeout_ms, deadline_ms}
  end

  @doc "Jobs in dispatch order: longest estimated cost first, ties by mutant id."
  @spec queue([job()]) :: [job()]
  def queue(jobs), do: Enum.sort_by(jobs, &{-&1.cost_ms, &1.mutant.id})

  defp us_to_ms(us), do: div(us + 999, 1000)
end
