# Agent output

`--format agent` (or `JUGGERNAUT_FORMAT=agent`) makes every task write one compact JSON
document to stdout and nothing else there; progress and warnings go to stderr. It is
meant for coding agents and scripts: everything needed to act on a survivor is in the
document, and nothing is cut without saying so.

The document is format 1. Its keys keep the order shown here, and within format 1 a key
is never renamed or removed; new keys may be added, so read the keys you need and ignore
the rest. Strings are UTF-8 (invalid bytes are replaced with U+FFFD).

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | The gate passed, or a read-only task succeeded. |
| 1 | The gate failed, or the run is incomplete (`--fail-fast`, `--budget` or `--max-mutants` left mutants unrun, or mutants left `unproven` by deaths by signal could fail it). |
| 2 | Usage or configuration error. Nothing was scored. |
| 3 | Infrastructure or harness error. Never a verdict about your tests. |

When several apply, the precedence is 2, then 3, then 1, then 0: a run with any harness
error exits 3 even when mutants survived, and its survivors are still reported. In every
format, and with `--stream`, such a run ends with lines on stderr that name each mutant
that hit a harness error (the first ten; `not_scored` lists all) with its reason, then the
survivors' counts and whether the thresholds fail on them too.

## A run (`mix juggernaut`)

```json
{
  "format": 1,
  "kind": "run",
  "summary": {
    "run_id": "20261123T150102Z-7f3a",
    "verdict": "fail",
    "exit_code": 1,
    "advisory": false,
    "error": null,
    "lane": "gate",
    "scope": {"kind": "changed", "base": "main", "files": 3, "core": false},
    "commit": "84d4297",
    "dirty": true,
    "seed": 412093,
    "counts": {"mutants": 412, "killed": 380, "survived": 9, "no_coverage": 1,
               "timeout": 2, "ignored": 18, "equivalent": 1, "compile_error": 1,
               "unproven": 0, "harness_error": 0, "pending": 0, "reused": 120,
               "integration_only": 3},
    "kill_kinds": {"assertion": 301, "exception": 70, "timeout": 2, "crash": 1, "boot": 8},
    "signal_deaths": {},
    "score": {"run": 97.4, "core": 100.0, "files": {"lib/my_app/client.ex": 83.8}},
    "thresholds": {"core": 100, "changed": 80, "per": "file"},
    "failures": [{"rule": "changed", "file": "lib/my_app/client.ex", "mutant_id": null,
                  "score": 78.0, "threshold": 80}],
    "new_ignores": [{"file": "lib/x.ex", "filter": ["integer:zero"], "line": 12,
                     "prefix": "juggernaut:ignore", "reason": "retry count"}],
    "triage_claims": [{"id": "Grant.check/2:relational:4be1c09", "core": true,
                       "acked": false, "state": "unacked", "reason": "...", "by": "agent:x"}],
    "weakening": [],
    "durations_ms": {"wall": 41230, "phases": {"plan": 210, "sync": 95, "compile": 3120,
                     "pool_boot": 2600, "probe": 9800, "mutants": 24900, "report": 60}},
    "reused": {"results": 120, "recorded_ms": 51200,
               "basis": "recorded durations of the reused results",
               "miss": {"globals": null, "mutants": {"new": 40, "code": 12}, "unkeyed": []}},
    "cache_written": {"written": false, "entries": 0,
                      "reason": "the tree was not clean when the run started: uncommitted changes in lib/my_app/client.ex"},
    "recycles": 0
  },
  "survivors": [
    {
      "id": "Client.backoff/1:integer:0a91c3e",
      "status": "survived",
      "core": false,
      "file": "lib/my_app/client.ex",
      "line": 106,
      "column": 22,
      "function": "MyApp.Client.backoff/1",
      "operator": "integer",
      "variant": "pred",
      "diff": "@@ -106 +106 @@\n-    min(attempt, 10)\n+    min(attempt, 9)\n",
      "excerpt": {"start_line": 104, "lines": ["  defp backoff(attempt) do", "..."]},
      "selection": "tests",
      "selection_reason": null,
      "tests_ran": [{"id": "test/my_app/client_test.exs:88",
                     "name": "test backoff caps at a minute", "ms": 14, "passed": true}],
      "nearest_miss": {"test": "test/my_app/client_test.exs:88", "site_hits": 3},
      "suggested_test_file": "test/my_app/client_test.exs",
      "verify": "mix juggernaut.check 0a91c3e --format agent"
    }
  ],
  "not_scored": [],
  "integration_only": [],
  "page": {"page": 1, "per_page": 20, "total": 10, "more": 0, "next": null}
}
```

### `summary`

- `scope` is the scope asked for: `kind` (`changed`, `since`, `files` or `full`), `base`
  (the ref of `changed` and `since`), `files` (how many files have mutants), `core`
  (`true` when `--core` added the decision core) and `unmatched_core`: the `core` patterns
  that name no source file, so the code they mean is held to the `changed` threshold, not
  the core one (`[]` when every pattern names one; each run also warns of them on stderr
  and in the stream). `widened` is `null`, or for a `changed` scope that a change to test
  support, config, `mix.exs`, `mix.lock`, `.juggernaut.exs` or `.gates.exs` widened,
  `{"by": [files], "core": true}`: those files changed, so the core was added. With
  `"core": false` there was no core file to add, so the run tested nothing more for that
  change, and a pass says nothing about it: run `--full`.
- `verdict` is `pass`, `fail`, `incomplete` or `error`, and `exit_code` the code the task
  exits with. `advisory` is `true` for the `inner` lane: a fast, partial check meant for the edit loop, not a gate (its exit codes are the same).
- `error` is `null`, or for a run that ends with harness errors (exit 3) their `category`,
  whether a `retry` can help and a `message` (see [Errors](#errors)).
- `counts` holds every status, plus `reused` (results taken from the cache) and
  `integration_only` (kills only an integration test made; they count in `killed` too).
- `kill_kinds` splits the kills: `assertion`, `exception`, `timeout`, `crash` (the test
  process or the VM died) and `boot` (the application failed to start with the mutant).
- `signal_deaths` counts the worker deaths by a signal while a mutant was on, by signal
  (`{"SIGKILL": 2}`), most first; `{}` when there were none. Such a mutant runs once more
  on a fresh worker. Dying by a signal again, a fault (`SIGSEGV`, `SIGABRT`, ...) is a
  `crash` kill whose reason names the signal, and a signal from outside the tests
  (`SIGKILL`, `SIGTERM`: the OOM killer, a CI timeout, `pkill`) leaves it `unproven`,
  not scored. Many of them mean the workers ran short of memory or were stopped.
- `score.files` has the score of each file; `failures` lists every rule that failed.
  Each entry always has the five keys `rule` (`core`, `changed`, `no_coverage` or
  `incomplete`), `file`, `mutant_id`, `score` and `threshold`, with `null` where a key
  does not apply. An `incomplete` entry with no `threshold` means mutants were left
  `pending`; one with a `threshold` means a core or changed rule would fail if the
  mutants left `unproven` by deaths by signal had survived: `file` names the file (`null`
  for the run) and `score` the score it would have. Run again, with more memory or
  without what killed the workers, to decide them.
- `new_ignores` are ignore comments that are new in this run, and `triage_claims` the
  equivalence claims that apply (`state` is `applies`, `unacked` or `lapsed`). Both are
  shown to the people who review the run: say so when you add one.
- `weakening` lists tests weakened since a cached result's commit (`kind`, `file`,
  `detail`, `commit`); any finding invalidates the cached results of that commit.
- `durations_ms` are the run's measured phase clocks. `reused.recorded_ms` is what the
  reused results took when they were recorded, not time measured in this run.
- `reused.miss` says why the cache did not answer, `null` when the run did not read it
  (the release lane, `--no-cache`, `cache: false`). `globals` is why nothing was cached
  under this run's inputs, `null` when something was: `"nothing has been cached yet"`; for
  results cached with no record of their inputs (by 0.4 or earlier), `"the cache was written
  before 0.5.0 (...)"`; or what changed since the cache was written, such as
  `"data files changed: personas/chief.md"`, `"priv/ changed: ..."`, `"mix.lock, config/
  or the test support changed"` or `"the configuration changed (...)"`. Any of these
  drops every cached result. `mutants` counts the jobs whose entry did not stand, by
  reason: `new` (no entry), `code` (a function its result rests on changed), `tests` (a
  test file it rests on changed), `coverage` (a survivor now reached by a test outside its
  files), `weakened` (tests weakened since its commit) and `boot` (a boot-set mutant,
  always decided afresh). `unkeyed` names (from the project root) each path dependency
  outside the git repository: no key covers it, so a change to it reuses stale results;
  run with `--lane release` after changing one, and delete `_build/juggernaut/cache` to
  drop the old results (`--no-cache` does not refresh them). The run also warns of each (code
  `path_dep_outside_repository`). Empty in a run whose dependencies are all inside.
  Juggernaut itself, as a path dependency on a checkout, is never named: its code is in
  the config fingerprint, so a change to it drops the cache anyway.
- `cache_written` says what the run left for the next one: `written`, the number of
  `entries`, and the `reason` it wrote none. Results are written only by a gate run that
  started and ended on a clean, committed tree, so the reason names what stopped it: the
  inner lane only reads, the release lane and `--no-cache` neither read nor write,
  `uncommitted changes in ...` (when the run started, or during it), `HEAD moved during the
  run`, `no new result to record`, or `the run ended with an error`. `null` for a run
  recorded before 0.5.0.

### `survivors`

The survivors on this page: mutants that `survived`, those with `no_coverage` (no test
reached them; `tests_ran` is empty) and, under `timeouts: :survived`, kills only by
timeout (`"status": "timeout"`). Core mutants come first, then by file and line.
`timeout` is a status of this list alone: the stream's `mutant` events and the store's
`mutants.ndjson` record the same mutant as `"status": "killed"` with `"kill_kind":
"timeout"` (whatever `timeouts` says, since it decides only the scoring), and the JSON
report (`--format json`) as `Timeout`.

To kill one: read `diff` and `excerpt` (the function's source), look at `tests_ran` (the
tests that ran with the mutant on and still passed) and `nearest_miss` (the test that
executed the mutated code most often), and write a test in `suggested_test_file` that
tells the two versions apart. Then run `verify`: exit 0 means the mutant is now killed.

`selection` says how the job's tests were chosen: `tests` (the tests that reach the
mutated code), `file`, `suite`, `warm_first`, `boot` (a fresh boot of the app),
`reconfirm` or `none`. `selection_reason` explains a selection other than `tests`.

### `not_scored`, `integration_only` and `page`

- `not_scored` lists every mutant that could not be judged (`harness_error`,
  `compile_error`, `unproven`: not decided, with the reason why, or `pending`: left unrun), each with `id`, `status`, `file`, `line`,
  `function`, `operator`, `reason`, `category` and `retry` (see [Errors](#errors);
  `null` but for a harness error), and `control_failure`. It is never paged.
- `control_failure` says why a kill's control failed (category `control`; `null` for
  any other mutant): the control run's `status` (`ok` when its tests ran and failed,
  `timeout` when it passed its deadline, `down` when its worker died), a one-line
  `message`, the failing `tests`, their `failures` (`test`, `message`, and `output`, what
  the test wrote itself), and `running`, the tests it was running at its deadline. The
  reason carries the same message. `mix juggernaut.check` and `mix juggernaut.explain`
  give each mutant's `control_failure` too.
- `integration_only` lists every mutant that only an integration test killed (`id`,
  `core`, `file`, `line`, `function`, `operator`, `variant`, `killed_by`): a change no
  unit test catches. It is never paged.
- `page`: survivors come 20 to a page by default (`--page`, `--per-page`). When `more`
  is not 0, `next` is the command that prints the next page.

## Other documents

Every task that offers `--format agent` writes the same envelope, `{"format": 1, "kind":
...}`:

| Task | `kind` | Contents |
| --- | --- | --- |
| `mix juggernaut --dry-run` | `plan` | the mutants a run would make, by file and operator, and `size`: the mutants that would run, `plan_limit`, whether the plan is `over` it, and an `estimate` [E] of the run's time from the run history (`runs`, `per_mutant_ms`, `fixed_ms`, `wall_ms`, each range with `p50`, `min` and `max`; `null` with no recorded run) |
| `mix juggernaut.check ID...` | `check` | `exit_code`, `error` (as `summary.error`) and `mutants`: each mutant with its status, `kill_kind`, `test_lane`, `killed_by`, `control`, `control_failure`, the tests that ran, `duration_ms`, `verify`, and `survivor` (whether the gate counts it as one) |
| `mix juggernaut.explain ID` | `explain` | `run_id` and `mutant`: the survivor object above plus `key`, `kill_kind`, `test_lane`, `killed_by`, `duration_ms`, `reused_from`, `control`, `reason`, `control_failure`, `ignore` and `triage` |
| `mix juggernaut.survivors` | `survivors` | a recorded run's survivors, grouped and paged |
| `mix juggernaut.history` | `history` | one entry per recorded run |
| `mix juggernaut.profile` | `profile` | where a run's time went |
| `mix juggernaut.compare` | `compare` | two runs, or a run and a report, mutant by mutant |
| `mix juggernaut.advise` | `advise` | mutants by category, test files that behave unlike their lane (`misclassified`), `seams`, warm-safe `declarations`, then `next` (commands an agent may run) and `for_a_person` (commands it must not) |

## Errors

A usage, configuration or infrastructure error is a document of its own, on stdout:

```json
{"format": 1, "kind": "error", "exit_code": 2,
 "error": {"type": "config", "message": "...", "category": "config", "retry": false,
           "file": ".juggernaut.exs"}}
```

`type` is `usage`, `config` (both exit 2) or `infrastructure` (exit 3). `category` names the
cause and `retry` says whether running the same command again, with nothing changed, can
help; any further keys of `error` are details, sorted by name. The message is also printed on stderr as
`error: <message>`, so a caller that keeps only stderr still sees it. With `--output PATH`,
`mix juggernaut` writes the same document to PATH, replacing what an earlier run left there,
so a gate that reads the file rather than stdout sees the error too.

A plan larger than `plan_limit` is a `usage` error whose details are `estimate` (as in the
dry run), `mutants`, `plan_limit` and `top_files` (`file`, `mutants`): narrow the scope,
or ask a person before passing `--size-ok`.

An exit 3 also prints `category: <category>; a retry can help` (or `...; a retry will not
help until the cause is fixed`) on stderr, after the error and its hint. The categories:

| `category` | `retry` | Cause |
| --- | --- | --- |
| `lock` | `true` | another run holds the checkout lock, or is taking it |
| `probe` | `true` for `reason` `timeout`, `worker_down` or `worker_error`, else `false` | the coverage probe failed |
| `baseline` | `true` for a flaky baseline or a worker that timed out or died, else `false` | the tests fail, drift or cannot run with every mutant off |
| `pool` | `true` when a worker did not start or answer in time, `false` when the project failed to boot or workers share an environment or a database | the pool of workers |
| `database` | `true` | the database ran out of connections (`too_many_connections`), wherever it happened |
| `compile` | `false` | the sandbox compile failed outside the mutants |
| `sandbox` | `false` | git cannot list the checkout's files (for a worktree, its gitdir must be reachable), or a file operation was refused (`<caller> refused to touch <path>: <why>`: an empty or relative path, one outside the directory it may touch or reached through a link, or the working directory or above it); as a mutant's harness error, its job (or one beside it) removed or changed files the workers boot from (below) |
| `filesystem` | `false` | a file or directory could not be written (`--output`, the store, the cache) |
| `server` | `true` | the connection to `mix juggernaut.server` dropped, or the server stopped |
| `internal` | `false` | an exception in Juggernaut itself: please report it |
| `usage`, `config` | `false` | exit 2 |

A run that finishes with harness errors (exit 3) is a `run` document, not an error one: its
`summary.error` holds `category`, `retry` and `message` (`null` for any other run), and
each `not_scored` harness error its own `category` and `retry`: `database` and `pool`
(`true`), `control` (`false`: a test fails with every mutant off, so it is flaky or depends
on the order the tests run in; `true` when the control's worker was killed by a signal, as
by the OOM killer, a CI timeout or `pkill`, and the reason names the signal),
`sandbox` (`false`) or `harness_error` (`false`). The
summary's category is the one they share, else `harness_error`, and `retry` is `true` only
when it is for each of them. `mix juggernaut.check` puts the same object at `error` in its
document. Every other format carries it too, so a document kept with `--output` says what
the exit 3 was: `--format json` (the mutation-testing-elements report) has a top-level
`juggernaut` object with `run_id`, `verdict`, `exit_code`, the same `error` (`null` for
any other run), `unmatched_core` and `widened` (as in `scope`), and each `RuntimeError` mutant's `juggernaut` object has its `category`
and `retry`; the human summary has an `Error` row, the markdown document an `**Error:**`
line and the GitHub summary annotation the same row, each with the count and the
`category: ...` line; the stream's `run_finished` event has `error`.

A `sandbox` harness error reads `the sandbox lost N files the workers boot from by the end
of ID's job (its mutant, or a job running beside it, removed them): FILES`, and then how it
ended. The files a worker boots from are `mix.exs`, `mix.lock`, `config/`, the source
`paths` and, under each test path, `test_helper.exs` and `support/`; a file of them that a
job deleted or changed in place counts. The sandbox is checked against its last sync
before every worker boot and recycle and after every job, and what differs is synced
again from the project; the mutant is reported this way and the run goes on (`; they
were put back and the run went on`). The run stops, with the rest `pending`, when they
could not be put back or the same files go again after being put back. Any other file a
test removes (a scratch placeholder such as `test/tmp/.gitkeep`) is put back quietly and
is no error, and so is one gone before the jobs start, as when the coverage probe ran the
test that removes it.

A coverage probe that fails (exit 3) has `phase` `probe`, the `file` and `worker`, and a
`reason`: `tests_failed`, `harness_error`, `timeout`, `worker_down` or `worker_error`.
For `tests_failed`, `tests` lists the failing tests and `failures` the first five with
their failure messages (`test`, `message`, each message cut at 2 000 characters, and
`output`, the last 4 000 bytes of what the test wrote itself, when it wrote anything), and
`hint` says where they ran: the probe runs the tests in the sandbox, a copy of the project
without `.git`, so a test that passes in the checkout but fails there depends on
something the copy lacks (git, a file outside the mirrored paths). For `timeout` (the job
passed its deadline, `timeout_ms` per test in the file), `running` lists the tests the
worker was still running, which the message names too, or their module when no test was
running (it hung in `setup_all` or `on_exit`).

## The event stream

`--stream` writes one JSON object per line as the run goes. Each has `v` (1), `event`,
`run_id` and `t_ms` (milliseconds since the run started) first. The events are
`run_started`, `phase_started`, `phase_finished`, `plan`, `reuse`, `worker`, `mutant`,
`survivor` (the full survivor object, after its `mutant` line), `boot_lane`, `warning`
(`code` `lock_takeover`; `unmatched_core`, a core pattern that names no source file;
`widened_to_core` or `not_widened`, the files that widened a `changed` scope, sent before
any check can stop the run; or `unused_route`, in a full-scope run a `raw_calls` or
`skip_calls` entry that matched no call) and `run_finished`. With `--format agent` the last line is a `report` event holding the
agent document as `document`.

## A loop for agents

1. Set `JUGGERNAUT_FORMAT=agent` and `JUGGERNAUT_ACTOR=agent:<name>`.
2. Run `mix juggernaut --lane inner` after an edit, or keep `mix juggernaut --watch` open.
3. Read `summary` first, then each survivor, write the missing test, and run its
   `verify` command.
4. Follow `page.next` until `page.more` is 0, and read `not_scored`.
5. Run `mix juggernaut.advise --format agent` when runs are slow or survivors sit behind
   `suite`, `file` or `boot` selections.

Scope runs to the decision core and what changed: count the mutants with `--dry-run`
before anything bigger than an edit, and leave `--full` to a person who asks for it.

Exit 3 is never a verdict about your tests: report it rather than change tests for it.
Do not add ignore comments or triage claims to make a gate pass without saying so.
`mix juggernaut.install --agents` writes these instructions into `AGENTS.md` and an agent
skill.
