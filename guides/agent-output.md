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
| 1 | The gate failed (by default a core file with an `unproven` mutant fails it), or the run is incomplete (`--fail-fast`, `--budget` or `--max-mutants` left mutants unrun, or mutants left `unproven` by deaths by signal or by a timeout kill that did not repeat or could not be checked could fail it). |
| 2 | Usage or configuration error. Nothing was scored. |
| 3 | Infrastructure or harness error. Never a verdict about your tests. |
| 143, 131 | Stopped from outside by SIGTERM (`docker stop`, a cancelled CI job, a service manager) or by SIGQUIT. Never a verdict. |

When several apply, the precedence is 2, then 3, then 1, then 0: a run with any harness
error exits 3 even when mutants survived, and its survivors are still reported. In every
format, and with `--stream`, such a run ends with lines on stderr that name each mutant
that hit a harness error (the first ten; `not_scored` lists all) with its reason, then the
survivors' counts and whether the thresholds fail on them too.

Invalid mutants (`invalid_mutants`) never change the exit code: a run exits as it would
without them.

A stopped task prints one line on stderr (`error: mix juggernaut was stopped by SIGTERM
(exit 143, which is never a verdict)`) and releases the checkout lock. A run stopped before
its end prints no document and records no run, so `latest` in the other tasks still means the
run before it, and they [say so](#after-a-run-that-left-no-result). Stopping
a `mix juggernaut` that is attached to a server stops only the client: its line says that
the server may still finish the run, which the server then records as any other, or
that it still waited for its run to start, which the server then drops. A process
killed outright (SIGKILL, the OOM killer) exits 137 and prints nothing.

### After a run that left no result

A run is recorded only when it ends by itself. When the latest one was killed, or crashed,
every task that reads the latest run (`survivors`, `explain`, `report`, `check`, `triage`,
`profile`, `compare` and `advise`, with `latest~N` too) reads an older one, and says so on
stderr in every format:

```text
warning: the latest run, 20261124T090000Z-0b0b (started 2026-11-24T09:00:00Z), was stopped or crashed before its end and left no result; used here is run 20261123T150102Z-7f3a, from before it
```

The agent documents of `survivors`, `explain` and `check`, and the `juggernaut` object of
`check --format json`, then also hold it as `unfinished_run`, a key that is absent otherwise:

```json
"unfinished_run": {"run_id": "20261124T090000Z-0b0b", "started_at": "2026-11-24T09:00:00Z", "state": "stopped"}
```

`state` is `unknown` when the run may also still be running: it goes on, or it was killed in
another container less than two minutes ago. The page of `report` says it above every tab. A
run you name by its id is shown without a warning. Not covered: a run stopped before it took
the checkout lock (while Mix compiles, or while it reads the checkout), one that still waited
in a server's queue, and one of Juggernaut 0.6.0 or older.

### Stopping a run

**Stop a run with SIGTERM, not SIGINT.** Erlang gives a program no way to handle SIGINT
(Ctrl-C, `kill -INT`): it opens the VM's break menu, and without a terminal the menu reads
the end of its input and ends the run with status 0. Never read 0 after a SIGINT as a pass.
Where something holds the input open (`docker run -i`, a pipe), the menu waits for an answer
instead: the run stands still, SIGTERM does not end it either, and only SIGKILL does. No Mix
task can change this for the VM it runs in. What the run leaves does tell: the `--output` file is
empty, and the next task that reads the latest run [says that it left no
result](#after-a-run-that-left-no-result).
If something you do not control sends SIGINT, start the run with
`ELIXIR_ERL_OPTIONS="+Bd"`: SIGINT then kills the VM, which a shell reports as 130. It
does nothing to a VM that is process 1 of a container, or that a script started in the
background: the run goes on, and SIGTERM still stops it. After either, the checkout lock
stays, as after a SIGKILL.

After a task that returned 0, signals work as they did before it. After any other exit code
the VM is expected to end, so Juggernaut goes on answering them until it has. A VM that lives
on after a failed run (IEx, or a task of your own that runs `mix juggernaut` and catches its
exit) therefore ends with 143 or 131 on a later SIGTERM or SIGQUIT, with the line above, where
Erlang would end it with 0.

Juggernaut can answer a signal only once its task has started: a SIGTERM while Mix still
compiles the project, before the task, ends the VM with Erlang's own status, 0. `mix
juggernaut.install` is Igniter's task: none of these codes hold for it, and a SIGTERM ends
it with 0.

## A run (`mix juggernaut`)

<!-- contract: run -->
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
    "scope": {"kind": "changed", "base": "main", "files": 3, "core": false,
              "unmatched_core": [], "unscored_core": [], "widened": null,
              "followed_by_name": []},
    "commit": "84d4297",
    "dirty": true,
    "seed": 412093,
    "counts": {"mutants": 410, "killed": 380, "survived": 9, "no_coverage": 1,
               "timeout": 2, "ignored": 18, "equivalent": 1, "compile_error": 1,
               "unproven": 0, "harness_error": 0, "pending": 0, "reused": 6,
               "integration_only": 3},
    "kill_kinds": {"assertion": 301, "exception": 68, "timeout": 2, "crash": 1, "boot": 8},
    "signal_deaths": {},
    "score": {"run": 97.4, "core": 100.0, "files": {"lib/my_app/client.ex": 83.8}},
    "thresholds": {"core": 100, "changed": 80, "per": "file"},
    "failures": [{"rule": "changed", "file": "lib/my_app/client.ex", "mutant_id": null,
                  "score": 78.0, "threshold": 80}],
    "new_ignores": [{"file": "lib/x.ex", "filter": ["integer:zero"], "line": 12,
                     "prefix": "juggernaut:ignore", "reason": "retry count"}],
    "new_ignores_since": {"commit": "1a2b3c4", "basis": "base", "run_id": null},
    "triage_claims": [{"id": "Grant.check/2:relational:4be1c09", "core": true,
                       "acked": false, "state": "unacked", "reason": "...", "by": "agent:x"}],
    "weakening": [],
    "durations_ms": {"wall": 41230, "phases": {"plan": 210, "sync": 95, "compile": 3120,
                     "pool_boot": 2600, "probe": 9800, "mutants": 24900, "report": 60}},
    "reused": {"results": 6, "recorded_ms": 4300,
               "basis": "recorded durations of the reused results",
               "miss": {"globals": null, "mutants": {"new": 300, "code": 52}, "unkeyed": []},
               "verify": {"verified": 30, "remeasured": 31, "failed": 1, "errors": 0}},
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
      "nearest_miss": null,
      "suggested_test_file": "test/my_app/client_test.exs",
      "verify": "mix juggernaut.check 0a91c3e --format agent"
    }
  ],
  "not_scored": [
    {"id": "Client.retry_after/0:integer:7c2e019", "status": "compile_error",
     "file": "lib/my_app/client.ex", "line": 12, "function": "MyApp.Client.retry_after/0",
     "operator": "integer",
     "reason": "a mutant in a macro body runs at compile time, so no run-time switch can turn it on",
     "origin": null, "category": null, "retry": null, "control_failure": null}
  ],
  "invalid_mutants": [
    {"id": "Client.retry_after/0:integer:7c2e019", "file": "lib/my_app/client.ex",
     "line": 12, "function": "MyApp.Client.retry_after/0", "operator": "integer",
     "variant": "succ", "original": "60", "replacement": "61", "cause": "limit",
     "reason": "a mutant in a macro body runs at compile time, so no run-time switch can turn it on"}
  ],
  "integration_only": [],
  "page": {"page": 1, "per_page": 20, "total": 10, "more": 0, "next": null}
}
```

### `summary`

- `scope` is the scope asked for: `kind` (`changed`, `since`, `files` or `full`), `base`
  (the ref of `changed` and `since`), `files` (how many files have mutants), `core`
  (`true` when `--core` added the decision core) and `unmatched_core`: under
  `unmatched_core: :warn`, the `core` patterns that name no source file, so the code they
  mean is held to the `changed` threshold, not the core one (`[]` when every pattern names
  one; each run also warns of them on stderr and in the stream). By default such a pattern
  stops the run with a `config` error (exit 2) whose `patterns` lists them, so without
  that opt-out a run document always has `[]` here. `unscored_core` lists the core files
  planned whole that scored no mutant (`[]` when every one scored): their core score of
  100% measured no test, as they hold no code Juggernaut mutates or every mutant in them
  was ignored, equivalent, not compiled or unproven. Each run also warns of them
  (`unscored_core`), and `--fail-on-empty` fails each one (rule `empty`). `widened` is
  `null`, or for a `changed` scope that a change to test support, config, `mix.exs`,
  `mix.lock`, `.juggernaut.exs` or `.gates.exs` widened, `{"by": [files], "core": true}`:
  those files changed, so the core was added. With `"core": false` there was no core file
  to add, so the run tested nothing more for that change, and a pass says nothing about
  it: run `--full`. `followed_by_name` lists each changed test file (`test`) the coverage
  index did not know (no `--full` run probed the content the base has, with every test of
  it, or a source file it ran then is gone from the base, or the config keys or the version
  that decide what is mutated changed), so the `changed` scope followed it by its name, not
  only by what it was seen to run, with the `sources` its name gave, whole
  (`test/a/b_test.exs` gives `lib/a/b.ex`; `[]` when no source file has its name, so code
  it covered at the base may not have been followed). Running again lists the same tests.
  It is `[]` when the index knew every changed test, and in a `since` scope, which follows
  no tests. A renamed test whose old path the index has seen is followed by that path and
  is not listed. Nor is a test added since the base, which is followed by name too but
  cannot have weakened anything. Each run also warns of them on stderr and in the stream;
  `--require-index` refuses the run instead (exit 2) when no `--full` run probed any
  content of one of them but the current one, never for a test added since. To build a
  whole index, run `mix juggernaut --full --max-mutants 1` on the base (it exits 1, as
  incomplete).
  A scope has `index_moved_aside`, a key absent otherwise, when the run found the store
  in a layout it can neither read nor adopt and moved it aside with its coverage index:
  the path of that index under the old store, which the run did not use (see
  [Restoring the coverage index in CI](configuration.html#restoring-the-coverage-index-in-ci)).
  The run warns of it too (`index_moved_aside`).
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
  Each entry always has the five keys `rule` (`core`, `changed`, `no_coverage`,
  `unproven`, `incomplete`, `empty` or `base`), `file`, `mutant_id`, `score` and
  `threshold`, with `null` where a key does not apply. An `unproven` entry names a core file with a mutant the
  build left `unproven` (the compile budget ran out, or it was never compiled): no test
  was shown to catch its code, so the file fails unless the config says
  `unproven: :warn`. An `incomplete` entry with no `threshold` means mutants were left
  `pending`; one with a `threshold` means a core or changed rule would fail if the
  mutants left `unproven` by deaths by signal, or by a timeout kill that did not repeat
  when confirmed or could not be checked, had survived: `file` names the file (`null` for
  the run) and `score` the score it would have. Run again, with more memory, without what
  killed the workers or on a quieter host, to decide them, or raise `timeout` where the
  tests are only slow. `empty` and `base` come only with
  `--fail-on-empty`: `empty` with `file` `null` means the run scored no mutant, and with a
  `file` that this core file, planned whole, scored none (it holds no code Juggernaut
  mutates, or every mutant in it was ignored, equivalent, not compiled or unproven);
  `base` means a `changed` or `since` scope compared HEAD with itself: its base is HEAD
  and the working tree held no change or untracked file it looked at.
- `new_ignores` are the ignore comments that cover code, or operators, that no comment
  covered at the commit in `new_ignores_since`: one written since, one moved to other code
  or given a wider filter, and one whose code was edited. A `-file` comment is new once,
  whatever is written in its file later. `new_ignores_since` says what they were compared
  with: the `commit`, and its `basis`: `base` for a `--changed` or `--since` run, `run` for
  any other, whose `run_id` is then the latest `--full` run (for `--files`, also the latest
  run of the same command). It is `null` when there was nothing to compare with: no such
  run, a commit git cannot read (a shallow clone), or a run recorded before 0.6.1. An empty
  `new_ignores` means that none is new only when `new_ignores_since` is not `null`; even
  then it does not see a comment that a change to `ignore_prefixes` turned on, one in a
  planned file git ignores, or, under `--since`, one widened only by a deletion.
- `triage_claims` are the equivalence claims that apply (`state` is `applies`, `unacked` or
  `lapsed`). These and `new_ignores` are shown to the people who review the run: say so when
  you add one.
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
  or the test support changed"`, `"the configuration changed (...)"`, `"the code that ran as
  the workers started changed: lib/my_app/application.ex"` or `"what the test files run as
  they load changed: test/setup_test.exs"`. Any of these drops every cached result. When
  something was cached but a job missed, and the last run that wrote the cache started it
  over under new inputs (its workers ran other code as they started), `globals` says so:
  `"the last run that wrote the cache started it over, without the results before it:
  ..."`, with what changed. `mutants` counts the jobs whose entry did not stand, by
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
- `reused.verify` says what the gate run did with the kills the cache gave. It is `null`
  only when no verification is wanted: the inner lane, `--no-cache`, `cache: false`,
  `verify?: false` and the release lane, which reads no cache. A gate that held no kill
  reports zeros. It is in this document, in `run.json` and in the `--stream` run's
  summary, not in the `--format json` report. No cached kill is reused in a gate run, so
  a gate's `reused` counts only results that are not kills, its survivors: each kill's
  mutant was measured again
  by its normal job, in the normal queue, with its recorded killing test first, and its
  result is a fresh result of this run. `remeasured` counts them all; of those,
  `verified` were killed again (`verified: true` on the result and on the mutant in the
  event stream), `failed` were not (survived, unproven, or any status but a kill, a
  harness error or `pending`), and `errors` ended in a harness error, which the run
  reports (exit 3). One left `pending` (the budget spent, `--max-mutants`, fail-fast) is
  in `remeasured` only. The cached kills are not in the stream's `reuse` event nor in
  the live `cache: N results reused` line, which count the results kept as they are.
- `cache_written` says what the run left for the next one: `written`, the number of
  `entries`, and the `reason` it wrote none. Results are written only by a gate run that
  started and ended on a clean, committed tree, so the reason names what stopped it: the
  inner lane only reads, the release lane and `--no-cache` neither read nor write,
  `uncommitted changes in ...` (when the run started, or during it), `HEAD moved during the
  run`, `no new result to record`, `every result came from the cache`, `no mutant job ran,
  so there was nothing to record`, `a warm run does not write the cache` (any run on a
  server's pool reused from an earlier request, in any lane, whose verdict is not a
  gate's: before a verdict run stop the server, or take the verdict from CI),
  `the compile-time inputs could not be read: ...`, `the code that ran as the workers
  started could not be measured` (a worker that could not count it), or `the run ended
  with an error`. `null` for a run recorded before 0.5.0.

### `survivors`

The survivors on this page: mutants that `survived`, those with `no_coverage` (no test
reached them; `tests_ran` is empty) and, under `timeouts: :survived`, kills only by
timeout (`"status": "timeout"`). Core mutants come first, then by file and line.
`timeout` is a status of this list alone: the stream's `mutant` events and the store's
`mutants.ndjson` record the same mutant as `"status": "killed"` with `"kill_kind":
"timeout"` (whatever `timeouts` says, since it decides only the scoring), and the JSON
report (`--format json`) as `Timeout`.

To kill one: read `diff` and `excerpt` (the function's source), look at `tests_ran` (the
tests that ran with the mutant on and still passed), and write a test in
`suggested_test_file` that tells the two versions apart. Then run `verify`: exit 0 means
the mutant is now killed.

`nearest_miss` is always `null` today. It is there for the test that executed the mutated
code most often, which Juggernaut does not record yet.

`selection` says how the job's tests were chosen: `tests` (the tests that reach the
mutated code), `file`, `suite`, `warm_first`, `boot` (a fresh boot of the app),
`reconfirm` or `none`. `selection_reason` explains a selection other than `tests`.

### `not_scored`, `invalid_mutants`, `integration_only` and `page`

- `not_scored` lists every mutant that could not be judged (`harness_error`,
  `compile_error`, `unproven`: not decided, with the reason why, or `pending`: left unrun), each with `id`, `status`, `file`, `line`,
  `function`, `operator`, `reason`, `origin`, `category` and `retry` (see
  [Errors](#errors); `null` but for a harness error), and `control_failure`. It is never
  paged.
- `origin` says why an `unproven` mutant was not decided (`null` for any other status):
  `build` (the build never proved it compiles, so it never ran; a core file with one
  fails the rule `unproven`), `signal` (its worker died by a signal from outside twice)
  or `timeout` (the timeout kill did not repeat when confirmed, or never rested on a test that
  passed with no mutant on its worker first). The last two ran, and are
  judged by the rule `incomplete`. `mix juggernaut.explain`, each mutant's `juggernaut`
  object in `--format json` and the HTML report (`mix juggernaut.report`) name it too. A
  stored result has it too; one recorded before 0.6.0 reads `signal` when it has
  `signals`, else `build`.
- `control_failure` says why a kill's control failed (category `control`; `null` for
  any other mutant): the control run's `status` (`ok` when its tests ran and failed,
  `timeout` when it passed its deadline, `down` when its worker died), a one-line
  `message`, the failing `tests`, their `failures` (`test`, `message`, and `output`, what
  the test wrote itself), and `running`, the tests it was running at its deadline. The
  reason carries the same message. `mix juggernaut.check` and `mix juggernaut.explain`
  give each mutant's `control_failure` too.
- `invalid_mutants` lists every mutant the build could not include (`id`, `file`,
  `line`, `function`, `operator`, `variant`, `original`, `replacement`, `cause` and
  `reason`). Each one also appears in `not_scored` with the status `compile_error`, as
  before; this list adds why. It is not killed, not survived and not scored
  (`summary.counts.compile_error` counts it). Its `cause` is `rejected` when the
  compiler rejected it, and `reason` is the compiler's error: inside a macro's own
  language (an Ecto query) it means the macro belongs in `raw_calls`; in plain Elixir it
  is a bug in the operator named, worth reporting. It is `limit` when the build cannot
  include it by design: a mutant in a macro body or in a default argument of a lifted
  function, in a clause or at a location not in the file, or in a file that does not
  parse, and `reason` says which.
  Every other format names them too: `--format json` keeps each in `files` as
  `CompileError` and lists them at `juggernaut.invalid_mutants`; the human and markdown
  summaries have a `Warning` naming each rejected one and a `Note` counting the others,
  `--format github` a `::warning` for each rejected one and the `Note` in its summary,
  and every format says so on stderr. It is never paged.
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
| `mix juggernaut.check ID...` | `check` | `exit_code`, `error` (as `summary.error`) and `mutants`: each mutant with its status, `kill_kind`, `test_lane`, `killed_by`, `control`, `control_failure`, the tests that ran, `duration_ms`, `verify`, and `survivor` (whether the gate counts it as one). `exit_code` is 1 for a survivor and for a mutant that was not decided (`unproven` or `pending`, `survivor: false`; `reason` says why); `compile_error` gives 0, though nothing killed it: the gate does not score it |
| `mix juggernaut.explain ID` | `explain` | `run_id` and `mutant`: the survivor object above plus `key`, `kill_kind`, `test_lane`, `killed_by`, `duration_ms`, `reused_from`, `control`, `reason`, `origin`, `control_failure`, `ignore` and `triage` |
| `mix juggernaut.survivors` | `survivors` | a recorded run's survivors, grouped and paged |
| `mix juggernaut.history` | `history` | one entry per recorded run |
| `mix juggernaut.profile` | `profile` | where a run's time went |
| `mix juggernaut.compare` | `compare` | two runs, or a run and a report, mutant by mutant |
| `mix juggernaut.advise` | `advise` | mutants by category, test files that behave unlike their lane (`misclassified`), `seams`, warm-safe `declarations`, then `next` (commands an agent may run) and `for_a_person` (commands it must not) |

## Errors

A usage, configuration or infrastructure error is a document of its own, on stdout:

<!-- contract: error -->
```json
{"format": 1, "kind": "error", "exit_code": 2,
 "error": {"type": "config", "message": "...", "category": "config", "retry": false,
           "file": ".juggernaut.exs"}}
```

`type` is `usage`, `config` (both exit 2) or `infrastructure` (exit 3). `category` names the
cause and `retry` says whether running the same command again, with nothing changed, can
help; any further keys of `error` are details, sorted by name. The message is also printed on stderr as
`error: <message>`, so a caller that keeps only stderr still sees it. With `--output PATH`,
`mix juggernaut` writes the same document to PATH, so a gate that reads the file rather than
stdout sees the error too. `mix juggernaut` empties the file an earlier run left at PATH before
it asks for the run, and a run that ends by itself writes it: **an empty file, or none, after a run
means that the run left no result (it was killed, or it crashed), which is not a pass**.

These cases keep the old file, so read the exit code as well:

- a command line that is refused (an unknown flag: exit 2, before PATH is known);
- `--dry-run`, which writes no document;
- a `--watch` stopped before its first change: each change's run empties the file, not the
  watch;
- a PATH that is a symlink, a directory or a device;
- a file that git tracks: emptying it would make a clean checkout look edited, so that no
  cached result is used. Do not commit the report. If you do, an old one stays there after
  a run that was killed.

A tracked file is emptied all the same when `GIT_DIR` and `GIT_WORK_TREE` are both set on
purpose, for a git directory elsewhere: Juggernaut asks git without them, as git also sets
`GIT_DIR` for its hooks.

Give each of two runs that can overlap, on a server's queue too, a PATH of its own: both
write theirs at the end, and the later one replaces the other's.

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
| `server` | `true` | the connection to `mix juggernaut.server` dropped, the server stopped, or the run crashed on it |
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
any other run), `unmatched_core`, `unscored_core`, `widened` and `followed_by_name` (and `index_moved_aside` when it is there, as in `scope`), `invalid_mutants` (as in a run document), `new_ignores` and `new_ignores_since` (as in `summary`), and each `RuntimeError` mutant's `juggernaut` object has its `category`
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
(`code` `lock_takeover`; `unmatched_core`, under `unmatched_core: :warn` a core pattern
that names no source file; `unused_exclude`, an `exclude` glob that excludes no source file;
`deprecated_ignore_prefix`, `mutare:ignore` comments honoured only through the default
`ignore_prefixes`; `widened_to_core` or `not_widened`, the files that widened a `changed`
scope, sent before any check can stop the run; `test_followed_by_name`, a changed test file
(but one added since the base) the coverage index does not know, its `file`, followed by
name; `unscored_core`, the core files planned whole that scored no mutant, after the last
mutant; `index_not_whole`, the functions the build left `unproven` mutants of, for which a
`--full` run marks no test whole; `unmatched_claim`, in a `--full` run outside the inner
lane the triage claims whose mutant no longer exists or is left out by the config;
`unclear_column`, a line whose mutants are left out because it has characters of several
codepoints after which the parser does not say where the code is;
`index_moved_aside`, a coverage index in a store the run moved aside, unused;
`new_ignores_not_compared`, a comparison for `new_ignores` that failed (git could not show
a file, say), so `new_ignores_since` is null; or
`unused_route`, in a full-scope run a `raw_calls` or `skip_calls` entry that matched no
call) and `run_finished`. With `--format agent` the last line is a `report` event holding the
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

## Schema

The schema below ([JSON Schema](https://json-schema.org/) draft-07) is the contract of
format 1 of the documents in the table below: Juggernaut's own tests check each of them
against it, from fixture runs and from real runs of small example projects, and the
examples in this guide too, so a field cannot change by accident. Each definition names
one document or a part of one:

| Definition | Document |
| --- | --- |
| `run` | the agent document of a run (`--format agent`, and the stream's `report` event) |
| `error` | the error document (`--format agent` or `json`, and `--output`) |
| `plan` | the agent document of `mix juggernaut --dry-run` |
| `check` | the agent document of `mix juggernaut.check` |
| `explain` | the agent document of `mix juggernaut.explain` |
| `event` | any line of the event stream; `event.<name>` the line of one event |
| `mutants_line` | a line of a recorded run's `_build/juggernaut/runs/<run_id>/mutants.ndjson` |
| `mte_run`, `mte_mutant` | the top-level and per-mutant `juggernaut` objects of `--format json`, whose other fields follow the mutation-testing-elements schema |

The `survivors`, `history`, `profile`, `compare` and `advise` documents have no definition
yet: their fields may still change within format 1.

The objects are closed: a key that is not listed is a change to the format, made on
purpose with this guide. Within format 1 keys are only ever added, so a reader should
still ignore the keys it does not know. A few objects are open on purpose:

- `error.error` of the error document: past `type`, `message`, `category` and `retry`, its
  keys are the error's details (`file`, `flag`, `pattern`, ...), which differ by error.
- Maps keyed by data: `signal_deaths` (by signal name), `score.files` (by file), the
  `by_operator` counts of a plan (by operator), and the `by_file` counts of the stream's
  `plan` event (by file). Their values are typed.

The status values have one meaning each, the same in every document:

| `status` | `--format json` (mutation-testing-elements) | Scored |
| --- | --- | --- |
| `killed` | `Killed`, or `Timeout` when `kill_kind` is `timeout` | yes |
| `survived` | `Survived` | yes |
| `no_coverage` | `NoCoverage` | yes |
| `ignored` | `Ignored` | no |
| `equivalent` | `Ignored` | no |
| `compile_error` | `CompileError` | no |
| `unproven` | `Pending` | no |
| `harness_error` | `RuntimeError` | no |
| `pending` | `Pending` | no |

<!-- contract: schema -->
```json
{
  "$schema": "http://json-schema.org/draft-07/schema#",
  "$id": "juggernaut-agent-output-1",
  "description": "Format 1 of the documents agents read. Each definition below is closed but for error.error and the maps keyed by data (signal_deaths, score.files, by_operator, the plan event's by_file): Juggernaut's own tests fail when a document has a key the definition does not list, so a new key is added here on purpose. Readers should still ignore keys they do not know.",
  "definitions": {
    "count": {"type": "integer", "minimum": 0},
    "line": {"type": "integer", "minimum": 1},
    "run_id": {"type": "string", "pattern": "^\\d{8}T\\d{6}Z-[0-9a-f]{4,}$"},
    "verdict": {"enum": ["pass", "fail", "incomplete", "error"]},
    "exit_code": {"enum": [0, 1, 3]},
    "lane": {"enum": ["inner", "gate", "release"]},
    "scope_kind": {"enum": ["changed", "since", "files", "full"]},
    "phase": {"enum": ["prepare", "config", "plan", "mutate", "sync", "compile", "pool_boot", "probe", "mutants", "boot_lane", "cache", "report"]},
    "status": {"enum": ["killed", "survived", "no_coverage", "ignored", "equivalent", "compile_error", "unproven", "harness_error", "pending"]},
    "survivor_status": {"enum": ["survived", "no_coverage", "timeout"]},
    "not_scored_status": {"enum": ["harness_error", "compile_error", "unproven", "pending"]},
    "kill_kind": {"enum": ["assertion", "exception", "timeout", "crash", "boot", null]},
    "test_lane": {"enum": ["unit", "integration", null]},
    "selection": {"enum": ["tests", "file", "suite", "warm_first", "boot", "reconfirm", "none"]},
    "control": {"enum": ["passed", "recovered", "failed", "skipped", null]},
    "rule": {"enum": ["core", "changed", "no_coverage", "unproven", "incomplete", "empty", "base"]},
    "error_type": {"enum": ["usage", "config", "infrastructure"]},
    "error_category": {"enum": ["usage", "config", "lock", "probe", "baseline", "pool", "database", "compile", "sandbox", "filesystem", "server", "internal"]},
    "harness_category": {"enum": ["database", "pool", "control", "sandbox", "harness_error"]},
    "unproven_origin": {"enum": ["build", "signal", "timeout", null]},
    "worker": {"type": ["integer", "string", "null"]},
    "event_name": {"enum": ["run_started", "phase_started", "phase_finished", "plan", "reuse", "worker", "mutant", "survivor", "boot_lane", "warning", "run_finished", "report"]},
    "followed_by_name": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["test", "sources"],
        "additionalProperties": false,
        "properties": {
          "test": {"type": "string"},
          "sources": {"type": "array", "items": {"type": "string"}}
        }
      }
    },
    "run_error": {
      "type": ["object", "null"],
      "required": ["category", "retry", "message"],
      "additionalProperties": false,
      "properties": {
        "category": {"$ref": "#/definitions/harness_category"},
        "retry": {"type": "boolean"},
        "message": {"type": "string"}
      }
    },
    "widened": {
      "type": ["object", "null"],
      "required": ["by", "core"],
      "additionalProperties": false,
      "properties": {
        "by": {"type": "array", "items": {"type": "string"}},
        "core": {"type": "boolean"}
      }
    },

    "run": {
      "type": "object",
      "required": ["format", "kind", "summary", "survivors", "not_scored", "invalid_mutants", "integration_only", "page"],
      "additionalProperties": false,
      "properties": {
        "format": {"const": 1},
        "kind": {"const": "run"},
        "summary": {"$ref": "#/definitions/summary"},
        "survivors": {"type": "array", "items": {"$ref": "#/definitions/survivor"}},
        "not_scored": {"type": "array", "items": {"$ref": "#/definitions/not_scored"}},
        "invalid_mutants": {"type": "array", "items": {"$ref": "#/definitions/invalid_mutant"}},
        "integration_only": {"type": "array", "items": {"$ref": "#/definitions/integration_only"}},
        "page": {"$ref": "#/definitions/page"}
      }
    },
    "summary": {
      "type": "object",
      "required": ["run_id", "verdict", "exit_code", "advisory", "error", "lane", "scope", "commit", "dirty", "seed", "counts", "kill_kinds", "signal_deaths", "score", "thresholds", "failures", "new_ignores", "new_ignores_since", "triage_claims", "weakening", "durations_ms", "reused", "cache_written", "recycles"],
      "additionalProperties": false,
      "properties": {
        "run_id": {"$ref": "#/definitions/run_id"},
        "verdict": {"$ref": "#/definitions/verdict"},
        "exit_code": {"$ref": "#/definitions/exit_code"},
        "advisory": {"type": "boolean"},
        "error": {"$ref": "#/definitions/run_error"},
        "lane": {"$ref": "#/definitions/lane"},
        "scope": {
          "type": "object",
          "required": ["kind", "base", "files", "core", "unmatched_core", "unscored_core", "widened", "followed_by_name"],
          "additionalProperties": false,
          "properties": {
            "kind": {"$ref": "#/definitions/scope_kind"},
            "base": {"type": ["string", "null"]},
            "files": {"$ref": "#/definitions/count"},
            "core": {"type": "boolean"},
            "unmatched_core": {"type": "array", "items": {"type": "string"}},
            "unscored_core": {"type": "array", "items": {"type": "string"}},
            "widened": {"$ref": "#/definitions/widened"},
            "followed_by_name": {"$ref": "#/definitions/followed_by_name"},
            "index_moved_aside": {"type": "string"}
          }
        },
        "commit": {"type": ["string", "null"]},
        "dirty": {"type": "boolean"},
        "seed": {"type": ["integer", "null"]},
        "counts": {"$ref": "#/definitions/run_counts"},
        "kill_kinds": {
          "type": "object",
          "required": ["assertion", "exception", "timeout", "crash", "boot"],
          "additionalProperties": false,
          "properties": {
            "assertion": {"$ref": "#/definitions/count"},
            "exception": {"$ref": "#/definitions/count"},
            "timeout": {"$ref": "#/definitions/count"},
            "crash": {"$ref": "#/definitions/count"},
            "boot": {"$ref": "#/definitions/count"}
          }
        },
        "signal_deaths": {"type": "object", "additionalProperties": {"$ref": "#/definitions/count"}},
        "score": {
          "type": "object",
          "required": ["run", "core", "files"],
          "additionalProperties": false,
          "properties": {
            "run": {"type": ["number", "null"]},
            "core": {"type": ["number", "null"]},
            "files": {"type": "object", "additionalProperties": {"type": "number"}}
          }
        },
        "thresholds": {
          "type": "object",
          "required": ["core", "changed", "per"],
          "additionalProperties": false,
          "properties": {
            "core": {"type": "number"},
            "changed": {"type": "number"},
            "per": {"enum": ["file", "run"]}
          }
        },
        "failures": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["rule", "file", "mutant_id", "score", "threshold"],
            "additionalProperties": false,
            "properties": {
              "rule": {"$ref": "#/definitions/rule"},
              "file": {"type": ["string", "null"]},
              "mutant_id": {"type": ["string", "null"]},
              "score": {"type": ["number", "null"]},
              "threshold": {"type": ["number", "null"]}
            }
          }
        },
        "new_ignores": {"$ref": "#/definitions/new_ignores"},
        "new_ignores_since": {"$ref": "#/definitions/new_ignores_since"},
        "triage_claims": {"type": "array", "items": {"$ref": "#/definitions/triage_claim"}},
        "weakening": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["kind", "file", "detail", "commit"],
            "additionalProperties": false,
            "properties": {
              "kind": {"type": "string"},
              "file": {"type": ["string", "null"]},
              "detail": {"type": ["string", "null"]},
              "commit": {"type": ["string", "null"]}
            }
          }
        },
        "durations_ms": {"$ref": "#/definitions/durations"},
        "reused": {
          "type": "object",
          "required": ["results", "recorded_ms", "basis", "miss", "verify"],
          "additionalProperties": false,
          "properties": {
            "results": {"$ref": "#/definitions/count"},
            "recorded_ms": {"$ref": "#/definitions/count"},
            "basis": {"const": "recorded durations of the reused results"},
            "miss": {
              "type": ["object", "null"],
              "required": ["globals", "mutants", "unkeyed"],
              "additionalProperties": false,
              "properties": {
                "globals": {"type": ["string", "null"]},
                "mutants": {
                  "type": "object",
                  "additionalProperties": false,
                  "properties": {
                    "new": {"$ref": "#/definitions/count"},
                    "code": {"$ref": "#/definitions/count"},
                    "tests": {"$ref": "#/definitions/count"},
                    "coverage": {"$ref": "#/definitions/count"},
                    "weakened": {"$ref": "#/definitions/count"},
                    "boot": {"$ref": "#/definitions/count"}
                  }
                },
                "unkeyed": {"type": "array", "items": {"type": "string"}}
              }
            },
            "verify": {
              "type": ["object", "null"],
              "required": ["verified", "remeasured", "failed", "errors"],
              "additionalProperties": false,
              "properties": {
                "verified": {"$ref": "#/definitions/count"},
                "remeasured": {"$ref": "#/definitions/count"},
                "failed": {"$ref": "#/definitions/count"},
                "errors": {"$ref": "#/definitions/count"}
              }
            }
          }
        },
        "cache_written": {
          "type": ["object", "null"],
          "required": ["written", "entries", "reason"],
          "additionalProperties": false,
          "properties": {
            "written": {"type": "boolean"},
            "entries": {"$ref": "#/definitions/count"},
            "reason": {"type": ["string", "null"]}
          }
        },
        "recycles": {"$ref": "#/definitions/count"}
      }
    },
    "run_counts": {
      "type": "object",
      "required": ["mutants", "killed", "survived", "no_coverage", "timeout", "ignored", "equivalent", "compile_error", "unproven", "harness_error", "pending", "reused", "integration_only"],
      "additionalProperties": false,
      "properties": {
        "mutants": {"$ref": "#/definitions/count"},
        "killed": {"$ref": "#/definitions/count"},
        "survived": {"$ref": "#/definitions/count"},
        "no_coverage": {"$ref": "#/definitions/count"},
        "timeout": {"$ref": "#/definitions/count"},
        "ignored": {"$ref": "#/definitions/count"},
        "equivalent": {"$ref": "#/definitions/count"},
        "compile_error": {"$ref": "#/definitions/count"},
        "unproven": {"$ref": "#/definitions/count"},
        "harness_error": {"$ref": "#/definitions/count"},
        "pending": {"$ref": "#/definitions/count"},
        "reused": {"$ref": "#/definitions/count"},
        "integration_only": {"$ref": "#/definitions/count"}
      }
    },
    "durations": {
      "type": "object",
      "required": ["wall", "phases"],
      "additionalProperties": false,
      "properties": {
        "wall": {"$ref": "#/definitions/count"},
        "phases": {"$ref": "#/definitions/phase_clocks"}
      }
    },
    "triage_claim": {
      "type": "object",
      "required": ["id", "core", "acked", "state", "reason", "by"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "core": {"type": "boolean"},
        "acked": {"type": "boolean"},
        "state": {"enum": ["applies", "unacked", "lapsed"]},
        "reason": {"type": ["string", "null"]},
        "by": {"type": ["string", "null"]}
      }
    },
    "control_failure": {
      "type": ["object", "null"],
      "required": ["status", "message", "tests", "failures", "running"],
      "additionalProperties": false,
      "properties": {
        "status": {"type": "string"},
        "message": {"type": "string"},
        "tests": {"type": "array", "items": {"type": "string"}},
        "failures": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["test", "message"],
            "additionalProperties": false,
            "properties": {
              "test": {"type": "string"},
              "message": {"type": "string"},
              "output": {"type": "string"}
            }
          }
        },
        "running": {"type": "array", "items": {"type": "string"}}
      }
    },
    "ignore": {
      "type": ["object", "null"],
      "required": ["prefix", "scope", "filter", "reason", "line"],
      "additionalProperties": false,
      "properties": {
        "prefix": {"type": "string"},
        "scope": {"enum": ["line", "region", "file"]},
        "filter": {"type": ["array", "null"], "items": {"type": "string"}},
        "reason": {"type": ["string", "null"]},
        "line": {"type": ["integer", "null"]}
      }
    },
    "new_ignores": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["file", "filter", "line", "prefix", "reason"],
        "additionalProperties": false,
        "properties": {
          "file": {"type": "string"},
          "filter": {"type": ["array", "null"], "items": {"type": "string"}},
          "line": {"$ref": "#/definitions/line"},
          "prefix": {"type": "string"},
          "reason": {"type": ["string", "null"]}
        }
      }
    },
    "new_ignores_since": {
      "type": ["object", "null"],
      "required": ["commit", "basis", "run_id"],
      "additionalProperties": false,
      "properties": {
        "commit": {"type": "string"},
        "basis": {"enum": ["base", "run"]},
        "run_id": {"type": ["string", "null"]}
      }
    },
    "phase_clocks": {
      "type": "object",
      "additionalProperties": false,
      "properties": {
        "prepare": {"$ref": "#/definitions/count"},
        "config": {"$ref": "#/definitions/count"},
        "plan": {"$ref": "#/definitions/count"},
        "mutate": {"$ref": "#/definitions/count"},
        "sync": {"$ref": "#/definitions/count"},
        "compile": {"$ref": "#/definitions/count"},
        "pool_boot": {"$ref": "#/definitions/count"},
        "probe": {"$ref": "#/definitions/count"},
        "mutants": {"$ref": "#/definitions/count"},
        "boot_lane": {"$ref": "#/definitions/count"},
        "cache": {"$ref": "#/definitions/count"},
        "report": {"$ref": "#/definitions/count"}
      }
    },
    "survivor": {
      "type": "object",
      "required": ["id", "status", "core", "file", "line", "column", "function", "operator", "variant", "diff", "excerpt", "selection", "selection_reason", "tests_ran", "nearest_miss", "suggested_test_file", "verify"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "status": {"$ref": "#/definitions/survivor_status"},
        "core": {"type": "boolean"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "column": {"$ref": "#/definitions/line"},
        "function": {"type": ["string", "null"]},
        "operator": {"type": "string"},
        "variant": {"type": ["string", "null"]},
        "diff": {"type": "string"},
        "excerpt": {"$ref": "#/definitions/excerpt"},
        "selection": {"$ref": "#/definitions/selection"},
        "selection_reason": {"type": ["string", "null"]},
        "tests_ran": {"$ref": "#/definitions/tests_ran"},
        "nearest_miss": {"$ref": "#/definitions/nearest_miss"},
        "suggested_test_file": {"type": ["string", "null"]},
        "verify": {"type": "string", "pattern": "^mix juggernaut\\.check "}
      }
    },
    "excerpt": {
      "type": ["object", "null"],
      "required": ["start_line", "lines"],
      "additionalProperties": false,
      "properties": {
        "start_line": {"$ref": "#/definitions/line"},
        "lines": {"type": "array", "items": {"type": "string"}}
      }
    },
    "tests_ran": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["id", "name", "ms", "passed"],
        "additionalProperties": false,
        "properties": {
          "id": {"type": "string"},
          "name": {"type": "string"},
          "ms": {"type": ["integer", "null"]},
          "passed": {"type": "boolean"}
        }
      }
    },
    "nearest_miss": {
      "type": ["object", "null"],
      "required": ["test", "site_hits"],
      "additionalProperties": false,
      "properties": {
        "test": {"type": "string"},
        "site_hits": {"$ref": "#/definitions/count"}
      }
    },
    "not_scored": {
      "type": "object",
      "required": ["id", "status", "file", "line", "function", "operator", "reason", "origin", "category", "retry", "control_failure"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "status": {"$ref": "#/definitions/not_scored_status"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "function": {"type": ["string", "null"]},
        "operator": {"type": "string"},
        "reason": {"type": ["string", "null"]},
        "origin": {"$ref": "#/definitions/unproven_origin"},
        "category": {"anyOf": [{"$ref": "#/definitions/harness_category"}, {"type": "null"}]},
        "retry": {"type": ["boolean", "null"]},
        "control_failure": {"$ref": "#/definitions/control_failure"}
      }
    },
    "invalid_mutant": {
      "type": "object",
      "required": ["id", "file", "line", "function", "operator", "variant", "original", "replacement", "cause", "reason"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "function": {"type": ["string", "null"]},
        "operator": {"type": "string"},
        "variant": {"type": ["string", "null"]},
        "original": {"type": "string"},
        "replacement": {"type": "string"},
        "cause": {"enum": ["rejected", "limit"]},
        "reason": {"type": ["string", "null"]}
      }
    },
    "integration_only": {
      "type": "object",
      "required": ["id", "core", "file", "line", "function", "operator", "variant", "killed_by"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "core": {"type": "boolean"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "function": {"type": ["string", "null"]},
        "operator": {"type": "string"},
        "variant": {"type": ["string", "null"]},
        "killed_by": {"type": ["string", "null"]}
      }
    },
    "page": {
      "type": "object",
      "required": ["page", "per_page", "total", "more", "next"],
      "additionalProperties": false,
      "properties": {
        "page": {"$ref": "#/definitions/line"},
        "per_page": {"$ref": "#/definitions/line"},
        "total": {"$ref": "#/definitions/count"},
        "more": {"$ref": "#/definitions/count"},
        "next": {"type": ["string", "null"]}
      }
    },

    "error": {
      "type": "object",
      "required": ["format", "kind", "exit_code", "error"],
      "additionalProperties": false,
      "properties": {
        "format": {"const": 1},
        "kind": {"const": "error"},
        "exit_code": {"enum": [2, 3]},
        "error": {
          "type": "object",
          "required": ["type", "message", "category", "retry"],
          "properties": {
            "type": {"$ref": "#/definitions/error_type"},
            "message": {"type": "string"},
            "category": {"$ref": "#/definitions/error_category"},
            "retry": {"type": "boolean"}
          }
        }
      }
    },

    "check": {
      "type": "object",
      "required": ["format", "kind", "exit_code", "error", "mutants"],
      "additionalProperties": false,
      "properties": {
        "format": {"const": 1},
        "kind": {"const": "check"},
        "exit_code": {"$ref": "#/definitions/exit_code"},
        "unfinished_run": {"$ref": "#/definitions/unfinished_run"},
        "error": {"$ref": "#/definitions/run_error"},
        "mutants": {"type": "array", "items": {"$ref": "#/definitions/check_mutant"}}
      }
    },
    "check_mutant": {
      "type": "object",
      "required": ["id", "status", "kill_kind", "test_lane", "core", "file", "line", "column", "function", "operator", "variant", "diff", "selection", "reason", "killed_by", "control", "control_failure", "tests_ran", "duration_ms", "verify", "survivor"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "status": {"$ref": "#/definitions/status"},
        "kill_kind": {"$ref": "#/definitions/kill_kind"},
        "test_lane": {"$ref": "#/definitions/test_lane"},
        "core": {"type": "boolean"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "column": {"$ref": "#/definitions/line"},
        "function": {"type": ["string", "null"]},
        "operator": {"type": "string"},
        "variant": {"type": ["string", "null"]},
        "diff": {"type": "string"},
        "selection": {"$ref": "#/definitions/selection"},
        "reason": {"type": ["string", "null"]},
        "killed_by": {"type": ["string", "null"]},
        "control": {"$ref": "#/definitions/control"},
        "control_failure": {"$ref": "#/definitions/control_failure"},
        "tests_ran": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["id", "name", "ms", "outcome"],
            "additionalProperties": false,
            "properties": {
              "id": {"type": "string"},
              "name": {"type": "string"},
              "ms": {"type": ["integer", "null"]},
              "outcome": {"enum": ["passed", "failed", "excluded", "skipped", null]}
            }
          }
        },
        "duration_ms": {"$ref": "#/definitions/count"},
        "verify": {"type": "string", "pattern": "^mix juggernaut\\.check "},
        "survivor": {"type": "boolean"}
      }
    },

    "plan": {
      "type": "object",
      "required": ["format", "kind", "lane", "scope", "counts", "by_file", "by_operator", "warnings", "size"],
      "additionalProperties": false,
      "properties": {
        "format": {"const": 1},
        "kind": {"const": "plan"},
        "lane": {"$ref": "#/definitions/lane"},
        "scope": {
          "type": "object",
          "required": ["kind", "ref", "core"],
          "additionalProperties": false,
          "properties": {
            "kind": {"$ref": "#/definitions/scope_kind"},
            "ref": {"type": ["string", "null"]},
            "core": {"type": "boolean"}
          }
        },
        "counts": {"$ref": "#/definitions/plan_counts"},
        "by_file": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["file", "mutants", "ignored", "compile_time", "by_operator"],
            "additionalProperties": false,
            "properties": {
              "file": {"type": "string"},
              "mutants": {"$ref": "#/definitions/count"},
              "ignored": {"$ref": "#/definitions/count"},
              "compile_time": {"$ref": "#/definitions/count"},
              "by_operator": {"$ref": "#/definitions/by_operator"}
            }
          }
        },
        "by_operator": {"$ref": "#/definitions/by_operator"},
        "warnings": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["code", "message", "file", "line"],
            "additionalProperties": false,
            "properties": {
              "code": {"type": "string"},
              "message": {"type": "string"},
              "file": {"type": ["string", "null"]},
              "line": {"type": ["integer", "null"]}
            }
          }
        },
        "size": {
          "type": "object",
          "required": ["mutants", "plan_limit", "over", "estimate"],
          "additionalProperties": false,
          "properties": {
            "mutants": {"$ref": "#/definitions/count"},
            "plan_limit": {"type": ["integer", "string"], "minimum": 0, "pattern": "^none$"},
            "over": {"type": "boolean"},
            "estimate": {
              "type": ["object", "null"],
              "required": ["runs", "per_mutant_ms", "fixed_ms", "wall_ms"],
              "additionalProperties": false,
              "properties": {
                "runs": {"$ref": "#/definitions/count"},
                "per_mutant_ms": {"$ref": "#/definitions/range_ms"},
                "fixed_ms": {"$ref": "#/definitions/count"},
                "wall_ms": {"$ref": "#/definitions/range_ms"}
              }
            }
          }
        }
      }
    },
    "plan_counts": {
      "type": "object",
      "required": ["files", "mutants", "ignored", "compile_time"],
      "additionalProperties": false,
      "properties": {
        "files": {"$ref": "#/definitions/count"},
        "mutants": {"$ref": "#/definitions/count"},
        "ignored": {"$ref": "#/definitions/count"},
        "compile_time": {"$ref": "#/definitions/count"}
      }
    },
    "by_operator": {"type": "object", "additionalProperties": {"$ref": "#/definitions/count"}},
    "range_ms": {
      "type": "object",
      "required": ["p50", "min", "max"],
      "additionalProperties": false,
      "properties": {
        "p50": {"$ref": "#/definitions/count"},
        "min": {"$ref": "#/definitions/count"},
        "max": {"$ref": "#/definitions/count"}
      }
    },

    "unfinished_run": {
      "type": "object",
      "required": ["run_id", "started_at", "state"],
      "additionalProperties": false,
      "properties": {
        "run_id": {"$ref": "#/definitions/run_id"},
        "started_at": {"type": "string"},
        "state": {"enum": ["stopped", "unknown"]}
      }
    },

    "explain": {
      "type": "object",
      "required": ["format", "kind", "run_id", "mutant"],
      "additionalProperties": false,
      "properties": {
        "format": {"const": 1},
        "kind": {"const": "explain"},
        "run_id": {"$ref": "#/definitions/run_id"},
        "unfinished_run": {"$ref": "#/definitions/unfinished_run"},
        "mutant": {"$ref": "#/definitions/explain_mutant"}
      }
    },
    "explain_mutant": {
      "type": "object",
      "required": ["id", "status", "core", "file", "line", "column", "function", "operator", "variant", "diff", "excerpt", "selection", "selection_reason", "tests_ran", "nearest_miss", "suggested_test_file", "verify", "key", "kill_kind", "test_lane", "killed_by", "duration_ms", "reused_from", "control", "reason", "origin", "control_failure", "ignore", "triage"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "status": {"$ref": "#/definitions/status"},
        "core": {"type": "boolean"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "column": {"$ref": "#/definitions/line"},
        "function": {"type": ["string", "null"]},
        "operator": {"type": "string"},
        "variant": {"type": ["string", "null"]},
        "diff": {"type": "string"},
        "excerpt": {"$ref": "#/definitions/excerpt"},
        "selection": {"$ref": "#/definitions/selection"},
        "selection_reason": {"type": ["string", "null"]},
        "tests_ran": {"$ref": "#/definitions/tests_ran"},
        "nearest_miss": {"$ref": "#/definitions/nearest_miss"},
        "suggested_test_file": {"type": ["string", "null"]},
        "verify": {"type": "string", "pattern": "^mix juggernaut\\.check "},
        "key": {"type": "string"},
        "kill_kind": {"$ref": "#/definitions/kill_kind"},
        "test_lane": {"$ref": "#/definitions/test_lane"},
        "killed_by": {
          "type": ["object", "null"],
          "required": ["id", "name", "ms"],
          "additionalProperties": false,
          "properties": {
            "id": {"type": "string"},
            "name": {"type": "string"},
            "ms": {"type": ["integer", "null"]}
          }
        },
        "duration_ms": {"type": ["integer", "null"], "minimum": 0},
        "reused_from": {"type": ["string", "null"]},
        "control": {"$ref": "#/definitions/control"},
        "reason": {"type": ["string", "null"]},
        "origin": {"$ref": "#/definitions/unproven_origin"},
        "control_failure": {"$ref": "#/definitions/control_failure"},
        "ignore": {"$ref": "#/definitions/ignore"},
        "triage": {"type": "array", "items": {"$ref": "#/definitions/triage_claim"}}
      }
    },

    "event": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms"],
      "properties": {
        "v": {"const": 1},
        "event": {"$ref": "#/definitions/event_name"},
        "run_id": {"type": "string"},
        "t_ms": {"$ref": "#/definitions/count"}
      }
    },
    "event.run_started": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "lane", "scope", "commit", "dirty", "seed", "workers", "config_fingerprint"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "run_started"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "lane": {"$ref": "#/definitions/lane"},
        "scope": {
          "type": "object",
          "required": ["kind", "ref", "files", "core"],
          "additionalProperties": false,
          "properties": {
            "kind": {"$ref": "#/definitions/scope_kind"},
            "ref": {"type": ["string", "null"]},
            "files": {"type": ["array", "null"], "items": {"type": "string"}},
            "core": {"type": "boolean"}
          }
        },
        "commit": {"type": ["string", "null"]},
        "dirty": {"type": "boolean"},
        "seed": {"type": ["integer", "null"]},
        "workers": {"type": ["integer", "null"]},
        "config_fingerprint": {"type": ["string", "null"]}
      }
    },
    "event.phase_started": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "phase"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "phase_started"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "phase": {"$ref": "#/definitions/phase"}
      }
    },
    "event.phase_finished": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "phase", "duration_ms"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "phase_finished"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "phase": {"$ref": "#/definitions/phase"},
        "duration_ms": {"$ref": "#/definitions/count"}
      }
    },
    "event.plan": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "mutants", "by_file", "ignored"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "plan"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "mutants": {"$ref": "#/definitions/count"},
        "by_file": {"type": "object", "additionalProperties": {"$ref": "#/definitions/count"}},
        "ignored": {"$ref": "#/definitions/count"}
      }
    },
    "event.reuse": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "reused", "recorded_ms"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "reuse"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "reused": {"$ref": "#/definitions/count"},
        "recorded_ms": {"$ref": "#/definitions/count"}
      }
    },
    "event.worker": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "worker", "state", "reason", "duration_ms"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "worker"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "worker": {"$ref": "#/definitions/worker"},
        "state": {"enum": ["up", "recycled", "down"]},
        "reason": {"type": ["string", "null"]},
        "duration_ms": {"type": ["integer", "null"]}
      }
    },
    "event.mutant": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "id", "file", "line", "operator", "status", "kill_kind", "test_lane", "selection", "tests", "duration_ms", "worker", "reused", "verified"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "mutant"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "id": {"type": "string"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "operator": {"type": "string"},
        "status": {"$ref": "#/definitions/status"},
        "kill_kind": {"$ref": "#/definitions/kill_kind"},
        "test_lane": {"$ref": "#/definitions/test_lane"},
        "selection": {"$ref": "#/definitions/selection"},
        "tests": {"$ref": "#/definitions/count"},
        "duration_ms": {"$ref": "#/definitions/count"},
        "worker": {"$ref": "#/definitions/worker"},
        "reused": {"type": "boolean"},
        "verified": {"type": "boolean"}
      }
    },
    "event.survivor": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "survivor"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "survivor"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "survivor": {"$ref": "#/definitions/survivor"}
      }
    },
    "event.boot_lane": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "mutants", "concurrency", "reason"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "boot_lane"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "mutants": {"$ref": "#/definitions/count"},
        "concurrency": {"$ref": "#/definitions/line"},
        "reason": {"type": "string"}
      }
    },
    "event.warning": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "code", "message", "file", "line"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "warning"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "code": {"type": "string"},
        "message": {"type": "string"},
        "file": {"type": ["string", "null"]},
        "line": {"type": ["integer", "null"]}
      }
    },
    "event.run_finished": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "verdict", "exit_code", "error", "counts", "durations_ms"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "run_finished"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "verdict": {"$ref": "#/definitions/verdict"},
        "exit_code": {"$ref": "#/definitions/exit_code"},
        "error": {"$ref": "#/definitions/run_error"},
        "counts": {"$ref": "#/definitions/run_counts"},
        "durations_ms": {"$ref": "#/definitions/durations"}
      }
    },
    "event.report": {
      "type": "object",
      "required": ["v", "event", "run_id", "t_ms", "document"],
      "additionalProperties": false,
      "properties": {
        "v": {"const": 1}, "event": {"const": "report"}, "run_id": {"type": "string"}, "t_ms": {"$ref": "#/definitions/count"},
        "document": {"$ref": "#/definitions/run"}
      }
    },

    "mutants_line": {
      "type": "object",
      "required": ["format", "mutant", "result"],
      "additionalProperties": false,
      "properties": {
        "format": {"const": 1},
        "mutant": {"$ref": "#/definitions/stored_mutant"},
        "result": {"$ref": "#/definitions/stored_result"}
      }
    },
    "stored_mutant": {
      "type": "object",
      "required": ["id", "key", "switch", "file", "module", "function", "clause", "path", "operator", "variant", "category", "position", "location", "original", "replacement", "diff", "core", "ignore"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "key": {"type": "string"},
        "switch": {"type": ["integer", "null"]},
        "file": {"type": ["string", "null"]},
        "module": {"type": ["string", "null"]},
        "function": {"type": ["string", "null"]},
        "clause": {"type": ["integer", "null"]},
        "path": {"type": "array", "items": {"$ref": "#/definitions/count"}},
        "operator": {"type": ["string", "null"]},
        "variant": {"type": ["string", "null"]},
        "category": {"enum": ["operator", "literal", "call", "condition", "function", "pattern", "clause", "otp", null]},
        "position": {"enum": ["runtime", "pattern", "guard"]},
        "location": {
          "type": ["object", "null"],
          "required": ["start", "end"],
          "additionalProperties": false,
          "properties": {
            "start": {"type": "array", "items": {"$ref": "#/definitions/line"}},
            "end": {"type": "array", "items": {"$ref": "#/definitions/line"}}
          }
        },
        "original": {"type": ["string", "null"]},
        "replacement": {"type": ["string", "null"]},
        "diff": {"type": ["string", "null"]},
        "core": {"type": "boolean"},
        "ignore": {"$ref": "#/definitions/ignore"}
      }
    },
    "stored_result": {
      "type": ["object", "null"],
      "required": ["mutant_id", "status", "kill_kind", "test_lane", "selection", "tests", "killed_by", "nearest_miss", "duration_ms", "worker", "reused_from", "control", "reason", "control_failure", "boots", "signals", "origin"],
      "additionalProperties": false,
      "properties": {
        "mutant_id": {"type": "string"},
        "status": {"$ref": "#/definitions/status"},
        "kill_kind": {"$ref": "#/definitions/kill_kind"},
        "test_lane": {"$ref": "#/definitions/test_lane"},
        "selection": {"$ref": "#/definitions/selection"},
        "tests": {"type": "array", "items": {"$ref": "#/definitions/stored_test"}},
        "killed_by": {"$ref": "#/definitions/stored_test"},
        "nearest_miss": {
          "type": ["object", "null"],
          "required": ["test", "site_hits"],
          "additionalProperties": false,
          "properties": {
            "test": {"type": "string"},
            "site_hits": {"$ref": "#/definitions/line"}
          }
        },
        "duration_ms": {"$ref": "#/definitions/count"},
        "worker": {"$ref": "#/definitions/worker"},
        "reused_from": {"type": ["string", "null"]},
        "control": {"$ref": "#/definitions/control"},
        "reason": {"type": ["string", "null"]},
        "control_failure": {"$ref": "#/definitions/control_failure"},
        "boots": {
          "type": "array",
          "items": {
            "type": "object",
            "additionalProperties": false,
            "properties": {
              "project": {"$ref": "#/definitions/count"},
              "setup": {"$ref": "#/definitions/count"},
              "start": {"$ref": "#/definitions/count"},
              "tests": {"$ref": "#/definitions/count"},
              "ready": {"$ref": "#/definitions/count"}
            }
          }
        },
        "signals": {"type": "array", "items": {"type": "string"}},
        "origin": {"$ref": "#/definitions/unproven_origin"},
        "verified": {"const": true}
      }
    },
    "stored_test": {
      "type": ["object", "null"],
      "required": ["id", "module", "name", "file", "line", "duration_ms", "outcome"],
      "additionalProperties": false,
      "properties": {
        "id": {"type": "string"},
        "module": {"type": "string"},
        "name": {"type": "string"},
        "file": {"type": "string"},
        "line": {"$ref": "#/definitions/line"},
        "duration_ms": {"type": ["integer", "null"]},
        "outcome": {"enum": ["passed", "failed", "excluded", "skipped", null]}
      }
    },

    "mte_run": {
      "type": "object",
      "required": ["run_id", "verdict", "exit_code", "error", "unmatched_core", "unscored_core", "widened", "followed_by_name", "invalid_mutants", "new_ignores", "new_ignores_since"],
      "additionalProperties": false,
      "properties": {
        "run_id": {"type": ["string", "null"]},
        "verdict": {"enum": ["pass", "fail", "incomplete", "error", null]},
        "exit_code": {"enum": [0, 1, 3, null]},
        "error": {"$ref": "#/definitions/run_error"},
        "unmatched_core": {"type": "array", "items": {"type": "string"}},
        "unscored_core": {"type": "array", "items": {"type": "string"}},
        "widened": {"$ref": "#/definitions/widened"},
        "followed_by_name": {"$ref": "#/definitions/followed_by_name"},
        "invalid_mutants": {"type": "array", "items": {"$ref": "#/definitions/invalid_mutant"}},
        "index_moved_aside": {"type": "string"},
        "unfinished_run": {"$ref": "#/definitions/unfinished_run"},
        "new_ignores": {"$ref": "#/definitions/new_ignores"},
        "new_ignores_since": {"$ref": "#/definitions/new_ignores_since"}
      }
    },
    "mte_mutant": {
      "type": "object",
      "required": ["key", "kill_kind", "test_lane", "selection", "reused_from", "worker", "origin"],
      "additionalProperties": false,
      "properties": {
        "key": {"type": "string"},
        "kill_kind": {"$ref": "#/definitions/kill_kind"},
        "test_lane": {"$ref": "#/definitions/test_lane"},
        "selection": {"$ref": "#/definitions/selection"},
        "reused_from": {"type": ["string", "null"]},
        "worker": {"$ref": "#/definitions/worker"},
        "origin": {"$ref": "#/definitions/unproven_origin"},
        "category": {"$ref": "#/definitions/harness_category"},
        "retry": {"type": "boolean"}
      }
    }
  }
}
```
