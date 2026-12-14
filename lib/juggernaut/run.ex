defmodule Juggernaut.Run do
  @moduledoc """
  One mutation run: what was asked, where, by whom, and what happened (design notes §14.1).

  `id` is `YYYYMMDDTHHMMSSZ-<4 hex>` (UTC), so ids sort by start time. `actor` is
  `JUGGERNAUT_ACTOR` (trimmed; `nil` when unset or blank): who or what started the run,
  for example `holsee` or `agent:builder-3`. `results` is keyed by mutant id.
  `elixir` and `otp` are the versions the controller ran on. `boot_lane` is what the run
  did with its boot set (`nil` without one): `boot_set` mutants, `warm_tried` of them run
  first on a warm worker, `warm_killed` killed there (each then a strike in the boot lane,
  never a verdict), `warm_ms` the job time those warm attempts took, `boot_lane` mutants
  run in the boot lane, `strike_killed` of them killed by a test of their strike, at
  `concurrency` at once for `reason`. `warm` holds, by mutant id, each warm attempt that
  was killed or survived (`status`) and the hash of the mutated function the run saw
  (`hash`): with the boot lane's result for the same mutant, the evidence a warm-safe
  declaration rests on (`Juggernaut.WarmSafe.pairs/2`).
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Phase
  alias Juggernaut.Result
  alias Juggernaut.Summary

  @format 1

  @enforce_keys [:id, :lane, :scope, :started_at]
  defstruct [
    :id,
    :lane,
    :scope,
    :started_at,
    :finished_at,
    :actor,
    :commit,
    :dirty_hash,
    :config_fingerprint,
    :seed,
    :workers,
    :summary,
    :boot_lane,
    format: @format,
    version: nil,
    elixir: nil,
    otp: nil,
    dirty?: false,
    argv: [],
    phases: [],
    mutants: [],
    results: %{},
    recycles: []
  ]

  @lanes [:inner, :gate, :release]
  @scope_kinds [:changed, :since, :files, :full]

  @type lane :: :inner | :gate | :release
  @type scope :: %{
          required(:kind) => :changed | :since | :files | :full,
          required(:ref) => String.t() | nil,
          required(:files) => [String.t()],
          optional(:core) => boolean(),
          optional(:unmatched_core) => [String.t()],
          optional(:unscored_core) => [String.t()],
          optional(:widened) => %{by: [String.t()], core: boolean()},
          optional(:followed_by_name) => [followed()],
          optional(:index_moved_aside) => String.t()
        }

  @typedoc """
  A changed test the `--changed` scope followed by its name too, and the source files that
  gave (HOL-299). `excluded`, when ExUnit excluded some of its tests from the probe,
  `gone`, the source files it ran when the index was built that are gone, and `new_rules`,
  when the config or Juggernaut's version changed since then, are for the run's warning: a
  recorded run leaves them out.
  """
  @type followed :: %{
          required(:test) => String.t(),
          required(:sources) => [String.t()],
          optional(:excluded) => true,
          optional(:gone) => [String.t()],
          optional(:new_rules) => true
        }

  @type t :: %__MODULE__{
          id: String.t(),
          format: 1,
          version: String.t(),
          elixir: String.t(),
          otp: String.t(),
          lane: lane(),
          scope: scope(),
          started_at: DateTime.t(),
          finished_at: DateTime.t() | nil,
          actor: String.t() | nil,
          commit: String.t() | nil,
          dirty?: boolean(),
          dirty_hash: String.t() | nil,
          config_fingerprint: String.t() | nil,
          seed: non_neg_integer() | nil,
          workers: pos_integer() | nil,
          argv: [String.t()],
          phases: [Phase.t()],
          mutants: [Mutant.t()],
          results: %{String.t() => Result.t()},
          summary: Summary.t() | nil,
          recycles: [%{worker: term(), reason: String.t()}],
          boot_lane: boot_lane() | nil
        }

  @type boot_lane :: %{
          boot_set: non_neg_integer(),
          warm_tried: non_neg_integer(),
          warm_killed: non_neg_integer(),
          warm_ms: non_neg_integer(),
          boot_lane: non_neg_integer(),
          strike_killed: non_neg_integer(),
          concurrency: non_neg_integer(),
          reason: String.t(),
          warm: %{String.t() => %{status: :killed | :survived, hash: String.t()}}
        }

  @doc "The run file format version."
  @spec format() :: 1
  def format, do: @format

  @doc "Every lane."
  @spec lanes() :: [lane()]
  def lanes, do: @lanes

  @doc "Every scope kind."
  @spec scope_kinds() :: [atom()]
  def scope_kinds, do: @scope_kinds

  @doc """
  Starts a run record. Required: `:lane` and `:scope`. Optional: `:started_at` (default
  now, UTC, millisecond precision), `:env` (default `System.get_env/0`, read for the
  actor), and any other field of the struct.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    started_at =
      opts
      |> Keyword.get_lazy(:started_at, &DateTime.utc_now/0)
      |> DateTime.truncate(:millisecond)

    env = Keyword.get_lazy(opts, :env, &System.get_env/0)

    fields =
      opts
      |> Keyword.drop([:env, :started_at])
      |> Keyword.put_new_lazy(:id, fn -> new_id(started_at, :crypto.strong_rand_bytes(2)) end)

    struct!(
      __MODULE__,
      [
        started_at: started_at,
        actor: actor(env),
        version: Juggernaut.version(),
        elixir: System.version(),
        otp: System.otp_release()
      ] ++ fields
    )
  end

  @doc "A run id for a start time and at least two random bytes."
  @spec new_id(DateTime.t(), binary()) :: String.t()
  def new_id(%DateTime{} = at, <<_, _, _::binary>> = random) do
    stamp = at |> DateTime.shift_zone!("Etc/UTC") |> Calendar.strftime("%Y%m%dT%H%M%SZ")
    stamp <> "-" <> Base.encode16(random, case: :lower)
  end

  @doc "The actor from `JUGGERNAUT_ACTOR`, trimmed; `nil` when unset or blank."
  @spec actor(%{String.t() => String.t()}) :: String.t() | nil
  def actor(env) do
    case env |> Map.get("JUGGERNAUT_ACTOR", "") |> String.trim() do
      "" -> nil
      actor -> actor
    end
  end
end
