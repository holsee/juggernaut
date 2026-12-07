defmodule Juggernaut.Plan.Size do
  @moduledoc """
  The size guard (design notes §3, `plan_limit`): a run whose plan holds more mutants
  than `plan_limit` is refused with a usage error (exit 2) before anything is compiled,
  naming the count, the largest files and an estimate from the run history, unless
  `--size-ok` is passed or `--max-mutants` keeps the run within the limit. `--dry-run`
  shows the same estimate.

  The estimate is marked [E]. It is the plan's mutants times the wall time per mutant
  job of earlier runs (their `mutants` and `boot_lane` phases over the jobs they ran),
  plus their fixed phases (`prepare` to `probe`), read from `history/runs.ndjson`: the
  p50 of up to 20 recent runs that ran a job and ended without an infrastructure
  error, with the lowest and highest they give. It carries the selection mix and pool
  size of the runs it comes from, so a scope whose code is reached through processes
  (file or suite selections) costs more per mutant than a core it is estimated from.
  """

  alias Juggernaut.Error
  alias Juggernaut.View

  @default_limit 5_000
  @runs 20
  @top 5
  @job_phases ["mutants", "boot_lane"]
  @fixed_phases ["prepare", "plan", "mutate", "compile", "pool_boot", "probe"]

  @type range :: %{p50: non_neg_integer(), min: non_neg_integer(), max: non_neg_integer()}
  @type estimate :: %{
          runs: pos_integer(),
          per_mutant_ms: range(),
          fixed_ms: non_neg_integer(),
          wall_ms: range()
        }

  # An inventory (`Juggernaut.Plan.inventory()`), or any map with its mutants: a map type
  # written `%{mutants: ...}` admits no other key, so a whole inventory would not fit it.
  @type with_mutants :: %{
          required(:mutants) => [Juggernaut.Mutant.t()],
          optional(atom()) => any()
        }

  @doc """
  The default `plan_limit`: #{@default_limit}. The largest runs meant as a gate that were
  measured hold 1,665 to 3,193 mutants (the decision cores of the three projects and of
  Juggernaut, an eight-file adoption); whole-tree plans hold 19,901, 30,620 and 31,877.
  The limit sits above the first with room for a release scope, and well under the second.
  """
  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @doc "The mutants of `inventory` that would run: every one not ignored by a comment."
  @spec mutants(with_mutants()) :: non_neg_integer()
  def mutants(inventory), do: Enum.count(inventory.mutants, &is_nil(&1.ignore))

  @doc "The `n` files with the most mutants that would run, most first."
  @spec top_files(with_mutants(), pos_integer()) ::
          [%{file: String.t(), mutants: pos_integer()}]
  def top_files(inventory, n \\ @top) do
    inventory.mutants
    |> Enum.filter(&is_nil(&1.ignore))
    |> Enum.frequencies_by(& &1.file)
    |> Enum.sort_by(fn {file, count} -> {-count, file} end)
    |> Enum.take(n)
    |> Enum.map(fn {file, count} -> %{file: file, mutants: count} end)
  end

  @doc """
  The estimate for `mutants` from the history `records` (oldest first, as
  `Juggernaut.Store.History.read/1` gives them), or nil when no record can give one.
  """
  @spec estimate([map()], non_neg_integer()) :: estimate() | nil
  def estimate(records, mutants) do
    case records |> Enum.reverse() |> Enum.flat_map(&sample/1) |> Enum.take(@runs) do
      [] ->
        nil

      samples ->
        per = Enum.map(samples, & &1.per_mutant_ms)
        fixed = median(Enum.map(samples, & &1.fixed_ms))
        per = %{p50: median(per), min: Enum.min(per), max: Enum.max(per)}

        %{
          runs: length(samples),
          per_mutant_ms: Map.new(per, fn {key, ms} -> {key, round(ms)} end),
          fixed_ms: fixed,
          wall_ms: Map.new(per, fn {key, ms} -> {key, fixed + round(ms * mutants)} end)
        }
    end
  end

  # A run that ran jobs and ended without an infrastructure error: its wall per job and
  # its fixed phases.
  defp sample(%{"counts" => %{} = counts, "phases" => phases} = record) when is_list(phases) do
    ran = ran(counts)
    job_ms = phase_ms(phases, @job_phases)

    if is_nil(record["error"]) and ran > 0 and job_ms > 0,
      do: [%{per_mutant_ms: job_ms / ran, fixed_ms: phase_ms(phases, @fixed_phases)}],
      else: []
  end

  defp sample(_record), do: []

  # The jobs a run ran: its results other than reused, ignored, equivalent, uncovered,
  # uncompiled and pending ones.
  defp ran(counts) do
    ["killed", "survived", "timeout", "harness_error"]
    |> Enum.map(&count(counts, &1))
    |> Enum.sum()
    |> Kernel.-(count(counts, "reused"))
  end

  defp count(counts, key) do
    case counts[key] do
      n when is_integer(n) -> n
      _missing -> 0
    end
  end

  defp phase_ms(phases, names) do
    for %{"name" => name, "ms" => ms} <- phases, name in names, is_integer(ms), reduce: 0 do
      sum -> sum + ms
    end
  end

  defp median(values) do
    sorted = Enum.sort(values)
    Enum.at(sorted, div(length(sorted) - 1, 2))
  end

  @doc """
  `:ok` when the plan of `inventory` is within `limit` (`:none` sets none), else the usage
  error that refuses it. `opts`: `:size_ok` (`--size-ok`), `:max_mutants` (a run of at
  most that many, within the limit, passes), `:widened`, the files that widened a
  `--changed` scope to the core (the refusal then says so, and that narrowing the scope
  is not the remedy), and `:history`, a function giving the history records for the
  estimate (called only for a refusal).

  It assumes valid arguments, as the task gives it: an inventory with `:mutants` and a
  keyword list `opts`. It reads `opts` before it compares, so other `opts` raise even for
  a plan within the limit, and the `clause_drop` ignore on the `:none` clause holds only
  for valid arguments (both found by the Lynx spike).
  """
  @spec check(%{mutants: [Juggernaut.Mutant.t()]}, pos_integer() | :none, keyword()) ::
          :ok | {:error, Error.t()}
  # juggernaut:ignore[clause_drop] the cond below passes it too, since numbers sort before atoms
  def check(_inventory, :none, _opts), do: :ok

  def check(inventory, limit, opts) do
    count = mutants(inventory)
    max = opts[:max_mutants]

    cond do
      count <= limit ->
        :ok

      opts[:size_ok] == true ->
        :ok

      is_integer(max) and max <= limit ->
        :ok

      true ->
        history = Keyword.get(opts, :history, fn -> [] end)
        {:error, refusal(inventory, count, limit, history, opts[:widened])}
    end
  end

  defp refusal(inventory, count, limit, history, widened) do
    top = top_files(inventory)
    estimate = estimate(history.(), count)

    message =
      Enum.join(
        [
          "the plan has #{count} mutants, more than plan_limit (#{limit})",
          "  largest files: " <> Enum.map_join(top, ", ", &"#{&1.file} (#{&1.mutants})"),
          "  " <> estimate_text(estimate),
          remedy(widened)
        ],
        "\n"
      )

    Error.usage(message, %{
      mutants: count,
      plan_limit: limit,
      top_files: top,
      estimate: estimate
    })
  end

  defp remedy(nil),
    do:
      "Narrow the scope (--since REF, --files PATH, --core), or pass --size-ok to run " <>
        "it anyway (plan_limit in .juggernaut.exs sets the limit)."

  defp remedy(widened),
    do:
      "#{Enum.join(widened, ", ")} changed, so the changed scope adds the core: pass " <>
        "--size-ok to run it, or raise plan_limit in .juggernaut.exs."

  @doc """
  The estimate for people: `estimate [E] from 4 recorded runs: 1 min 56 s to 28 min 48 s
  (p50 1 min 59 s): ...`. The range leads, since the runs it comes from may have had a
  cheaper selection mix than this plan.
  """
  @spec estimate_text(estimate() | nil) :: String.t()
  def estimate_text(nil), do: "estimate [E]: no recorded run to estimate from"

  def estimate_text(estimate) do
    %{wall_ms: wall, per_mutant_ms: per} = estimate

    "estimate [E] from #{View.count(estimate.runs, "recorded run", "recorded runs")}: " <>
      "#{View.duration(wall.min)} to #{View.duration(wall.max)} (p50 #{View.duration(wall.p50)}): " <>
      "#{View.duration(per.min)} to #{View.duration(per.max)} per mutant " <>
      "(p50 #{View.duration(per.p50)}) plus #{View.duration(estimate.fixed_ms)} before the " <>
      "first; more where the tests reach the code through processes"
  end
end
