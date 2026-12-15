defmodule Juggernaut.Result do
  @moduledoc """
  What happened to one mutant in one run (design notes §10.7, §14.1).

  Statuses: `:killed`, `:survived` and `:no_coverage` are scored; `:ignored` and
  `:equivalent` are not; `:compile_error` mutants never ran; `:unproven` mutants were not
  decided, and the reason says why (poison isolation's compile budget ran out before they
  were proven to compile or not, their function cannot be lifted, the file does not
  compile with every mutant off, their worker died by a signal twice, or a kill by
  ExUnit's per-test timeout did not repeat when confirmed); they are counted, not scored;
  under `unproven: :fail` those the build left in a core file fail the rule `unproven`,
  and those left by deaths by signal or by a timeout kill can make the run incomplete;
  `:harness_error` makes the run exit 3; `:pending` mutants were not
  run (budget, `--max-mutants`, `--fail-fast`).
  `kill_kind` is set only for `:killed`, and for an `:unproven` timeout kill that did not
  repeat (`:timeout`, with the `killed_by` test that timed out); `test_lane` only for
  `:killed`: the test lane
  (`Juggernaut.TestLanes`) of the run that killed it, `:integration` when only an
  integration test did (`integration_only?/1`), `nil` when no test did (a `:boot` kill)
  or the result was recorded before test lanes. `verified` marks a cached kill that ran again
  on its killing test in this run and was killed (`Juggernaut.Engine.Verify`, gate and release
  lanes). `reused_from` is the run id a cached result came
  from; `duration_ms` is then the recorded duration of that run's job. `boots` holds the
  stage clocks (ms by stage, `Juggernaut.Peer.Boot`) of each fresh boot a boot-lane job
  made: the mutant's, then its own control's when it had one.
  `signals` names the signals the mutant's worker died by while it ran with the mutant on
  (`Juggernaut.Pool.Signal`), in order (design notes §10.7): each death was followed by a
  try on a fresh worker, and two in a row decided the mutant. A job that runs the mutant
  again (a survivor's recheck, a control that recovered) adds that run's deaths too.
  `origin` says why an `:unproven` mutant was not decided (`nil` for any other status):
  `:build` - the build never proved it compiles (poison isolation's compile budget, a
  function that cannot be lifted, a file that does not compile with every mutant off), so
  it never ran, and under `unproven: :fail` it fails the rule `unproven` in a core file;
  `:signal` - its worker died by a signal from outside twice; `:timeout` - the timeout kill
  did not repeat: a kill by ExUnit's per-test timeout passed, or could not run, when it
  was confirmed with twice the limits, or it never rested on a test that
  passed with no mutant on its worker first (HOL-473). The last two ran and may still be killed, so they are
  judged by the rule `incomplete`.
  """

  alias Juggernaut.TestRef

  @enforce_keys [:mutant_id, :status]
  defstruct [
    :mutant_id,
    :status,
    :kill_kind,
    :test_lane,
    :killed_by,
    :nearest_miss,
    :worker,
    :reused_from,
    :control,
    :reason,
    :control_failure,
    selection: :none,
    tests: [],
    duration_ms: 0,
    boots: [],
    signals: [],
    origin: nil,
    verified: false
  ]

  @statuses [
    :killed,
    :survived,
    :no_coverage,
    :ignored,
    :equivalent,
    :compile_error,
    :unproven,
    :harness_error,
    :pending
  ]
  @kill_kinds [:assertion, :exception, :timeout, :crash, :boot]
  @selections [:tests, :file, :suite, :warm_first, :boot, :reconfirm, :verify, :none]
  @controls [:passed, :recovered, :failed, :skipped]
  @test_lanes [:unit, :integration]
  @origins [:build, :signal, :timeout]

  @type status ::
          :killed
          | :survived
          | :no_coverage
          | :ignored
          | :equivalent
          | :compile_error
          | :unproven
          | :harness_error
          | :pending
  @type kill_kind :: :assertion | :exception | :timeout | :crash | :boot
  @type selection ::
          :tests | :file | :suite | :warm_first | :boot | :reconfirm | :verify | :none
  @type control :: :passed | :recovered | :failed | :skipped
  @type test_lane :: :unit | :integration
  @type origin :: :build | :signal | :timeout

  @type t :: %__MODULE__{
          mutant_id: String.t(),
          status: status(),
          kill_kind: kill_kind() | nil,
          test_lane: test_lane() | nil,
          selection: selection(),
          tests: [TestRef.t()],
          killed_by: TestRef.t() | nil,
          nearest_miss: %{test: String.t(), site_hits: pos_integer()} | nil,
          duration_ms: non_neg_integer(),
          worker: non_neg_integer() | :boot | nil,
          reused_from: String.t() | nil,
          control: control() | nil,
          control_failure: map() | nil,
          reason: String.t() | nil,
          boots: [%{atom() => non_neg_integer()}],
          signals: [String.t()],
          origin: origin() | nil,
          verified: boolean()
        }

  @doc "Every status, in documentation order."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Every kill kind."
  @spec kill_kinds() :: [kill_kind()]
  def kill_kinds, do: @kill_kinds

  @doc "Every selection reason."
  @spec selections() :: [selection()]
  def selections, do: @selections

  @doc "Every control outcome."
  @spec controls() :: [control()]
  def controls, do: @controls

  @doc "Every test lane a kill can come from."
  @spec test_lanes() :: [test_lane()]
  def test_lanes, do: @test_lanes

  @doc "Every origin of an unproven mutant: why it was not decided."
  @spec origins() :: [origin()]
  def origins, do: @origins

  @doc """
  Whether a result is a kill that only an integration test made (`test_lane:
  :integration`): its unit tests all passed with the mutant on. It counts as killed.
  """
  @spec integration_only?(t()) :: boolean()
  def integration_only?(%__MODULE__{status: :killed, test_lane: :integration}), do: true
  def integration_only?(%__MODULE__{}), do: false

  @doc "Whether a result (or status) counts toward the score."
  @spec scored?(t() | status()) :: boolean()
  def scored?(%__MODULE__{status: status}), do: scored?(status)
  def scored?(status), do: status in [:killed, :survived, :no_coverage]
end
