defmodule Juggernaut.View.Profile do
  @moduledoc """
  Where a run's time went (`mix juggernaut.profile`, design notes §3): the phase clocks,
  the duration of mutant jobs by test selection (p50, p90, p99, max), the fallbacks to a
  whole file, the whole suite or the boot lane and the functions that caused them, the
  tests that cost the most across mutant jobs, worker utilisation and recycles, the
  results reused (recorded time), the selection misses found by reconfirmation, and the
  boot set: how many of its mutants a warm worker killed (strikes for the boot lane), how
  many the boot lane ran and how many of those a strike killed, at what concurrency and
  why (as the run recorded it, `Juggernaut.Run`).

  Every duration is measured by the run, except the reused results', which were recorded
  by the run each came from and are kept apart: they are not in the percentiles, the test
  costs or the worker times. Percentiles use the nearest-rank method.

  The JSON document is `{"format": 1, "kind": "profile", ...}` with the same sections.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.View
  alias Juggernaut.View.JSON

  @top 10

  @fallbacks [
    file:
      "hits from processes no test could be named for, confined to one test file: every test of that file ran, with the tests of other files that hit it",
    suite:
      "hits from processes no test could be named for, not confined to one file: the whole suite ran",
    boot: "the code ran while the application started: a fresh worker per mutant (boot lane)"
  ]

  @typedoc "The profile of a run, the data both formats render."
  @type t :: %{
          run_id: String.t(),
          wall_ms: non_neg_integer() | nil,
          phases: [{String.t(), non_neg_integer()}],
          unphased_ms: non_neg_integer() | nil,
          selection: [map()],
          fallbacks: [map()],
          tests: %{top: [map()], total: non_neg_integer()},
          workers: [map()],
          recycles: [map()],
          reused: %{results: non_neg_integer(), recorded_ms: non_neg_integer()},
          misses: [String.t()],
          boot_set: Run.boot_lane() | nil,
          boot_parts: [map()]
        }

  @doc "The profile of `run`."
  @spec profile(Run.t()) :: t()
  def profile(%Run{} = run) do
    jobs = jobs(run)
    phase_ms = Map.new(run.phases, &{&1.name, &1.duration_ms})

    %{
      run_id: run.id,
      wall_ms: run.summary && run.summary.wall_ms,
      phases: View.phases(run),
      unphased_ms: unphased(run),
      selection: selection(jobs),
      fallbacks: fallbacks(jobs),
      tests: tests(jobs),
      workers: workers(run, jobs, phase_ms),
      recycles: recycles(run.recycles),
      reused: reused(run),
      misses: for({mutant, %Result{selection: :reconfirm}} <- jobs, do: mutant.id),
      boot_set: run.boot_lane,
      boot_parts: boot_parts(jobs)
    }
  end

  # Where boot-lane jobs spent their time: each stage of the mutant's boot, the control
  # boot of a struck kill, and the rest (the test runs and the waits between them). A
  # held slot's boot resumes a parked spare, whose `project` stage ran before the job, so
  # the rest leaves `project` out.
  defp boot_parts(jobs) do
    booted = for {_m, %Result{boots: [boot | controls]} = r} <- jobs, do: {r, boot, controls}

    stages =
      for stage <- Boot.stage_names(),
          ms = for({_r, boot, _c} <- booted, is_integer(boot[stage]), do: boot[stage]),
          ms != [],
          do: Map.put(stats(ms), :part, Atom.to_string(stage))

    controls = for {_r, _b, [control | _]} <- booted, do: boot_ms(control)

    rest =
      for {r, boot, controls} <- booted,
          do: max(r.duration_ms - boot_ms(boot) - Enum.sum(Enum.map(controls, &boot_ms/1)), 0)

    stages ++ part(controls, "control boot") ++ part(rest, "tests and waits")
  end

  defp part([], _name), do: []
  defp part(ms, name), do: [Map.put(stats(ms), :part, name)]

  defp boot_ms(clocks), do: clocks |> Map.delete(:project) |> Map.values() |> Enum.sum()

  # Mutants that ran a job in this run: a selection other than none, not reused.
  defp jobs(run) do
    for mutant <- run.mutants,
        result = View.result(run, mutant),
        result.selection != :none and is_nil(result.reused_from),
        do: {mutant, result}
  end

  defp selection(jobs) do
    jobs
    |> Enum.group_by(fn {_m, r} -> r.selection end, fn {_m, r} -> r.duration_ms end)
    |> Enum.sort_by(fn {selection, _} ->
      Enum.find_index(Result.selections(), &(&1 == selection))
    end)
    |> Enum.map(fn {selection, durations} -> Map.put(stats(durations), :selection, selection) end)
  end

  @doc "Count, nearest-rank p50/p90/p99, max and total of `durations` (non-empty)."
  @spec stats([non_neg_integer()]) :: map()
  def stats(durations) do
    sorted = Enum.sort(durations)
    n = length(sorted)
    rank = fn p -> Enum.at(sorted, max(ceil(p * n / 100) - 1, 0)) end

    %{
      jobs: n,
      p50: rank.(50),
      p90: rank.(90),
      p99: rank.(99),
      max: List.last(sorted),
      total: Enum.sum(sorted)
    }
  end

  defp fallbacks(jobs) do
    by_selection = Enum.group_by(jobs, fn {_m, r} -> r.selection end)

    for {selection, cause} <- @fallbacks, hits = Map.get(by_selection, selection), hits do
      %{
        selection: selection,
        cause: cause,
        mutants: length(hits),
        total_ms: total_ms(hits),
        functions: by_function(hits)
      }
    end
  end

  defp total_ms(jobs), do: jobs |> Enum.map(fn {_m, r} -> r.duration_ms end) |> Enum.sum()

  defp by_function(jobs) do
    jobs
    |> Enum.group_by(fn {m, _r} -> Mutant.mfa(m) end)
    |> Enum.map(fn {mfa, js} -> %{function: mfa, mutants: length(js), total_ms: total_ms(js)} end)
    |> Enum.sort_by(&{-&1.total_ms, &1.function})
  end

  defp tests(jobs) do
    costs =
      for {_mutant, result} <- jobs, test <- result.tests, reduce: %{} do
        acc ->
          key = test_key(test)
          kill = if result.killed_by && test_key(result.killed_by) == key, do: 1, else: 0

          entry =
            Map.get(acc, key, %{id: test.id, name: test.name, jobs: 0, total_ms: 0, kills: 0})

          Map.put(acc, key, %{
            entry
            | jobs: entry.jobs + 1,
              total_ms: entry.total_ms + (test.duration_ms || 0),
              kills: entry.kills + kill
          })
      end

    ranked = costs |> Map.values() |> Enum.sort_by(&{-&1.total_ms, &1.id, &1.name})
    %{top: Enum.take(ranked, @top), total: length(ranked)}
  end

  # A test is its id and name: the tests a `for` loop defines on one line share an id.
  defp test_key(test), do: {test.id, test.name}

  # A pool worker's share is of the mutants phase; the boot lane's workers (`:boot`) run
  # after the pool stops, as many at once as its concurrency, so their share is of the
  # boot_lane phase times that concurrency.
  defp workers(run, jobs, phase_ms) do
    busy = Enum.group_by(jobs, fn {_m, r} -> r.worker end)
    pool = Enum.to_list(1..(run.workers || 0)//1)

    others =
      busy
      |> Map.keys()
      |> Enum.reject(&(&1 in pool or is_nil(&1)))
      |> Enum.sort_by(&{not is_integer(&1), &1})

    for id <- pool ++ others do
      worker_jobs = Map.get(busy, id, [])
      busy_ms = total_ms(worker_jobs)

      %{
        worker: id,
        jobs: length(worker_jobs),
        busy_ms: busy_ms,
        share: share(busy_ms, slot_ms(id, phase_ms, run.boot_lane))
      }
    end
  end

  defp slot_ms(:boot, phase_ms, %{concurrency: n}) when n > 1,
    do: phase_ms[:boot_lane] && phase_ms[:boot_lane] * n

  defp slot_ms(:boot, phase_ms, _lane), do: phase_ms[:boot_lane]
  defp slot_ms(_pool_worker, phase_ms, _lane), do: phase_ms[:mutants]

  defp share(_busy_ms, phase_ms) when not is_integer(phase_ms) or phase_ms == 0, do: nil
  defp share(busy_ms, phase_ms), do: Float.round(busy_ms * 100 / phase_ms, 1)

  defp recycles(recycles) do
    recycles
    |> Enum.group_by(& &1.reason, & &1.worker)
    |> Enum.map(fn {reason, workers} ->
      %{reason: reason, count: length(workers), workers: workers}
    end)
    |> Enum.sort_by(&{-&1.count, &1.reason})
  end

  defp reused(%Run{summary: nil}), do: %{results: 0, recorded_ms: 0}
  defp reused(%Run{summary: summary}), do: summary.reused

  # The run's wall less its phases (the phases run one after another): time between them
  # and around them that no phase names; nil without a wall.
  defp unphased(%Run{summary: %{wall_ms: wall}, phases: phases}) when is_integer(wall),
    do: max(wall - (phases |> Enum.map(& &1.duration_ms) |> Enum.sum()), 0)

  defp unphased(_run), do: nil

  @doc "The profile of `run` in `format` (`:human` or `:json`)."
  @spec render(:human | :json, Run.t()) :: iodata()
  def render(:json, %Run{} = run), do: [JSON.encode!(document(profile(run))), ?\n]
  def render(:human, %Run{} = run), do: human(profile(run))

  defp document(profile) do
    JSON.object([
      {"format", 1},
      {"kind", "profile"},
      {"run_id", profile.run_id},
      {"basis", "measured by this run; reused results excluded except under reused (recorded)"},
      {"wall_ms", profile.wall_ms},
      {"phases",
       Enum.map(profile.phases, fn {name, ms} -> JSON.object([{"name", name}, {"ms", ms}]) end)},
      {"unphased_ms", profile.unphased_ms},
      {"selection",
       Enum.map(
         profile.selection,
         &object(&1, [:selection, :jobs, :p50, :p90, :p99, :max, :total])
       )},
      {"fallbacks", Enum.map(profile.fallbacks, &fallback_object/1)},
      {"tests",
       JSON.object([
         {"total", profile.tests.total},
         {"top",
          Enum.map(
            profile.tests.top,
            &object(%{&1 | name: Atom.to_string(&1.name)}, [:id, :name, :jobs, :total_ms, :kills])
          )}
       ])},
      {"workers", Enum.map(profile.workers, &object(&1, [:worker, :jobs, :busy_ms, :share]))},
      {"recycles", Enum.map(profile.recycles, &object(&1, [:reason, :count, :workers]))},
      {"reused",
       JSON.object([
         {"results", profile.reused.results},
         {"recorded_ms", profile.reused.recorded_ms},
         {"basis", "recorded durations of the reused results"}
       ])},
      {"selection_misses", profile.misses},
      {"boot_set", boot_set_object(profile.boot_set)},
      {"boot_parts",
       Enum.map(profile.boot_parts, &object(&1, [:part, :jobs, :p50, :p90, :p99, :max, :total]))}
    ])
  end

  defp boot_set_object(nil), do: nil

  defp boot_set_object(lane),
    do:
      object(lane, [
        :boot_set,
        :warm_tried,
        :warm_killed,
        :warm_ms,
        :boot_lane,
        :strike_killed,
        :concurrency,
        :reason
      ])

  defp object(map, keys),
    do: JSON.object(Enum.map(keys, &{Atom.to_string(&1), Map.fetch!(map, &1)}))

  defp fallback_object(fallback) do
    JSON.object([
      {"selection", fallback.selection},
      {"cause", fallback.cause},
      {"mutants", fallback.mutants},
      {"total_ms", fallback.total_ms},
      {"functions", Enum.map(fallback.functions, &object(&1, [:function, :mutants, :total_ms]))}
    ])
  end

  defp human(profile) do
    [
      "Profile of run #{profile.run_id}: wall #{maybe(profile.wall_ms)} (measured)\n",
      section("Phases (measured)", phase_rows(profile)),
      section(
        "Mutant jobs by test selection (measured; reused results excluded)",
        selection_rows(profile.selection)
      ),
      section("Fallbacks", fallback_rows(profile.fallbacks)),
      section(tests_title(profile.tests), test_rows(profile.tests.top)),
      section(
        "Workers (busy time in mutant jobs, share of the mutants phase; boot: of the boot lane's slots)",
        worker_rows(profile.workers)
      ),
      section("Recycles", recycle_rows(profile.recycles)),
      section("Reused", [View.reused(profile.reused) || "none"]),
      section("Selection misses", miss_rows(profile.misses)),
      section("Boot set (recorded)", boot_set_rows(profile.boot_set)),
      section(
        "Boot-lane jobs by part (measured; a held slot's project stage ran before its job)",
        part_rows(profile.boot_parts)
      )
    ]
  end

  @doc "The boot set's lines for people: killed warm, run in the boot lane, struck there."
  @spec boot_set_rows(Run.boot_lane() | nil) :: [String.t()]
  def boot_set_rows(nil), do: ["none: no mutant ran while the application started"]

  def boot_set_rows(lane) do
    [
      "#{View.count(lane.boot_set, "mutant", "mutants")}: #{lane.warm_killed} killed on a " <>
        "warm worker (#{lane.warm_tried} tried there, #{View.duration(lane.warm_ms)} of job " <>
        "time; a warm kill is a strike, not a verdict), #{lane.boot_lane} run in the boot " <>
        "lane, #{lane.strike_killed} killed there by their strike",
      "boot lane: " <> lane.reason
    ]
  end

  defp maybe(nil), do: "unknown"
  defp maybe(ms), do: View.duration(ms)

  defp section(title, rows), do: ["\n", title, "\n", Enum.map(rows, &["  ", &1, "\n"])]

  defp phase_rows(%{phases: []}), do: ["none recorded"]

  defp phase_rows(%{unphased_ms: unphased} = profile) when is_integer(unphased),
    do: phase_table(profile) ++ [unphased_row(unphased, profile.wall_ms)]

  defp phase_rows(profile), do: phase_table(profile)

  defp unphased_row(ms, wall) do
    "in no phase: #{View.duration(ms)}#{wall_share(ms, wall)} (the wall less the phases)"
  end

  defp wall_share(ms, wall) when is_integer(wall) and wall > 0,
    do: ", " <> :erlang.float_to_binary(ms * 100 / wall, decimals: 1) <> "%"

  defp wall_share(_ms, _wall), do: ""

  defp phase_table(%{phases: phases, wall_ms: wall}) do
    View.columns(
      for {name, ms} <- phases do
        share =
          if wall && wall > 0,
            do: :erlang.float_to_binary(ms * 100 / wall, decimals: 1) <> "%",
            else: ""

        [name, View.duration(ms), share]
      end
    )
  end

  defp part_rows([]), do: ["no boot-lane job recorded its boot"]

  defp part_rows(rows) do
    View.columns([
      ["part", "jobs", "p50", "p90", "p99", "max", "total"]
      | Enum.map(rows, fn row ->
          [
            row.part,
            to_string(row.jobs)
            | Enum.map([row.p50, row.p90, row.p99, row.max, row.total], &View.duration/1)
          ]
        end)
    ])
  end

  defp selection_rows([]), do: ["no mutant job ran"]

  defp selection_rows(rows) do
    View.columns([
      ["selection", "jobs", "p50", "p90", "p99", "max", "total"]
      | Enum.map(rows, fn row ->
          [
            to_string(row.selection),
            to_string(row.jobs)
            | Enum.map([row.p50, row.p90, row.p99, row.max, row.total], &View.duration/1)
          ]
        end)
    ])
  end

  defp fallback_rows([]), do: ["none: every job ran only the tests that reached its mutant"]

  defp fallback_rows(fallbacks) do
    Enum.flat_map(fallbacks, fn f ->
      [
        "#{f.selection}: #{View.count(f.mutants, "mutant", "mutants")}, #{View.duration(f.total_ms)} (#{f.cause})"
        | Enum.map(
            f.functions,
            &"  #{&1.function}  #{View.count(&1.mutants, "mutant", "mutants")}, #{View.duration(&1.total_ms)}"
          )
      ]
    end)
  end

  defp tests_title(%{top: top, total: total}) when length(top) < total,
    do: "Tests by cost across mutant jobs (measured; #{length(top)} costliest of #{total})"

  defp tests_title(_tests), do: "Tests by cost across mutant jobs (measured)"

  defp test_rows([]), do: ["no test ran"]

  defp test_rows(tests) do
    View.columns(
      Enum.map(tests, fn t ->
        [
          t.id,
          View.duration(t.total_ms),
          View.count(t.jobs, "job", "jobs"),
          View.count(t.kills, "kill", "kills"),
          Atom.to_string(t.name)
        ]
      end)
    )
  end

  defp worker_rows([]), do: ["none recorded"]

  defp worker_rows(workers) do
    View.columns(
      Enum.map(workers, fn w ->
        share = if w.share, do: "#{w.share}%", else: "-"
        ["worker #{w.worker}", View.count(w.jobs, "job", "jobs"), View.duration(w.busy_ms), share]
      end)
    )
  end

  defp recycle_rows([]), do: ["none"]

  defp recycle_rows(recycles),
    do: Enum.map(recycles, &"#{&1.count} × #{&1.reason} (workers #{Enum.join(&1.workers, ", ")})")

  defp miss_rows([]), do: ["none found by reconfirmation"]

  defp miss_rows(ids),
    do: [
      "#{View.count(length(ids), "survivor", "survivors")} killed only when reconfirmed with every covering file:"
      | ids
    ]
end
