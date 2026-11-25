defmodule Juggernaut.Runner.Schedule do
  @moduledoc """
  Turns each mutant's selection into a job and orders the jobs (`DESIGN.md` §10.6,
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

  Timeouts are calibrated from the baseline: each test's ExUnit timeout is
  `max(min_ms, multiplier × the slowest selected test)`, and the job's deadline is
  `max(that timeout, multiplier × the job's estimated cost)`, where the cost is the sum
  of the selected tests' recorded durations (`Juggernaut.Pool.Worker` adds its slack).

  Jobs are dispatched longest first (LPT) by estimated cost, ties by mutant id, each to
  the first idle worker.

  A boot-set mutant (`:boot`) is listed for the boot lane, and when tests run its code
  again after boot (its selection's `warm` is `:tests`, `:file` or `:suite`) it also gets
  a warm-first job (`warm_first: true`, selection `:warm_first`) with those tests: a
  kill there settles it without a fresh worker (`Juggernaut.Runner.settled?/1`).
  """

  alias Juggernaut.Mutant

  @strike_min 3

  @type test_id :: {module(), atom()}
  @type job :: %{
          mutant: Mutant.t(),
          selection: :tests | :file | :suite | :warm_first | :reconfirm,
          reason: String.t() | nil,
          tests: [test_id()],
          strike: [test_id()] | nil,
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
    * `:timeout` - `[multiplier:, min_ms:]` from the config.
  """
  @spec plan([Mutant.t()], keyword()) :: %{
          jobs: [job()],
          boot: [Mutant.t()],
          no_coverage: [{Mutant.t(), String.t()}]
        }
  def plan(mutants, opts) do
    selections = Keyword.fetch!(opts, :selections)

    {jobs, boot, none} =
      Enum.reduce(mutants, {[], [], []}, fn mutant, {jobs, boot, none} ->
        case Map.fetch!(selections, mutant.id) do
          %{selection: :boot} = chosen ->
            {warm_first(mutant, chosen, opts) ++ jobs, [mutant | boot], none}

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

  defp warm_first(mutant, %{warm: %{selection: selection} = warm}, opts)
       when selection in [:tests, :file, :suite] do
    job = job(mutant, warm, opts)
    [%{job | selection: :warm_first, reason: @warm_reason} |> Map.put(:warm_first, true)]
  end

  defp warm_first(_mutant, _boot, _opts), do: []

  @doc "One mutant's job from its selection (see `plan/2` for the options)."
  @spec job(Mutant.t(), map(), keyword()) :: job()
  def job(mutant, %{selection: selection, tests: tests} = chosen, opts) do
    durations = Keyword.fetch!(opts, :durations)
    tests = if tests == :all, do: Keyword.fetch!(opts, :tests), else: tests
    killer = Map.get(Keyword.fetch!(opts, :killers), mutant.key)
    hits = Map.get(chosen, :hits, [])
    ordered = order(tests, durations, killer, hits)
    {timeout_ms, deadline_ms} = timeouts(ordered, durations, Keyword.fetch!(opts, :timeout))

    %{
      mutant: mutant,
      selection: selection,
      reason: Map.get(chosen, :reason),
      tests: ordered,
      strike: strike(ordered, killer, selection, hits),
      cost_ms: cost_ms(ordered, durations),
      timeout_ms: timeout_ms,
      deadline_ms: deadline_ms
    }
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
