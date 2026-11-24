defmodule Juggernaut.Result do
  @moduledoc """
  What happened to one mutant in one run (`DESIGN.md` §10.7, §14.1).

  Statuses: `:killed`, `:survived` and `:no_coverage` are scored; `:ignored` and
  `:equivalent` are not; `:compile_error` mutants never ran; `:harness_error` makes the
  run exit 3; `:pending` mutants were not run (budget, `--max-mutants`, `--fail-fast`).
  `kill_kind` is set only for `:killed`. `reused_from` is the run id a cached result came
  from; `duration_ms` is then the recorded duration of that run's job.
  """

  alias Juggernaut.TestRef

  @enforce_keys [:mutant_id, :status]
  defstruct [
    :mutant_id,
    :status,
    :kill_kind,
    :killed_by,
    :nearest_miss,
    :worker,
    :reused_from,
    :control,
    :reason,
    selection: :none,
    tests: [],
    duration_ms: 0
  ]

  @statuses [
    :killed,
    :survived,
    :no_coverage,
    :ignored,
    :equivalent,
    :compile_error,
    :harness_error,
    :pending
  ]
  @kill_kinds [:assertion, :exception, :timeout, :crash, :boot]
  @selections [:tests, :file, :suite, :warm_first, :boot, :reconfirm, :none]
  @controls [:passed, :recovered, :failed, :skipped]

  @type status ::
          :killed
          | :survived
          | :no_coverage
          | :ignored
          | :equivalent
          | :compile_error
          | :harness_error
          | :pending
  @type kill_kind :: :assertion | :exception | :timeout | :crash | :boot
  @type selection :: :tests | :file | :suite | :warm_first | :boot | :reconfirm | :none
  @type control :: :passed | :recovered | :failed | :skipped

  @type t :: %__MODULE__{
          mutant_id: String.t(),
          status: status(),
          kill_kind: kill_kind() | nil,
          selection: selection(),
          tests: [TestRef.t()],
          killed_by: TestRef.t() | nil,
          nearest_miss: %{test: String.t(), site_hits: pos_integer()} | nil,
          duration_ms: non_neg_integer(),
          worker: non_neg_integer() | :boot | nil,
          reused_from: String.t() | nil,
          control: control() | nil,
          reason: String.t() | nil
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

  @doc "Whether a result (or status) counts toward the score."
  @spec scored?(t() | status()) :: boolean()
  def scored?(%__MODULE__{status: status}), do: scored?(status)
  def scored?(status), do: status in [:killed, :survived, :no_coverage]
end
