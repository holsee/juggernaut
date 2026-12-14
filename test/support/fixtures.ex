defmodule Juggernaut.Fixtures do
  @moduledoc """
  Builds realistic `Juggernaut.Run` data without the engine, for view and store tests
  (`DESIGN.md` §14.1).

  `run/1` returns a finished gate run over two files with one mutant of each common
  outcome: killed (assertion), killed (timeout), survived, no coverage, ignored and
  pending. Any `Run` field can be overridden with `opts`.
  """

  alias Juggernaut.Mutant
  alias Juggernaut.Phase
  alias Juggernaut.Result
  alias Juggernaut.Run
  alias Juggernaut.Summary
  alias Juggernaut.TestRef

  @doc "A finished run; `opts` override `Run` fields."
  @spec run(keyword()) :: Run.t()
  def run(opts \\ []) do
    mutants = mutants()

    Run.new(
      Keyword.merge(
        [
          id: "20261123T150102Z-7f3a",
          started_at: ~U[2026-11-23 15:01:02.000Z],
          finished_at: ~U[2026-11-23 15:01:43.230Z],
          env: %{"JUGGERNAUT_ACTOR" => "agent:builder-3"},
          lane: :gate,
          scope: %{
            kind: :changed,
            ref: "main",
            files: ["lib/demo/grant.ex", "lib/demo/client.ex"],
            core: false
          },
          commit: "84d4297",
          dirty?: true,
          dirty_hash: String.duplicate("ab", 32),
          config_fingerprint: String.duplicate("cd", 32),
          seed: 1234,
          workers: 4,
          argv: ["--format", "agent"],
          phases: phases(),
          mutants: mutants,
          results: Map.new(results(), &{&1.mutant_id, &1}),
          summary: summary(),
          recycles: [
            %{worker: 2, reason: "registered names drifted"},
            %{worker: :boot, reason: "boot lane"}
          ]
        ],
        opts
      )
    )
  end

  @doc """
  `run/1` ended by `n` harness errors (exit 3): its pending mutant, and `n - 1` more like
  it, failed with a reason of two lines. Its other mutants keep their outcomes, so the
  survivor and the no-coverage mutant are still there, and the `changed` rule still fails.
  """
  @spec harness_run(pos_integer(), keyword()) :: Run.t()
  def harness_run(n \\ 1, opts \\ []) do
    run = run(opts)
    [_, _, _, _, _, pending] = run.mutants

    extra =
      for k <- 2..n//1,
          do: %{pending | id: "Client.retry/2:integer:#{k}0000a#{k}", key: "key-#{k}"}

    reason = "test fails without the mutant: test/demo/client_test.exs:12 (refused)\nmore"

    results =
      Map.new([pending | extra], fn mutant ->
        {mutant.id, %Result{mutant_id: mutant.id, status: :harness_error, reason: reason}}
      end)

    counts = %{run.summary.counts | pending: 0, harness_error: n, mutants: 5 + n}
    failures = Enum.reject(run.summary.failures, &(&1.rule == :incomplete))
    summary = %{run.summary | verdict: :error, exit_code: 3, counts: counts, failures: failures}

    %{
      run
      | mutants: run.mutants ++ extra,
        results: Map.merge(run.results, results),
        summary: summary
    }
  end

  @doc """
  `run/1` with `n` invalid mutants (HOL-382): its pending mutant, and `n - 1` more like it,
  that the build could not include (`compile_error`). The compiler rejected each, with a
  one-line error, but for the last `limits` (an option, default 0): a mutant in a macro
  body, which the build cannot include by design (`limit_reason/0`). They are counted,
  not scored. With no mutant left pending the run fails, by its `changed` rule alone.
  """
  @spec invalid_run(pos_integer(), keyword()) :: Run.t()
  def invalid_run(n \\ 1, opts \\ []) do
    {limits, opts} = Keyword.pop(opts, :limits, 0)
    run = run(opts)
    [_, _, _, _, _, pending] = run.mutants

    extra =
      for k <- 2..n//1,
          do: %{pending | id: "Client.retry/2:integer:#{k}0000c#{k}", key: "invalid-#{k}"}

    reason = "compile error: lib/demo/client.ex:119: unsupported option :juggernaut given to for"
    {rejected, limited} = Enum.split([pending | extra], n - limits)
    reasons = Enum.map(rejected, &{&1, reason}) ++ Enum.map(limited, &{&1, limit_reason()})

    results =
      Map.new(reasons, fn {mutant, reason} ->
        {mutant.id, %Result{mutant_id: mutant.id, status: :compile_error, reason: reason}}
      end)

    counts = %{run.summary.counts | pending: 0, compile_error: n, mutants: 5 + n}
    failures = Enum.reject(run.summary.failures, &(&1.rule == :incomplete))
    summary = %{run.summary | verdict: :fail, counts: counts, failures: failures}

    %{
      run
      | mutants: run.mutants ++ extra,
        results: Map.merge(run.results, results),
        summary: summary
    }
  end

  @doc "The reason the build gives a mutant in a macro body: a known limit, not a bug."
  @spec limit_reason() :: String.t()
  def limit_reason,
    do: "a mutant in a macro body runs at compile time, so no run-time switch can turn it on"

  @doc """
  `run/0` with three mutants left unproven instead of pending: the pending one in
  `lib/demo/client.ex` and two more in the core file `lib/demo/grant.ex` (copies of its
  relational mutant), each with a compile-budget reason naming its function. The core
  file fails the `unproven` rule, as it does by default.
  """
  @spec unproven_run(keyword()) :: Run.t()
  def unproven_run(opts \\ []) do
    run = run(opts)
    [relational, _, _, _, _, pending] = run.mutants

    extra =
      for k <- 1..2,
          do: %{relational | id: "Grant.check/2:relational:#{k}0000b#{k}", key: "grant-#{k}"}

    results =
      Map.new([pending | extra], fn mutant ->
        reason =
          "poison isolation stopped after 32 compiles of the function's mutants " <>
            "(#{Mutant.mfa(mutant)}'s bisect budget): compile error: " <>
            "#{mutant.file}:7: undefined variable \"o\"\nmore"

        {mutant.id,
         %Result{mutant_id: mutant.id, status: :unproven, reason: reason, origin: :build}}
      end)

    counts = %{run.summary.counts | pending: 0, mutants: 8} |> Map.put(:unproven, 3)
    # The core file with unproven mutants fails the unproven rule (the default, HOL-182).
    unproven = %{
      rule: :unproven,
      file: "lib/demo/grant.ex",
      mutant_id: nil,
      score: nil,
      threshold: nil
    }

    failures = Enum.reject(run.summary.failures, &(&1.rule == :incomplete)) ++ [unproven]
    summary = %{run.summary | verdict: :fail, exit_code: 1, counts: counts, failures: failures}

    %{
      run
      | mutants: run.mutants ++ extra,
        results: Map.merge(run.results, results),
        summary: summary
    }
  end

  @doc """
  `unproven_run/1` with one more mutant, a copy of its unproven one in
  `lib/demo/client.ex`, that the build could not include: a run that ends with unproven
  and invalid mutants both.
  """
  @spec unproven_and_invalid_run(keyword()) :: Run.t()
  def unproven_and_invalid_run(opts \\ []) do
    run = unproven_run(opts)
    [_, _, _, _, _, pending | _] = run.mutants
    invalid = %{pending | id: "Client.retry/2:integer:90000c9", key: "invalid-9"}

    result = %Result{
      mutant_id: invalid.id,
      status: :compile_error,
      reason: "compile error: lib/demo/client.ex:119: unsupported option :juggernaut given to for"
    }

    counts = %{run.summary.counts | compile_error: 1, mutants: run.summary.counts.mutants + 1}

    %{
      run
      | mutants: run.mutants ++ [invalid],
        results: Map.put(run.results, invalid.id, result),
        summary: %{run.summary | counts: counts}
    }
  end

  @doc """
  `unproven_run/1` with one of its unproven mutants (in `lib/demo/client.ex`) a harness
  error instead: a run that ends with both.
  """
  @spec harness_and_unproven_run(keyword()) :: Run.t()
  def harness_and_unproven_run(opts \\ []) do
    run = unproven_run(opts)
    id = "Client.retry/2:integer:77ab012"
    %Result{} = unproven = run.results[id]
    result = %{unproven | status: :harness_error, reason: "worker died", origin: nil}
    counts = %{run.summary.counts | unproven: 2} |> Map.put(:harness_error, 1)

    %{
      run
      | results: Map.put(run.results, id, result),
        summary: %{run.summary | verdict: :error, exit_code: 3, counts: counts}
    }
  end

  @doc """
  A later run of the same code as `run/0`, for comparisons: the core relational kill now
  survives (the blocking class; its test now passes), the backoff survivor is killed by an
  exception in its client test (the recorded killer), the boolean timeout kill now comes
  only from an integration test, the pending mutant is gone, a new mutant appears, every phase took half as long, a `sync` phase was added, and
  the wall time is 20 s.
  """
  @spec later_run() :: Run.t()
  def later_run do
    a = run()
    [relational, boolean, backoff, retry, log, _pending] = a.mutants

    added = %{
      backoff
      | id: "Client.backoff/1:integer:9999999",
        key: "new-key",
        replacement: "11"
    }

    results =
      a.results
      |> Map.update!(
        relational.id,
        &%{
          &1
          | status: :survived,
            kill_kind: nil,
            test_lane: nil,
            killed_by: nil,
            control: nil,
            tests: Enum.map(&1.tests, fn t -> %{t | outcome: :passed} end),
            duration_ms: 25
        }
      )
      |> Map.update!(boolean.id, &%{&1 | test_lane: :integration})
      |> Map.update!(backoff.id, fn r ->
        killer = %{hd(r.tests) | outcome: :failed, duration_ms: 9}

        %{
          r
          | status: :killed,
            kill_kind: :exception,
            test_lane: :unit,
            tests: [killer],
            killed_by: killer,
            nearest_miss: nil,
            duration_ms: 12
        }
      end)
      |> Map.put(added.id, %Result{
        mutant_id: added.id,
        status: :survived,
        selection: :tests,
        duration_ms: 5
      })

    phases =
      Enum.map(a.phases, fn %Phase{} = p -> %{p | duration_ms: div(p.duration_ms, 2)} end) ++
        [%Phase{name: :sync, started_ms: 0, duration_ms: 7}]

    run(
      id: "20261124T090000Z-0b0b",
      started_at: ~U[2026-11-24 09:00:00.000Z],
      finished_at: ~U[2026-11-24 09:00:20.000Z],
      mutants: [relational, boolean, backoff, retry, log, added],
      results: results,
      phases: phases,
      summary: %{a.summary | wall_ms: 20_000}
    )
  end

  @doc """
  `run/0` with its core relational mutant run by two tests a `for` loop defines on one
  line (`test/demo/loop_test.exs:10`, so one id): `refuses a` passed, `refuses b` killed it.
  """
  @spec loop_run() :: Run.t()
  def loop_run do
    a = run()
    [relational | _] = a.mutants
    refuses_a = test_ref("loop", 10, name: :"test refuses a", outcome: :passed)
    refuses_b = test_ref("loop", 10, name: :"test refuses b", outcome: :failed)

    result = %{
      a.results[relational.id]
      | tests: [refuses_a, refuses_b],
        killed_by: refuses_b
    }

    %{a | results: Map.put(a.results, relational.id, result)}
  end

  @doc """
  A passing run (exit 0): `run/1`'s two core mutants of `lib/demo/grant.ex`, both killed,
  in an inner-lane `--files` run over that file alone, which wrote the cache.
  """
  @spec pass_run(keyword()) :: Run.t()
  def pass_run(opts \\ []) do
    a = run()
    [relational, boolean | _] = a.mutants

    counts = %{
      a.summary.counts
      | mutants: 2,
        survived: 0,
        no_coverage: 0,
        ignored: 0,
        pending: 0
    }

    summary = %{
      a.summary
      | verdict: :pass,
        exit_code: 0,
        counts: counts,
        score: %{run: 100.0, core: 100.0, files: %{"lib/demo/grant.ex" => 100.0}},
        failures: [],
        new_ignores: [],
        new_ignores_since: %{
          "commit" => "1a2b3c4",
          "basis" => "run",
          "run_id" => "20261122T090000Z-0b0b"
        },
        cache_written: %{written: true, entries: 2, reason: nil}
    }

    run(
      Keyword.merge(
        [
          id: "20261123T160000Z-0c0c",
          lane: :inner,
          scope: %{kind: :files, ref: nil, files: ["lib/demo/grant.ex"], core: true},
          dirty?: false,
          mutants: [relational, boolean],
          results: Map.take(a.results, [relational.id, boolean.id]),
          summary: summary
        ],
        opts
      )
    )
  end

  @doc """
  `run/1` in a `changed` scope that followed changed tests by name (HOL-299): one by its
  conventional source file, one by nothing. Only the `changed` scope follows tests. Its
  scope also names an index it moved aside (HOL-320).
  """
  @spec followed_run(keyword()) :: Run.t()
  def followed_run(opts \\ []) do
    run(
      Keyword.merge(
        [
          scope: %{
            kind: :changed,
            ref: "main",
            files: ["lib/demo/grant.ex", "lib/demo/client.ex"],
            core: false,
            followed_by_name: [
              %{test: "test/demo/grant_test.exs", sources: ["lib/demo/grant.ex"]},
              %{test: "test/demo/gone_test.exs", sources: []}
            ],
            index_moved_aside: "/p/_build/juggernaut-old-20261207T080000Z/coverage/index.etf"
          }
        ],
        opts
      )
    )
  end

  @doc """
  A release run whose documents carry every value the agent output schema lists
  (`guides/agent-output.md`, HOL-205): each status, kill kind, selection, control and test
  lane; a harness error of each category, the control's with a failure (failing tests,
  their output, the tests running at its deadline); ignores of each scope; each operator
  category and position; tests of each outcome; every phase; boot clocks and signals;
  triage claims in each state; a weakening; a cache miss of each kind; and every rule
  failed. Exit 3. Render it with `rich_options/0`.
  """
  @spec rich_run(keyword()) :: Run.t()
  def rich_run(opts \\ []) do
    a = run()
    [_relational, _boolean, backoff | _] = a.mutants
    client = test_ref("client", 88)

    extra =
      for {n, line, fields, result} <- rich_mutants(client) do
        mutant =
          struct!(
            backoff,
            [
              id: "Client.backoff/1:#{fields[:operator] || :integer}:aa000#{n}#{n}",
              key: "rich-#{n}",
              location: %{start: {line, 5}, end: {line, 7}}
            ] ++ fields
          )

        {mutant, struct!(Result, [mutant_id: mutant.id] ++ result)}
      end

    {mutants, results} = Enum.unzip(extra)

    run(
      Keyword.merge(
        [
          id: "20261125T120000Z-0d0d",
          lane: :release,
          scope: %{
            kind: :since,
            ref: "v0.5.2",
            files: ["lib/demo/grant.ex", "lib/demo/client.ex"],
            core: true,
            unscored_core: ["lib/demo/shape.ex"],
            widened: %{by: ["config/config.exs"], core: true}
          },
          phases:
            Phase.names()
            |> Enum.with_index()
            |> Enum.map(fn {name, i} ->
              %Phase{name: name, started_ms: i * 100, duration_ms: 90}
            end),
          mutants: a.mutants ++ mutants,
          results: Map.merge(a.results, Map.new(results, &{&1.mutant_id, &1})),
          summary: rich_summary(a.summary)
        ],
        opts
      )
    )
  end

  @doc "The view options `rich_run/1` is rendered with: timeouts survive, `per: :run`."
  @spec rich_options() :: keyword()
  def rich_options do
    [
      sources: sources(),
      test_files: test_files(),
      timeouts: :survived,
      thresholds: [core: 100, changed: 80, per: :run]
    ]
  end

  # {n, line, mutant fields, result fields} of each mutant `rich_run/1` adds.
  defp rich_mutants(client) do
    killer = %{client | outcome: :failed}
    excluded = test_ref("client", 90, outcome: :excluded, duration_ms: nil)
    skipped = test_ref("client", 92, outcome: :skipped)
    boots = [%{project: 10, setup: 20, start: 30, tests: 40, ready: 50}]
    control = "test fails without the mutant: test/demo/client_test.exs:88"

    failure = %{
      "status" => "timeout",
      "message" => "the control passed its deadline while running test/demo/client_test.exs:90",
      "tests" => ["test/demo/client_test.exs:88"],
      "failures" => [
        %{
          "test" => "test/demo/client_test.exs:88",
          "message" => "Assertion with == failed",
          "output" => "retrying\n"
        }
      ],
      "running" => ["test/demo/client_test.exs:90"]
    }

    harness = fn reason -> [status: :harness_error, reason: reason, selection: :tests] end

    [
      {1, 104, [operator: :call, category: :call, position: :pattern],
       [
         status: :killed,
         kill_kind: :exception,
         test_lane: :unit,
         selection: :suite,
         verified: true,
         tests: [killer, excluded, skipped],
         killed_by: killer,
         control: :recovered,
         worker: :boot,
         boots: boots,
         signals: ["SIGKILL"],
         duration_ms: 40
       ]},
      {2, 105, [operator: :condition, category: :condition, position: :guard],
       [
         status: :killed,
         kill_kind: :crash,
         selection: :warm_first,
         control: :skipped,
         worker: 1
       ]},
      {3, 107, [operator: :pattern, category: :pattern],
       [status: :killed, kill_kind: :boot, selection: :boot, worker: :boot]},
      {4, 108, [operator: :clause, category: :clause],
       [
         status: :killed,
         kill_kind: :assertion,
         selection: :reconfirm,
         tests: [killer],
         killed_by: killer
       ]},
      {5, 118, [operator: :otp, category: :otp],
       [status: :equivalent, reason: "triage: the delay is never read"]},
      {6, 119, [],
       [status: :compile_error, reason: "compile error: lib/demo/client.ex:119: undefined"]},
      {7, 121, [],
       [status: :unproven, reason: "poison isolation stopped after 32 compiles", origin: :build]},
      {8, 123, [], harness.("FATAL 53300 (too_many_connections)")},
      {9, 124, [],
       harness.("the sandbox lost 1 files the workers boot from by the end of x's job")},
      {10, 128, [], harness.("no worker left to run the job")},
      {11, 129, [],
       harness.(control <> "; " <> failure["message"]) ++
         [control: :failed, control_failure: failure, tests: [killer]]},
      {12, 130, [], harness.("something else")},
      {13, 105,
       [
         ignore: %{
           prefix: "juggernaut:ignore",
           scope: :region,
           filter: nil,
           reason: nil,
           line: 103
         }
       ], [status: :ignored, reason: "in an ignored region"]},
      {14, 106,
       [
         ignore: %{
           prefix: "juggernaut:ignore",
           scope: :file,
           filter: ["integer"],
           reason: "generated",
           line: 1
         }
       ], [status: :ignored, reason: "generated"]},
      {15, 131, [],
       [
         status: :unproven,
         reason: "the worker died by SIGKILL twice, the second time on a fresh worker",
         signals: ["SIGKILL", "SIGKILL"],
         origin: :signal
       ]},
      {16, 132, [], [status: :unproven, reason: "timed out twice", origin: :timeout]}
    ]
  end

  defp rich_summary(summary) do
    %{
      summary
      | verdict: :error,
        exit_code: 3,
        advisory?: true,
        timeouts: :survived,
        counts:
          %{
            summary.counts
            | mutants: 22,
              killed: 6,
              ignored: 3,
              equivalent: 1,
              compile_error: 1,
              harness_error: 5
          }
          |> Map.put(:unproven, 3),
        kill_kinds: %{assertion: 2, exception: 1, timeout: 1, crash: 1, boot: 1},
        failures: [
          %{
            rule: :core,
            file: nil,
            mutant_id: "Grant.check/2:boolean:91aa0e2",
            score: 50.0,
            threshold: 100
          },
          %{rule: :changed, file: nil, mutant_id: nil, score: 60.0, threshold: 80},
          %{
            rule: :no_coverage,
            file: "lib/demo/client.ex",
            mutant_id: "Client.retry/2:return_value:5c2d7e1",
            score: nil,
            threshold: nil
          },
          %{rule: :incomplete, file: nil, mutant_id: nil, score: nil, threshold: nil},
          %{rule: :empty, file: "lib/demo/shape.ex", mutant_id: nil, score: nil, threshold: nil},
          %{rule: :base, file: nil, mutant_id: nil, score: nil, threshold: nil}
        ],
        triage_claims:
          for {id, state, acked} <- [
                {"Client.backoff/1:otp:aa00055", "applies", true},
                {"Client.backoff/1:condition:aa00022", "unacked", false},
                {"Client.backoff/1:pattern:aa00033", "lapsed", true}
              ] do
            %{
              "id" => id,
              "core" => state == "unacked",
              "acked" => acked,
              "state" => state,
              "reason" => "the delay is never read",
              "by" => if(acked, do: "person:sam")
            }
          end,
        weakening: [
          %{
            "kind" => "assertion_removed",
            "file" => "test/demo/client_test.exs",
            "detail" => "line 88",
            "commit" => "84d4297"
          }
        ],
        reused: %{
          results: 1,
          recorded_ms: 3020,
          miss: %{
            globals: "the lock file changed: mix.lock",
            mutants: %{new: 1, code: 1, tests: 1, coverage: 1, weakened: 1, boot: 1},
            unkeyed: ["../shared"]
          },
          verify: %{verified: 1, remeasured: 1, failed: 1, errors: 1}
        },
        cache_written: %{written: true, entries: 14, reason: nil},
        signal_deaths: %{"SIGKILL" => 2}
    }
  end

  @doc "A test reference in `test/demo/<name>_test.exs`."
  @spec test_ref(String.t(), pos_integer(), keyword()) :: TestRef.t()
  def test_ref(file_stem, line, opts \\ []) do
    file = "test/demo/#{file_stem}_test.exs"

    struct!(
      TestRef,
      Keyword.merge(
        [
          id: "#{file}:#{line}",
          module: Module.concat([Demo, Macro.camelize(file_stem) <> "Test"]),
          name: :"test case at line #{line}",
          file: file,
          line: line,
          duration_ms: 14,
          outcome: :passed
        ],
        opts
      )
    )
  end

  @doc """
  The original source of the two files `run/1` mutates, with each mutant's original text
  at its fixture location, for excerpts and the MTE export.
  """
  @spec sources() :: %{String.t() => String.t()}
  def sources do
    %{
      "lib/demo/grant.ex" =>
        source("Demo.Grant", 47, %{
          38 => ~s(  @doc "Whether `a` may act on `b`."),
          39 => "  def check(a, b) do",
          40 => "    # a must strictly exceed b",
          41 => "    a > b and",
          42 => "      b >= 0 and",
          43 => "      a < 1_000 and",
          44 => "    true",
          45 => "  end"
        }),
      "lib/demo/client.ex" =>
        source("Demo.Client", 133, %{
          103 => "  # Caps the delay at ten doublings.",
          104 => "  defp backoff(attempt) do",
          105 => "    cap =",
          106 => "    10",
          107 => "    Integer.pow(2, min(attempt, cap)) * 100",
          108 => "  end",
          118 => "  def retry(fun, attempts) do",
          119 => "    case fun.() do",
          120 => "    {:ok, value} -> {:ok, value}",
          121 => "      {:error, _} when attempts > 0 -> retry(fun, attempts - 1)",
          122 => "    3 = attempts",
          123 => "    end",
          124 => "  end",
          128 => "  defp log(attempt) do",
          129 => "    # mutare:ignore[string] log text",
          130 => ~s(    "retrying"),
          131 => "  end"
        })
    }
  end

  @doc """
  The events of `run` as the runner would report them, `{t_ms, event}` in order
  (`Juggernaut.View.Stream`): start, phases, plan, workers, every mutant, a recycle, a
  warning and the finish. Pending mutants never ran, so they have no event.
  """
  @spec events(Run.t()) :: [{non_neg_integer(), Juggernaut.View.Stream.event()}]
  def events(run \\ run()) do
    phase_events =
      Enum.flat_map(run.phases, fn phase ->
        [
          {phase.started_ms, {:phase_started, phase.name}},
          {phase.started_ms + phase.duration_ms, {:phase_finished, phase}}
        ]
      end)

    workers =
      for worker <- 1..run.workers,
          do: {5_942, {:worker, %{worker: worker, state: :up, reason: nil, duration_ms: 2_600}}}

    mutants =
      run.mutants
      |> Enum.reject(&(run.results[&1.id].status == :pending))
      |> Enum.with_index()
      |> Enum.map(fn {mutant, index} ->
        {16_000 + index * 4_000, {:mutant, mutant, run.results[mutant.id]}}
      end)

    others = [
      {222,
       {:plan,
        %{
          mutants: length(run.mutants),
          by_file: run.mutants |> Enum.frequencies_by(& &1.file),
          ignored: 1
        }}},
      {9_000, {:reuse, %{reused: 1, recorded_ms: 3_020}}},
      {30_100,
       {:worker,
        %{worker: 2, state: :recycled, reason: "registered names drifted", duration_ms: nil}}},
      {30_200,
       {:warning,
        %{
          code: :ignore_unused,
          message: "mutare:ignore[integer] suppresses nothing",
          file: "lib/demo/client.ex",
          line: 140
        }}}
    ]

    started = [{0, {:run_started, run}}]
    finished = [{run.summary.wall_ms, {:run_finished, run}}]

    started ++
      Enum.sort_by(phase_events ++ workers ++ mutants ++ others, &elem(&1, 0)) ++ finished
  end

  @doc "The test files that exist next to `sources/0`."
  @spec test_files() :: [String.t()]
  def test_files, do: ["test/demo/client_test.exs", "test/demo/grant_test.exs"]

  defp source(module, last, lines) do
    body =
      Enum.map(1..last, fn
        1 -> "defmodule #{module} do"
        ^last -> "end"
        n -> Map.get(lines, n, "")
      end)

    Enum.join(body, "\n") <> "\n"
  end

  defp phases do
    [
      %Phase{name: :config, started_ms: 0, duration_ms: 12},
      %Phase{name: :plan, started_ms: 12, duration_ms: 210},
      %Phase{name: :compile, started_ms: 222, duration_ms: 3120},
      %Phase{name: :pool_boot, started_ms: 3342, duration_ms: 2600},
      %Phase{name: :probe, started_ms: 5942, duration_ms: 9800},
      %Phase{name: :mutants, started_ms: 15_742, duration_ms: 24_900},
      %Phase{name: :report, started_ms: 40_642, duration_ms: 60}
    ]
  end

  defp mutants do
    [
      mutant("Grant.check/2:relational:4be1c09", "lib/demo/grant.ex", Demo.Grant, {:check, 2},
        operator: :relational,
        variant: ">=",
        category: :operator,
        line: 41,
        original: "a > b",
        replacement: "a >= b",
        core?: true
      ),
      mutant("Grant.check/2:boolean:91aa0e2", "lib/demo/grant.ex", Demo.Grant, {:check, 2},
        operator: :boolean,
        variant: "negate",
        category: :literal,
        line: 44,
        original: "true",
        replacement: "false",
        core?: true
      ),
      mutant("Client.backoff/1:integer:0a91c3e", "lib/demo/client.ex", Demo.Client, {:backoff, 1},
        operator: :integer,
        variant: "pred",
        category: :literal,
        line: 106,
        original: "10",
        replacement: "9"
      ),
      mutant(
        "Client.retry/2:return_value:5c2d7e1",
        "lib/demo/client.ex",
        Demo.Client,
        {:retry, 2},
        operator: :return_value,
        variant: "empty",
        category: :function,
        line: 120,
        original: "{:ok, value}",
        replacement: "nil"
      ),
      mutant("Client.log/1:string:e3f40b2", "lib/demo/client.ex", Demo.Client, {:log, 1},
        operator: :string,
        variant: "empty",
        category: :literal,
        line: 130,
        original: ~s("retrying"),
        replacement: ~s(""),
        ignore: %{
          prefix: "mutare:ignore",
          scope: :line,
          filter: ["string"],
          reason: "log text",
          line: 130
        }
      ),
      mutant("Client.retry/2:integer:77ab012", "lib/demo/client.ex", Demo.Client, {:retry, 2},
        operator: :integer,
        variant: "zero",
        category: :literal,
        line: 122,
        original: "3",
        replacement: "0"
      )
    ]
  end

  defp mutant(id, file, module, {fun, arity} = function, opts) do
    line = Keyword.fetch!(opts, :line)
    hash = id |> String.split(":") |> List.last()

    %Mutant{
      id: id,
      key:
        "#{inspect(module)}|#{fun}/#{arity}|c0|p0.1|#{opts[:operator]}:#{opts[:variant]}|r#{hash}00000",
      switch: nil,
      file: file,
      module: module,
      function: function,
      clause: 0,
      path: [0, 1],
      operator: opts[:operator],
      variant: opts[:variant],
      category: opts[:category],
      position: :runtime,
      location: %{start: {line, 5}, end: {line, 5 + String.length(opts[:original])}},
      original: opts[:original],
      replacement: opts[:replacement],
      diff: "@@ -#{line} +#{line} @@\n-#{opts[:original]}\n+#{opts[:replacement]}\n",
      core?: Keyword.get(opts, :core?, false),
      ignore: opts[:ignore]
    }
  end

  defp results do
    grant = test_ref("grant", 12)
    client = test_ref("client", 88)

    [
      %Result{
        mutant_id: "Grant.check/2:relational:4be1c09",
        status: :killed,
        kill_kind: :assertion,
        test_lane: :integration,
        selection: :tests,
        tests: [%{grant | outcome: :failed}],
        killed_by: %{grant | outcome: :failed},
        duration_ms: 31,
        worker: 1,
        control: :passed
      },
      %Result{
        mutant_id: "Grant.check/2:boolean:91aa0e2",
        status: :killed,
        kill_kind: :timeout,
        test_lane: :unit,
        selection: :file,
        tests: [%{grant | outcome: :failed, duration_ms: 1000}],
        killed_by: %{grant | outcome: :failed, duration_ms: 1000},
        duration_ms: 3020,
        worker: 2,
        reused_from: "20261122T090000Z-0001",
        control: :passed
      },
      %Result{
        mutant_id: "Client.backoff/1:integer:0a91c3e",
        status: :survived,
        selection: :tests,
        tests: [client],
        nearest_miss: %{test: client.id, site_hits: 3},
        duration_ms: 18,
        worker: 3
      },
      %Result{
        mutant_id: "Client.retry/2:return_value:5c2d7e1",
        status: :no_coverage,
        selection: :none
      },
      %Result{
        mutant_id: "Client.log/1:string:e3f40b2",
        status: :ignored,
        reason: "log text"
      },
      %Result{mutant_id: "Client.retry/2:integer:77ab012", status: :pending}
    ]
  end

  defp summary do
    %Summary{
      verdict: :incomplete,
      exit_code: 1,
      counts: %{
        mutants: 6,
        killed: 2,
        survived: 1,
        no_coverage: 1,
        timeout: 1,
        ignored: 1,
        equivalent: 0,
        compile_error: 0,
        harness_error: 0,
        pending: 1,
        reused: 1,
        integration_only: 1
      },
      kill_kinds: %{assertion: 1, exception: 0, timeout: 1, crash: 0, boot: 0},
      score: %{
        run: 50.0,
        core: 100.0,
        files: %{"lib/demo/grant.ex" => 100.0, "lib/demo/client.ex" => 0.0}
      },
      failures: [
        %{rule: :changed, file: "lib/demo/client.ex", mutant_id: nil, score: 0.0, threshold: 80},
        %{rule: :incomplete, file: nil, mutant_id: nil, score: nil, threshold: nil}
      ],
      new_ignores: [
        %{
          "file" => "lib/demo/client.ex",
          "line" => 130,
          "prefix" => "mutare:ignore",
          "filter" => ["string"],
          "reason" => "log text"
        }
      ],
      new_ignores_since: %{"commit" => "1a2b3c4", "basis" => "base", "run_id" => nil},
      triage_claims: [],
      reused: %{
        results: 1,
        recorded_ms: 3020,
        miss: %{globals: nil, mutants: %{new: 3, code: 1}, unkeyed: []}
      },
      cache_written: %{
        written: false,
        entries: 0,
        reason:
          "the tree was not clean when the run started: uncommitted changes in lib/demo/client.ex"
      },
      wall_ms: 41_230
    }
  end
end
