# Juggernaut design

The contract every builder follows. Where this file and code disagree, fix one of them in
the same commit. Sources: `docs/research/mutation-plan.md` (D1-D7, I1-I33),
`docs/research/mutare-operators.md`, and the notes in `docs/dependencies/` (cited below as
`deps:<note>`). Measured values are marked [M]; estimates [E]. Nothing here is a time
estimate.

## 1. Goals and non-goals

Goals:

1. Replace Mutare 0.5.1 for notbot (then notbrain) without changing what the gate means:
   same operator families and variant labels, same ignore comments, the core held to
   100%, other files to a threshold.
2. Remove Mutare's three repeated costs: a fresh `mix test` per mutant (D1, warm `:peer`
   pool re-entering ExUnit), whole-suite fallbacks from unattributed processes (D2,
   process-label attribution) and the per-run fixed cost (D3, persistent sandbox,
   incremental compile, coverage index, result cache, warm server).
3. Easy to use: one config file with tiny defaults, an Igniter installer, a small set of
   mix tasks with consistent flags and exit codes.
4. First-class agent use: compact stable JSON, NDJSON streaming, a fast `check ID` loop,
   no silent caps, kill kinds and test locations in every survivor.
5. Data out of the box: an append-only history of runs with phase clocks, a CLI and a
   self-contained HTML dashboard for runs, timings, reuse and trends.
6. Honest numbers: time saved is only reported from recorded durations, and says so.

Non-goals (this version):

- Mutating Erlang sources, OTP, Elixir, or dependencies.
- Post-expansion (abstract-form) mutation (I24), sampling or predictive selection
  (I27-I30), several mutants per VM (I33), sharding across machines (I26).
- Equivalent-mutant detection (I22). Triage is manual and recorded.
- Umbrella projects (Igniter refuses them; HOL-213). An app inside one cannot run in the
  sandbox: its `in_umbrella` deps and its `../../config/config.exs` are not found from
  there. Plain apps do run from the umbrella root when `paths` names their code and the root
  `mix.exs` names their tests (`test_paths`; the workers load the tests Mix names, not those
  of the config key), as on 0.5.2, so the root is not refused (HOL-594; the example
  `umbrella` pins it). Only a `paths` entry that does not exist, as the default `lib` there,
  stops the run (exit 2), with a message that names those two settings.
- Windows-host execution. Juggernaut runs where the project's tests run (for notbot:
  inside `bin/dev`).
- A JSON-Schema validator dependency (deps:mutation-testing-elements).

## 2. Vocabulary

| Term | Meaning |
| --- | --- |
| site | One AST node that an operator can change. |
| mutant | One replacement at one site. Identified by a stable key (§6). |
| switch | The integer that turns one mutant on in a compiled metamutant. Run-local. `0` = all off. |
| metamutant | A module compiled with every mutant of its sites behind the switch (schemata). |
| sandbox | The persistent mirror of the project under `_build/juggernaut/sandbox`. |
| worker | One `:peer` node in the warm pool, with its own test partition and DB. |
| job | One mutant run on one worker: set switch, run selected tests, reset, restore. |
| lane | `inner`, `gate` or `release`: a preset of scope, operators, cache and control (§9). |
| scope | Which functions are mutated: `changed`, `since`, `files`, `full`. |
| core | Files or modules held to `thresholds.core` (default 100). |
| kill kind | Why a killed mutant died: `assertion`, `exception`, `timeout`, `crash`, `boot`. |

## 3. Public surface: mix tasks

All tasks share these rules:

- Options are parsed with `OptionParser` in `strict` mode, then validated with
  NimbleOptions. An unknown or invalid flag is a usage error: message on stderr, exit 2.
  Each task declares its flags once (`Juggernaut.CLI.Task.cli/0`, a
  `Juggernaut.CLI.Options` spec); the same spec renders the `## Options` section of the
  task's moduledoc, which `--help` (or `-h`) prints, exit 0.
- `--format` (where offered) defaults to `human`, or to `JUGGERNAUT_FORMAT` when set.
  Machine formats write only their document to stdout; everything else goes to stderr.
  A `JUGGERNAUT_FORMAT` naming a known format that a task does not offer (for example
  `agent` for `history`) is ignored by that task, so one setting serves every task; an
  unknown value is a usage error naming the variable.
- Errors print `error: <message>` on stderr (then `hint: <hint>` when the error carries
  one) in every format; when the requested format is `agent` or `json`, the error
  document of §5.2 goes to stdout as well, so a caller that drops stdout still sees why.
  A task that writes its document to a file (`mix juggernaut --output`) writes the error
  there too (`Juggernaut.CLI.Task.report_error/2`), so a caller that reads only the file
  sees it.
- Every error has a `category` (a stable name for its cause) and `retry` (whether running
  the same command again, with nothing changed, can help), in the error document after
  `message`; an exit 3 prints them on stderr as `category: <category>; a retry can help`
  (or `...; a retry will not help until the cause is fixed`) after the error and its hint.
  Each place that builds an infrastructure error names both (`Juggernaut.Error`, checked
  over `lib/` by `error_sites_test`); one whose message or output says the database ran
  out of connections is `database`, retryable, wherever it was raised. A run ending with
  harness errors carries them as `summary.error` and on each `not_scored` entry (§5.2).
  The categories and their `retry` are listed in the agent output guide.
- `--run RUN` accepts a run id, `latest` (default) or `latest~N`.
- Mutant id arguments accept a full short id, its hash part alone, or any unique hex prefix
  of 4 or more characters (§6). Ambiguous or unknown: exit 2, listing candidates.
- Every task that runs mutants takes the checkout lock (§7.1); a held lock is exit 3 with
  the holder's pid and run id. With a reachable server (§12) the task attaches instead.

### Exit codes

| Code | Meaning | Examples |
| --- | --- | --- |
| 0 | Gate passed, or a read-only task succeeded. | |
| 1 | Gate failed or incomplete. | survivors over a threshold, a NoCoverage under `no_coverage: :fail`, `--fail-fast` stop, `--budget` or `--max-mutants` left mutants unrun |
| 2 | Usage or configuration error. Nothing was scored. | bad flag, invalid `.juggernaut.exs`, unknown id, unresolvable `base`, git unavailable for a diff scope, credential env refused, `--strict-ignores` with an ignore warning, source file that does not parse |
| 3 | Infrastructure or harness error. Never a verdict. | lock held, an unwritable `--output` path, any exception a task raises (reported as `internal error:` in the requested format), worker boot failed after retries, flaky baseline, selected-tests count mismatch, peer call exception, control failed on a fresh worker, sandbox compile failed outside mutants |
| 131, 143 | Stopped by SIGQUIT or SIGTERM. Never a verdict. | `docker stop`, a cancelled CI job, a service manager |

Precedence when several apply: 2, then 3, then 1, then 0. A run with any `harness_error`
mutant exits 3 even if other mutants survived; its survivors are still reported. Its
last stderr lines, in every format and with `--stream` (`View.Live.harness_errors/1`),
say so: `error: N mutants hit a harness error, so the run exits 3; ...`, then each of the
first ten (`  <id> at <file>:<line>: <first line of its reason>`, the rest counted), then
`survivors: S survived, C with no coverage; ...` and whether the thresholds fail on them,
so exit 3 never hides the survivors.

Stopped by a signal (`CLI.Stop`, 0.6.0). The VM's own handlers (`erl_signal_handler`) end it
with status 0 on SIGTERM (`init:stop/0`) and SIGQUIT (`erlang:halt/0`) [M], which here is
"gate passed": `docker stop`, a cancelled job or a service manager turned half a run into a
pass. `CLI.main/2` traps both while a task runs (`System.trap_signal/2`) and takes the traps
away when it returns 0, so `mix do juggernaut, other` is unaffected. After any other code, or
a raise, the VM is about to end and the traps stay: a signal while an `at_exit` hook runs
would turn the failed gate into 0. The VM's handler still runs
after a trap that returns, so the trap halts the VM itself, in an `after`: 128 + the signal,
as a port reports a death by signal (§10.7). Before that, within 2 s each, since `docker
stop` allows ten: one stderr line, then `Store.Lock.release_own/1`, so a run in another
container need not wait two heartbeats. It releases only a lock a run of this VM took, by
its run id: two containers can share a host name and each be process 1. The halt does not flush: a reader that stopped
reading stdout would hold it up. The workers' VMs, busy ones too, are gone within 0.1 s, as
their input closes [M]. A sandbox compile under way ends by itself when it is done, as after
a SIGKILL. A run attached to a server is the server's, which goes on without its client:
the client's line then says that the run may still finish, and the lock, the server's, stays.
One still in the server's queue is dropped with its client, whose line says that it
waited for its run to start, not that the run never did: the server may start it just before
it sees the client go (`Server.Client.stage/1`: waiting until the frame `{"queued": 0}`). Any other line says
that the exit code is never a verdict, not that there was none: one may be on stdout
already. No report is written:
partial reports are a later feature. Not covered:
- a stop before the task starts (Mix still compiling the project), which exits 0;
- SIGINT (HOL-609), which `:os.set_signal/2` cannot trap: without a terminal the VM's break
  menu reads the end of its input and exits 0 [M]. With stdin held open the menu waits, the VM
  stands still and SIGTERM does not end it [M]. Nothing in a Mix task helps: `set_signal` refuses
  `sigint` [M], the handler is on or off from the VM's start (`+B`), it takes the place of an
  inherited ignore [M], and the menu ends the VM from C, past every hook. A warning at each start without a
  terminal was left out: every CI run and agent would get it for a signal that few send. What
  the run leaves tells instead: an empty `--output` and its mark (§7.2) [M]. With `+Bd` SIGINT kills the VM (130) [M],
  but a VM that is process 1 of a container ignores it, as does one that inherits an ignored
  SIGINT (a script's background job) [M]; with `+Bi` every VM ignores it [M];
- `mix juggernaut.install`, whose exit codes are Igniter's, not `CLI.main/2`'s;
- SIGHUP ends the VM by the signal, 129 [M], and leaves the lock, as SIGKILL (137) does;
- Windows, where signals cannot be trapped.

### `mix juggernaut`

```
mix juggernaut [--changed | --since REF | --full | --files PATH...] [--core] [--lane inner|gate|release]
               [--format human|agent|json|markdown|github] [--stream] [--fail-fast]
               [--max-mutants N] [--budget DURATION] [--workers N] [--no-cache]
               [--dry-run] [--seed N] [--watch] [--page N] [--per-page N] [--output PATH]
               [--strict-ignores] [--require-index] [--no-server]
```

| Flag | Default | Meaning |
| --- | --- | --- |
| `--changed` | on | Every function in files changed vs the merge base of `base` and HEAD, plus uncommitted and untracked files under `paths`. Since 0.5.0 (HOL-138) also the functions that each test file changed since then (edited or deleted, a `*_test.exs` under the test paths) was ever seen to cover: `seen` in the coverage index (§10.5), each with the clauses it has now (`Juggernaut.Plan.Tested`). Until HOL-461 only its one record was read, which a run replaces with what the weakened test covers, so the gate failed once and then passed. A weakened test changes no source file, so before, the changed scope never ran again the code it guarded and the gate passed. A test file the index does not know (no whole run, `--full`, probed the content the base has: no index in a fresh clone, or one built by runs over some files) also gives its conventional source (`test/a/b_test.exs` → `<path>/a/b.ex`, and `test/gates/x_test.exs` → `gates/x.ex` when the test dir mirrors a path by its name, HOL-193) whole, when one exists. Since 0.6.0 (HOL-212) a change since then to a file that can weaken every test without changing a source or test file (`mix.exs`, `mix.lock`, `.juggernaut.exs`, `.gates.exs`; a file in the directory of the project's `config_path` or one it imports with `import_config` a literal path; or a non-test file under the test paths, which for `test_paths: :project` are the ones `mix.exs` sets: test support, `test_helper.exs`, fixtures) adds the core's files as `--core` does, less any core pattern that names nothing, with a `widened_to_core` warning naming the files, sent before the inventory's checks so a refused plan says why it grew, and the files in the run's `scope.widened`; with no core file to add, a `not_widened` warning says to run `--full`. Before, such a commit planned no mutant and the gate passed. Known limits: support outside the test paths, fakes in a path dependency and `priv/` data do not widen it. |
| `--since REF` | | Only the function clauses whose lines changed since `merge-base(REF, HEAD)` (and uncommitted work). Line hunks map to enclosing clauses (I11). With `--files` (or positional files) it is narrowed to those files, named as `--files` names them (globs; `exclude` does not apply): the two intersect (0.5.0, HOL-133; before, they could not be combined, and a project wrapper filtered the report afterwards). `--changed` and `--full` still refuse files. |
| `--full` | | Every file under `paths`, less `exclude`. |
| `--files PATH...` | | These files (globs allowed), whole. Repeatable; also positional args. |
| `--core` | off | Also the decision core (`core`, §4), with any scope: each `.ex` file under `paths` (less `exclude`) that a core glob names, whole; each file holding a module a module pattern names, whole when every module in it is core, else only the clauses of its core modules. A file the scope already selects keeps the wider selection. An empty `core`, or a core pattern that names no such file, is exit 2 (a run that added nothing would look like a run of the core). Recorded as `scope.core` (store, agent `summary.scope.core`, stream, dry run). Added in 0.5.0 (HOL-128) so a release run on the core plus the files changed since the last tag is one invocation rather than a hand-built `--files` list or two runs, each paying the fixed cost. |
| `--lane` | `gate` | Preset (§9). `--full` alone does not change the lane. |
| `--format` | `human` | Output format (§5). `json` prints the mutation-testing-elements report. |
| `--stream` | off | NDJSON events on stdout as they happen (§5.3). Combines with `--format agent` (final document is the last line, as event `report`). |
| `--fail-fast` | off (inner: on) | Stop dispatching at the first mutant that fails a threshold rule. Exit 1. |
| `--max-mutants N` | none | Run at most N mutants, chosen in dispatch order (§10.6). The rest are `pending`; verdict `incomplete`, exit 1. |
| `--budget DURATION` | none | `90s`, `5m`, `1h`. Stop dispatching when elapsed. Same outcome as `--max-mutants`. |
| `--workers N` | config | Pool size for this run. |
| `--no-cache` | off | Do not read or write the result cache (release lane implies it). |
| `--fail-on-empty` | off | Fail (exit 1) a run that measured nothing (0.6.0, HOL-185): rule `empty` for a run that scored no mutant and for each core file planned whole that scored no core mutant (also warned of in every run, `unscored_core`), rule `base` for a `--changed` or `--since` scope that compared HEAD with itself: its merge base is HEAD and the working tree holds no change or untracked file it looked at (uncommitted work on the base branch is measured, so it is not `base`). Off in every lane, so a documentation commit still passes the gate; the release lane keeps it off too (owner decision 2026-12-06), as making it the default there would fail a 0.5.2 release run on a core file of only structs; add the flag to the release command to turn it on. Prior art: PIT `failWhenNoMutations`, Jest `--passWithNoTests`. |
| `--size-ok` | off | Run a plan larger than `plan_limit` (§4). Without it such a plan is exit 2, a usage error whose details are `mutants`, `plan_limit`, `top_files` (`file`, `mutants`) and `estimate` (below, or null). |
| `--dry-run` | off | Plan and mutate only: list mutants (counts by file, operator, ignored, compile-time sites), no sandbox compile, no workers. Exit 0, or 2 on a plan error (a file that does not parse, an ignore error, an ignore warning under `strict_ignores`, git unavailable for a git scope). `human` prints tables; `agent` and `json` print `{"format":1,"kind":"plan","lane","scope","counts":{"files","mutants","ignored","compile_time"},"by_file":[...],"by_operator":{...},"warnings":[...],"size":{"mutants","plan_limit","over","estimate"}}` (keys in that order, operators in registry order). `size` (0.5.0) is the size guard's view: the mutants that would run, `plan_limit` (`"none"` when unset), whether the plan is `over` it, and the estimate [E] from `history/runs.ndjson` (`Juggernaut.Plan.Size`): of up to 20 recent runs that ran a job and ended without an infrastructure error, each run's wall per job (`mutants` plus `boot_lane` phases over the jobs it ran, reused results left out) and fixed phases (`prepare` to `probe`); the estimate is `fixed + mutants × per-job` at their p50, with the lowest and highest (`runs`, `per_mutant_ms`, `fixed_ms`, `wall_ms`, each range `p50`/`min`/`max`), or null with no such run. It carries the selection mix and pool size of the runs it comes from, which is why it is a range and marked [E]. The human text prints it as `estimate [E] ...` and, when over, `over plan_limit (N): a run needs --size-ok or a narrower scope`. A plan does not refuse in a dry run. |
| `--seed N` | random, recorded | ExUnit seed for every job and the baseline. |
| `--watch` | off | Start or attach to the server, run the inner lane on each saved change under `paths`/`test_paths` until interrupted (§12). |
| `--page N`, `--per-page N` | 1, 20 | Pagination of survivors in `human`/`agent`/`markdown` output. Never a silent cap: the output says `N more, see --page 2`. |
| `--output PATH` | | Also write the chosen format's document to PATH; a regular file there is emptied first (0.6.0; not with `--dry-run`), so an empty file or none after a run means that it left no result, never a pass; one that cannot be emptied is exit 3. Whoever asks for the run empties it, before it asks: a client before it attaches, a standalone run before it reads the config, a watch before each change's run; never a server's job, which would take away the document that the client of the job before it is still to read. It is not deleted, so its owner, mode and hard links stay. A symlink, a directory and a device are left alone, and so is a file git tracks (asked in the file's own directory and without `GIT_DIR`, which git sets for a hook in a linked worktree and which would name the wrong file): emptied, it would make a clean checkout look edited to the cache and to `--fail-on-empty`; when the run ends in an error (exit 2 or 3 after the options are read), the error in that format instead (the error document in `agent` and `json`, an `::error` annotation in `github`, the `error:` and `hint:` lines otherwise), replacing what an earlier run left there. |
| `--strict-ignores` | config | Ignore warnings (§8.3) become exit 2 before any mutant runs. |
| `--require-index` | config | Refuse (exit 2) a `--changed` run whose changed test existed at the base when no `--full` run probed any content of it but the current one (0.6.0; `seen` and `whole` in the coverage index, §10.5). `--no-require-index` turns the key off for one run. |
| `--no-server` | off | Never attach to a running server. |
| `--force-unlock` | off | Remove the checkout lock first, whoever holds it (§7.1), and say whose it was. For a run or server whose container was removed before its lock went stale. `mix juggernaut.server` takes it too. |

I1 status (supersedes the E6 and R1 notes, which kept unbuilt surface out of the CLI): a
run renders through the V1 views. The engine calls `on_event` with the §5.3 events as
they happen (`run_started`, `phase_started`/`phase_finished`, `plan`, `mutant`,
`worker` recycles once the jobs are done, `run_finished`); `Juggernaut.CLI.RunOutput`
turns them into the live human view, the NDJSON stream, or the stderr progress of a
machine format whose document is written once at the end. `--stream` combines with
`human` (the stream alone) or `agent` (ending with `report`); with `json`, `markdown` or
`github` it is exit 2, since the document and the stream would both claim stdout. The
`plan` event carries no reuse count: the cache is looked up after the probe, so reuse is
reported by the `reuse` event (0.2.2; before it, `plan` had a `reused` that was always 0),
per mutant (`reused_from`) and in the summary. Every task is built; none exits
"not yet available". `juggernaut.check` offers `human`, `agent` and `json` (the
mutation-testing-elements report of the named mutants). `View.Brief` is gone: its R1
and E7 additions (`not_scored`, `seed`, `weakening`, `recycles`, scope file count,
triage states) moved into `View.Agent` and `View.Human`, and the check mutant object is
`View.Agent.mutant/2`.

Examples:

```
mix juggernaut                                  # gate lane, files changed vs base
mix juggernaut --lane inner --format agent      # advisory, changed functions, agent JSON
mix juggernaut --files lib/notbot/comms/policy.ex --stream
mix juggernaut --lane release --full --format markdown --output cover/mutation.md
mix juggernaut --dry-run --full                 # mutant inventory only (I31)
```

### `mix juggernaut.check ID...`

Re-runs the named mutants now (usually after adding a test), on the server's warm pool if
one is reachable, else on a pool of `min(workers, length(ids))`. The coverage index is
refreshed only for test files changed since it was written. Cache is not written.
Flags: `--format human|agent|json`, `--seed N`, `--no-server`. Exit 0 if every named
mutant is killed (or ignored/equivalent, or does not compile), 1 if any survives, has
no coverage or was not decided (`unproven` or `pending`: 0.6.0, HOL-483), 2 unknown id,
3 harness. The human line of an undecided mutant says why, and that of one that does not
compile says it was not killed.

E6: ids are resolved against the latest scored run (not ended by an infrastructure error, §7.2; none:
exit 2); the named mutants are found again by key in their files as they are now (a mutant whose code
changed is exit 2, "run mix juggernaut again"); they run the gate lane's way (control
on, no reconfirmation, no fail-fast) and the check records no run, so `latest` stays the
run the ids came from. With a running server (§12) the check runs on its warm pool;
`--format json` is the mutation-testing-elements report of the named mutants.

```
mix juggernaut.check 4be1c09 Grant.check/2:relational:91aa0e2 --format agent
```

### `mix juggernaut.explain ID`

Shows one mutant from a run: location, operator and variant, unified diff, function source
excerpt, status and kill kind, killing test (file:line) or tests that ran and passed, the
selection reason, nearest miss, ignore or triage entry, cache source, duration.
Flags: `--run RUN`, `--format human|agent`. Exit 0, or 2 for unknown id or run.

V2 (`Juggernaut.View.Explain`): the excerpt is read from the working tree as it is now
(`Juggernaut.CLI.Inputs`; the run stores no source), and the human output says so. The
agent document is `{"format":1,"kind":"explain","run_id","mutant"}`, `mutant` being the
§5.2 survivor object followed by `key`, `kill_kind`, `killed_by` (`{id,name,ms}`),
`duration_ms`, `reused_from`, `control`, `reason`, `ignore` and `triage` (the summary's
triage claims on this mutant). A mutant without a result is shown as `pending`. Mutant ids
are resolved by `Juggernaut.View.find_mutant/2` (exact id first, then hash prefix).

### `mix juggernaut.survivors`

Lists survivors (and NoCoverage) of a run. Flags: `--run RUN`,
`--group-by module|file|operator` (default `file`), `--format human|agent|markdown|github`,
`--page N`, `--per-page N`, `--core-only`. Exit 0 (it reports; it does not gate).
Timeouts are scored with the setting the run was scored with (`Summary.timeouts`), so
the listing matches the run's own page 1 after `.juggernaut.exs` changes; a run recorded
before the setting was kept uses the current config.

V2 (`Juggernaut.View.Survivors`): groups holding a core mutant first, then by name; one
page of the whole ordered list is shown and every group heading gives the group's total
(and how many are on this page when it is split). The next-page command repeats
`--group-by` and `--core-only` when they differ from the defaults. Agent document:
`{"format":1,"kind":"survivors","run_id","group_by","core_only","counts":{survived,
no_coverage,timeout},"groups":[{"key","core","total","survivors"}],"page":{"page",
"per_page","pages","total","more","past_end","next"}}`; a page past the last one is
named so in every format (human and markdown name the last page, agent sets `past_end`
and gives `pages`). `--format
github` prints every survivor as an annotation, as `mix juggernaut --format github` does;
grouping and paging do not apply to it (annotations are not paged).

### `mix juggernaut.history`

One row per run, newest first: id, date, actor, lane, scope, commit (+dirty), mutants,
score, verdict, wall time, reused results and their recorded time. Flags: `--limit N`
(default 20), `--format human|json`, `--lane`, `--since DATE`. Exit 0.

V2 (`Juggernaut.View.History`): the wall time is the record's `finished_at` minus
`started_at` (the history record has no `wall_ms`). After the rows, trends over the runs
shown, oldest to newest, as sparklines (`▁`..`█`, scaled from the smallest to the largest
value; equal values at mid height; a missing value is a space) of the run score, mutants,
wall time and reused results, each with its first and last value. When `--limit` hides
runs the output says how many and gives the command that shows them. Lines the reader
skipped are listed with their reason. `--since` that is not `YYYY-MM-DD` is exit 2. JSON:
`{"format":1,"kind":"history","total","shown","more","next","runs","trends","skipped"}`,
each run its record (keys sorted) plus `wall_ms`.

### `mix juggernaut.profile [RUN]`

Where a run's time went: phase clocks; per-mutant duration p50/p90/p99/max by selection
reason (`tests`, `file`, `suite`, `boot`); slowest tests by recorded time; worker
utilisation and recycles (count and reason); cache reuse; selection misses found by cold
reconfirmation. Flags: `--format human|json`. Exit 0, or 2 unknown run.

V2 (`Juggernaut.View.Profile`): a "job" is a mutant whose result has a selection other
than `none` and no `reused_from`; reused results are reported only under reuse, with
their recorded time, never in the percentiles, test costs or worker times. Percentiles
use the nearest rank. Fallbacks: for `file`, `suite` and `boot`, the number of mutants,
their time, the cause (the §10.5 selection rule that applies) and the functions whose
mutants fell back, costliest first; `Result` records no finer cause than its selection.
Tests are ranked by their summed duration across jobs, with their job and kill counts
(the ten costliest, and the output says of how many). Worker share = busy time / the
`mutants` phase. Selection misses are the results with selection `reconfirm`.

### `mix juggernaut.compare RUN_A RUN_B` and `--mutare REPORT.json`

Pairs mutants by stable key and reports status changes (with the blocking class
"killed in A, not killed in B" on core listed first: survived, not covered, pending or
any other status that is not a kill), counts, scores, phase clock deltas and
per-mutant duration deltas. With `--mutare REPORT.json` the imported report is the
baseline A and the run is B, so the blocking class reads "Mutare killed, Juggernaut
did not" (N1). Pairing is by file, location, `mutatorName` and replacement
(deps:mutation-testing-elements); unpaired mutants are listed; scores are shown under both
formulas (Stryker, which Juggernaut uses, and Mutare's, which leaves NoCoverage out); an
input with `Pending` is refused (exit 2) unless `--allow-pending`. Mutare `statusReason`
kills are imported as killed, flagged in doubt. Flags: `--format human|json|markdown`.
Exit 0 (no gating), 2 on unreadable input.

V2 decisions (`Juggernaut.Compare`, `Juggernaut.Import.MTE`, `Juggernaut.View.Compare`):

- The report is A, not B as first written here: the report is the baseline the run is
  checked against, and the blocking class must name a baseline kill the run lost.
- Pairing uses the replacement, not the variant label: mutation-testing-elements has no
  variant field and Mutare writes none. First pass: file, start, end, family and
  replacement with whitespace removed; second pass, for what is left: file, start, end and
  family when exactly one mutant remains on each side. Several left at one place stay
  unpaired rather than being guessed.
- F0 (B7: on notbot 46 of 397 stayed unpaired, so a status difference on them would
  have gone unseen): the tool's own name in a replacement (`mutare`, `juggernaut`) reads
  as one; then near passes for what is left, counted as `near`: the same family on the
  same line, as many on each side, at distinct columns on at least one side, paired in
  column order (convention columns one apart; pattern_wildcard at the clause start or at
  each variable); then the single mutant of a family left in a file on each side, at
  most three lines apart (a pipe's call_removal). On the notbot trial this left 24
  unpaired, all real inventory or family differences.
- Blocking: killed in A and `survived` or `no_coverage` in B, core on either side (a
  report knows no core, so the run's flag decides).
- Durations: wall and phases as each run measured them (a report has neither); per-mutant
  time summed over the pairs both sides ran (killed or survived, not reused), as recorded;
  the ten largest per-mutant changes are listed with "N of M that changed". Every status
  change and unpaired mutant is listed.
- Report ids are shown as `#<id>` (run-local). A report entry with an unknown status,
  no `mutatorName` or no location is exit 2 naming the file.
- E1 (test lanes, §10.6): each entry keeps its kill's `test_lane` (read from our own
  export's `juggernaut.test_lane`; `nil` from any other tool), each side counts its kills,
  as scored, that only an integration test made (`integration_only`), and `lane_changes`
  lists the pairs killed on both sides by a different known lane. A kill that moved from
  a unit test in A to only an integration test in B is not blocking (the gate counts it
  killed), but it names a unit test that stopped catching the change. Human and Markdown
  show the row and the section only when there are some.

### `mix juggernaut.report`

Writes the self-contained HTML dashboard (§11) to `_build/juggernaut/report/index.html`
(or `--output PATH`, relative to the project) from the store: `--run RUN` selects the run
shown (compared with the run recorded before it), `--limit N` (default 50) how many history
records feed the trends, ending with the selected run when the history holds it. Prints the
path. No network requests in the page: inline CSS/JS, data embedded as JSON. Exit 0; 2 for
an unknown run or invalid config; 3 when the page cannot be written.

### `mix juggernaut.triage ID --equivalent --reason TEXT`

Records a triage claim in the versioned triage file (§7.4). Also: `--revoke ID`,
`--ack ID --as NAME` (human acknowledgement for a core claim), `--list`.
`--reason` is required and non-empty. The claim records the function's AST hash; it lapses
when the function changes. Exit 0, 2 on unknown id or missing reason.

E7: `ID` names a mutant of the latest scored run (not ended by an infrastructure error, §7.2; none:
exit 2); `--revoke` and
`--ack` name a claim in the file the same way (short id, hash part, unique prefix, key).
`by` is `JUGGERNAUT_ACTOR` (trimmed; `null` when unset). `--ack` is refused (exit 2)
when the `--as` name or `JUGGERNAUT_ACTOR` starts with `agent`: the rule that agents
never acknowledge is enforced, not only documented. `--list` prints one line per claim:
id, state (`applies`, `unacked`, `lapsed`, `unmatched`, judged against the source now; a
claim is `unacked` only by its recorded `core`), reason, `by` and the ack. `unmatched`
(HOL-601) is a claim whose key no mutant has, as the code, the config and the mutator are
now: `--list` reads the config and mutates the claims' files to tell. A claim in a file that
does not parse is `lapsed`.
A malformed triage file (not JSON, another format, an entry without `key`, `id`, `file`,
`reason` or `function_hash`) is a config error, exit 2, for this task and for runs.

### `mix juggernaut.advise [RUN]` (E2)

Advice from the data Juggernaut already keeps: the run's results (`RUN`, default the
latest scored run), the coverage index (§10.5) and the warm/fresh pairs (§10.8). No
mutant runs unless `--verify` is given. `Juggernaut.Advise` (pure), `.Advise.Tags`,
`.View.Advise`.

- Mutants by category, from their selection: `unit` (`tests`, `reconfirm`), `startup`
  (`boot`, or `warm_first` once a declaration settled it), `integration` (`suite`,
  `file`), `uncovered` (`no_coverage`), `unscored`; and per module, the most fallbacks
  first. `integration_only` counts the kills only an integration test made, where the
  run has two-stage test lanes.
- Each boot-set function: its pairs at the current code (from the run and from
  `--verify`; `stale` counts those at another hash) and one advice: `declared` (a
  declaration applies), `unsafe` (a pair disagrees), `boot_only` (no test runs it after
  boot: no index label for any of its mutants), `declare` (pairs, none disagreeing),
  `verify` (no pair at this code).
- Each probed test file: `observed` from its index record (`integration` when a hit of
  its job had no owner, `{:none, _}`; `startup` when it hit a boot-set site; else
  `unit`), `declared` from the test lanes (`test_lanes.integration` tags and paths;
  default the tag `integration` and `test/integration/**`; `--integration-tag`
  replaces the tags). Tags are read from the source (`@moduletag`, `@describetag`,
  `@tag`, and the `using` block of a case template under the test paths that the file
  `use`s). Misclassified: declared unit and observed integration, or declared integration
  with every hit owned by its own tests.
- Seams: `startup_only` (a function only the app start runs; for a process start, let
  tests start their own instance), `boot_state` (an unsafe function: pass the value in),
  `unowned_process` (code reached from a process no test owns, by module, with the
  causes: decide in the caller, or carry `$callers`), `file_level` (`setup_all`,
  `on_exit`: set the state up per test).
- `next` (agent document) lists the `--verify` commands an agent may run;
  `for_a_person` the `--warm-safe` and `--ack` commands only a person may.
- `--verify [--function F]... [--sample N] [--seed N]`: up to N (default 5) boot-set
  mutants per function that tests reach after boot, chosen by the seed, run through
  `Engine.check/1` with `warm_safe: false`, so each is tried warm and decided on a fresh
  boot; the pairs are merged into `advise/verified.json` (a pair seen again is kept once;
  two different outcomes of one mutant at one hash are both kept). Exit 3 when a mutant
  hit a harness error, else 0.
- `--warm-safe F --reason TEXT` (a person: refused when `JUGGERNAUT_ACTOR` starts with
  `agent`), `--ack F --as NAME` (a person), `--revoke F`, `--declarations`. `F` is
  `MOD.FUN/ARITY`. Declaring needs evidence at the current hash that allows it (§10.8);
  otherwise exit 2, naming the disagreeing mutants or the `--verify` command to run.

### `mix juggernaut.server`

Starts the single warm daemon for this checkout (§12): one pool, a job queue, file
watching optional (`--watch`). Flags: `--workers N`, `--idle-timeout DURATION` (default
`30m`; `0` = never), `--stop` (stop a running server), `--status`. Exit 0 on clean stop,
2 if one is already running (prints its address), 3 when it cannot start (lock held,
cannot listen); the pool boots with the first run, so a pool boot failure is that run's
exit 3. A server ended by SIGTERM exits 143, and a client whose run it held exits 3.

### `mix juggernaut.install` (Igniter)

Run as `mix igniter.install juggernaut` or `mix juggernaut.install`. Adds
`{:juggernaut, "~> X.Y", only: [:dev, :test], runtime: false}`, creates `.juggernaut.exs`
(skipped with a notice if present), appends `/_build/juggernaut/` to `.gitignore` unless
`_build` is already ignored (the triage file is committed, so it is never ignored), and
with `--agents` writes a marked `<!-- juggernaut:start -->`/`end` section
in AGENTS.md (replaced only when it is a section some release wrote, `Install.agents/1`;
other text between the markers, or a missing end marker, stops the task with the lines to
move, HOL-194) and the agent skill `.claude/skills/juggernaut/SKILL.md`
(`Install.skill/0`; the file is Juggernaut's and is written again when it differs; E4). `--from-mutare` converts `.mutare.exs` `call_routes` (`:raw` → `raw_calls`,
`:skip` → `skip_calls`; other treatments are a warning naming the route). A `:raw` route
with an arity lists every position, 0 included, so the value piped in stays as written,
as in Mutare; one without an arity becomes a whole entry, which mutates the piped value,
and a notice per route says so (`Config.Mutare`). When
`ecto_sql` is a dependency the created config lists the Ecto raw calls (§13): `from`,
the query macros a pipe chains after it and the schema macros
(`Install.ecto_raw_calls/0`; 0.5.2 widened it from `from`, `schema` and `embedded_schema`
once an entry without positions stopped hiding the value piped in, HOL-172). Since 0.6.0
(HOL-191) a query macro is listed for each arity with every position but 0, so the query
it is given is mutated in the direct form too, as it is when piped in; `from`, `dynamic`
and the schema macros, which take no query, stay whole. The
configuration guide's example lists the same entries (a test holds them equal).
E1: the created config names the integration test lane (`test_lanes`, §10.6): the
`:integration` tag plus the conventional integration tags its test files set
(`Install.integration_tags/1`: `@tag`, `@describetag` or `@moduletag` as `:name` or
`name: true`, for `integration`, `external`, `e2e`, `end_to_end`, `acceptance`, `feature`,
`browser`, `db`, `database`, `network`, `system`; only those names, so nothing read
becomes an atom), with a notice naming the ones found. Mutare has no test lanes, so
`--from-mutare` writes the same entry.
No test helper hook is needed: workers load `test/test_helper.exs` themselves. Idempotent:
a second run makes no change (`--check` exits 0). Without Igniter the task prints how to
add it and exits 2. Igniter's own `--check` codes are Igniter's (deps:igniter).

## 4. Configuration: `.juggernaut.exs`

Optional. Evaluated with `Code.eval_file/1`; it must return a keyword list. Checked in
this order, each failure an exit 2 naming the file: not a keyword list; a key given twice
(checked before NimbleOptions, whose message for that case misleads); NimbleOptions
validation (unknown keys reported together, nested errors with their path).
Every nested group has `default: []` so nested defaults fill in (deps:nimble_options).

```elixir
# .juggernaut.exs (every key optional; these are the defaults)
[
  paths: ["lib"],
  exclude: [],
  plan_limit: 5_000,
  test_paths: :project,             # the Mix project's :test_paths
  core: [],
  thresholds: [core: 100, changed: 80, per: :file],
  no_coverage: :count,
  timeouts: :killed,
  base: "main",
  workers: :auto,
  worker_schedulers: 2,
  spares: true,
  operators: :default,
  ignore_prefixes: ["juggernaut:ignore", "mutare:ignore"],
  strict_ignores: false,
  raw_calls: [],
  skip_calls: [],
  arid_calls: [],
  bisect: 32,
  timeout: [multiplier: 3.0, min_ms: 1_000],
  test_lanes: [integration: [tags: [:integration], paths: ["test/integration/**"], timeout: []]],
  env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}],
  worker_setup: :test_alias,
  lasting_supervisors: [],
  lasting_servers: [],
  connections: [budget: :none, per_worker: :auto],
  cache: true,
  cache_inputs: :tracked,
  cache_env: [],
  refuse_env: :secrets
]
```

| Key | Type | Meaning and validation |
| --- | --- | --- |
| `paths` | list of strings | Source roots to mutate (`.ex` only). Must exist. |
| `exclude` | list of globs | Files never mutated. |
| `plan_limit` | pos int or `:none` | The size guard (0.5.0, HOL-129; `Juggernaut.Plan.Size`): a run whose plan holds more mutants that would run (not ignored) than this is refused with exit 2 after the plan, before the compile, naming the count, the five largest files and an estimate from the run history, unless `--size-ok`, or `--max-mutants N` with N within the limit. `:none` sets none. Default 5,000: the largest runs meant as a gate that were measured hold 1,665 to 3,193 mutants (the cores of the three projects and of Juggernaut, an eight-file adoption), and whole-tree plans 19,901 (notbrain), 30,620 (notbot) and 31,877 (notcomputer); one of those ran unbounded for an hour. 5,000 leaves room above the first for a release scope (core plus the files changed since a tag) and sits well under the second. Not in the fingerprint: it decides whether a run starts, not how a mutant is judged. Editing it still drops the cache: a tracked `.juggernaut.exs` is a cache input (§7.3). |
| `test_paths` | `:project` or list | Where tests are. |
| `core` | list | File globs (`"lib/a/b.ex"`, `"lib/core/**"`) or module patterns (`MyApp.Core`, `"MyApp.Core.*"`). A pattern matching nothing is a config error (exit 2) in every run, whatever its scope (0.6.0, HOL-186), checked against the project's files rather than the scope's so an empty diff still passes; under `unmatched_core: :warn` it is the 0.5.2 warning (HOL-176: before, only `--core` noticed, so a typo held that code to `changed`), listed in the run's `scope.unmatched_core`; with `--core` it is exit 2 either way. |
| `unmatched_core` | `:error` \| `:warn` | What a `core` pattern matching nothing does (0.6.0, HOL-186): `:error` (default) stops every run with a config error; `:warn` keeps the 0.5.2 warning. The opt-out follows ESLint's `--no-error-on-unmatched-pattern`; the check against the project tree, not the diff, follows Infection and cargo-mutants. Not in the fingerprint. |
| `thresholds` | keyword | `core` 0..100 (default 100), `changed` 0..100 (80), `per` `:file` (each non-core file on its own, as notbot's gate) or `:run`. |
| `no_coverage` | `:count` \| `:fail` | `:count`: NoCoverage counts against the score (Stryker). `:fail`: any NoCoverage fails the gate (notbot). |
| `timeouts` | `:killed` \| `:survived` | How a `timeout` kill is scored. notbot: `:survived`. |
| `unproven` | `:fail` \| `:warn` | `:fail` (0.6.0, HOL-182): each core file with a mutant the build left `unproven` (`origin: :build`) fails the rule `unproven`. `:warn`: counted and warned of only, as in 0.5.2. Not in the fingerprint: it judges the run, not a mutant. Editing it still drops the cache: a tracked `.juggernaut.exs` is a cache input (§7.3). |
| `base` | string | Git ref for `--changed`. `JUGGERNAUT_BASE` overrides. Unresolvable: exit 2 (no silent fallback). |
| `require_index` | boolean | `--require-index` for every run (0.6.0), default `false`: such a test is then followed by what the index has seen and by name, with a `test_followed_by_name` warning and an entry in `scope.followed_by_name` (neither for a test added since the base). Not in the fingerprint: it decides whether a run starts. |
| `workers` | `:auto` or pos int | `:auto` = `min(8, max(1, div(System.schedulers_online(), worker_schedulers)))`. |
| `worker_schedulers` | pos int | `+S` per worker. Also caps pools sized from `schedulers_online` (notbot: pool 4). |
| `spares` | boolean | Parked spare VMs (D4, §10.5): a pool worker that has recycled keeps one, and each boot-lane slot keeps one, so a recycle or a boot-lane job skips the VM start and the project load. A parked VM holds no database connection. `false`: every boot starts a VM. |
| `operators` | `:default`, `:all` or list | `:default` = all 47 families. A non-empty list (an empty one is an error) holds family atoms or categories (`:operator`, `:literal`, `:call`, `:condition`, `:function`, `:pattern`, `:clause`, `:otp`). Unknown name: error listing valid names. |
| `ignore_prefixes` | list of strings | Comment prefixes recognised (§8.3). |
| `strict_ignores` | boolean | Ignore warnings are exit 2. |
| `raw_calls` | list | `{Mod, :fun}`, `{Mod, :fun, arity}`, `{Mod, :fun, arity, [pos]}`: the listed arguments never mutated; with none listed, the arguments in the brackets, while the value piped in (position 0) is mutated. Mutare's whole `:raw` also keeps the piped value, so it is the entry listing every position, 0 included. `Mod` may be `:*`. |
| `skip_calls` | list | Same shapes without positions: the call, its arguments and its piped upstream are never mutated (Mutare `:skip`). |
| `arid_calls` | list | Extra calls whose arguments the inner lane skips (§9.1). |
| `bisect` | pos int | Poison isolation's compile budget per function (§10.4; 0.5.2, HOL-171; per function from 0.6.0, HOL-180), default 32. Mutants not proven either way when it runs out are `unproven`. Not in the fingerprint: it decides which mutants are proven to compile, not how a mutant is judged. Editing it still drops the cache: a tracked `.juggernaut.exs` is a cache input (§7.3). |
| `bisect_file` | pos int | The cap on poison isolation's bisect compiles for a whole file, across bisections (0.6.0, review D-5; `Unit.bisect_compiles`), default 128: four functions' whole budgets, and four times 0.5.2's budget of 32 for the file. Past it, the mutants not yet proven are `unproven` (origin `:build`), never dropped, with the reason "poison isolation stopped after N compiles of the file's mutants (<file>'s bisect_file budget)"; a file with none left is compiled as written. Not in the fingerprint, as `bisect`. Editing it still drops the cache: a tracked `.juggernaut.exs` is a cache input (§7.3). |
| `timeout` | keyword | `multiplier` (float > 1.0), `min_ms` (pos int). §10.7. |
| `test_lanes` | keyword | E1, E3: `integration`: `tags` (atoms; a test with one set, by `@tag`, `@describetag` or `@moduletag`, to anything but `false` or `nil`), `paths` (globs of test files) and `timeout` (`multiplier`, `min_ms`; a key left out is the top-level `timeout`'s). Every other test is a unit test. A mutant runs its unit tests first and its integration tests only when they all pass (§10.6). `tags: [], paths: []` turns the lane off. |
| `env` | list of `{name, template}` | OS env for each worker, set through `:peer` `env:` before config loads. `${NAME}` is the controller's value (empty if unset), `{worker}` the worker index, or `boot<slot>` for a boot-lane worker (§10.8). |
| `worker_setup` | `:test_alias` or list of strings | Mix tasks run once per worker before app start, each retried 4 times before exit 3. `:test_alias` = the string steps of the project's `test` alias other than `test` (a Phoenix project: `ecto.create --quiet`, `ecto.migrate --quiet`); a function alias gives none (E4: notbot's is `&test/1`, so notbot lists its steps). The databases these steps create per partition are kept after the run, to be reused by the next (0.5.0: Juggernaut names the partition but cannot know how a project's databases are dropped, and dropping them would make every run create and migrate them again); a throwaway checkout drops them itself, as the configuration guide shows. |
| `lasting_supervisors` | list of atoms | F0 (B1). Registered supervisors under which tests may leave state that is meant to last: a pool started on first use (`Req.FinchSupervisor`), sessions or watchers the app keeps (notbot: `Notbot.Sessions.Supervisor`, `Notbot.Computers.WatcherSupervisor`). Their subtrees are not drift (§10.5); a supervisor not running is ignored. |
| `lasting_servers` | list of modules | Project servers (workers of the app's tree whose module is one of these) whose state tests change but no later test reads: state keyed by each test's own fresh ids, a debug ring. They are left out of the snapshot (§10.5), so their state is never residue: a probe job that changed it does not recycle its worker, and a survivor found after it is not run again on a fresh worker. A memo must never be listed: a value it kept can spare a mutant (`Mix.Tasks.JuggernautLastingServersRunTest`). |
| `connections` | keyword | `budget` (`:none` or pos int): database connections all workers may hold together; `per_worker` (`:auto` = 2 × `worker_schedulers`, or pos int). The pool is cut to `div(budget, per_worker)` workers; a budget below one worker is exit 2 (E4, I3). |
| `cache` | boolean | Per-mutant result cache (§7.3). |
| `cache_inputs` | `:tracked`, `:all_tracked` or list of globs | Files besides the code and the tests that cached results rest on (§7.3). `:tracked` (default) = every git-tracked file but the compiled Elixir sources under `paths` (`.ex`), the files under the test paths, the triage file and the documentation (root `*.md`, `docs/**`, `.github/**`); `:all_tracked` = the same with the documentation (the 0.4 default); a list of globs narrows it, for a project whose tests read only known data files. |
| `cache_env` | list of variable names | Environment variables whose values join the cache's globals (§7.3); a hash of each value is kept, never the value. |
| `refuse_env` | `:secrets`, list of regex strings, or `[]` | A run refuses (exit 2) when a set, non-empty env var name matches. Names only are printed. `:secrets` = notbot's pattern (`API_KEY`, `TOKEN`, `SECRET`, `PASSWORD`, `PASSWD`, `CREDENTIAL`, `PRIVATE_KEY`, `ANTHROPIC`, `OPENAI`, `XAI_`, `AWS_`). |

Config fingerprint: SHA-256 over the validated config (canonical `term_to_binary` of the
sorted keyword), Juggernaut's version, Elixir/OTP versions and `mix.lock`. The
`JUGGERNAUT_BASE` override is applied after fingerprinting: the base chooses which
mutants run, not how one is judged, so it never invalidates cached results. `plan_limit`,
`unmatched_core`, `require_index`, `bisect`, `bisect_file` and `unproven` are left out of the fingerprint for the same reason, but that keeps
no cached result when one is edited: a tracked `.juggernaut.exs` is a cache input (§7.3,
`cache_inputs`), so any edit of the file drops the cache (review D-2; so on 0.5.2 too).

Loading (E1): a file that does not evaluate (syntax error, raise, throw, exit) is also a
config error; a `paths` entry that is not a directory is `:paths entry "src" does not exist`.
`operators` names are checked against `Juggernaut.Operators.Catalog`. Nested groups are
returned in schema order (`thresholds: [core:, changed:, per:]`, `timeout:
[multiplier:, min_ms:]`, `connections: [budget:, per_worker:]`). `Config.refused_env/2` and `check_env/2` apply `refuse_env`;
`Config.workers/2` resolves `:auto`.

Example error: `.juggernaut.exs: invalid value for :core option: expected one of 0..100,
got: 200 (in options [:thresholds])` then exit 2.

## 5. Output formats

### 5.1 Human

TTY: a live progress line (mutants done/total, killed, survived, workers busy, elapsed)
redrawn on stderr; survivors printed as they arrive. Non-TTY: one line per survivor and per
phase, no redraws. The summary ends with the verdict, the threshold rules that failed, new
ignores and triage claims, and `Reused N results (recorded run time X s)` when any.

V1 (`Juggernaut.View.Live`, a pure reducer over the §5.3 events, and `View.Human`): the
progress line shows the current phase, mutants done of the planned total, killed,
survived, the pool size and elapsed time. It shows the pool size, not "workers busy": the
events carry no job-dispatch event, so busy workers cannot be derived; a dispatch event can
be added with the runner (E6) without changing the stream format. Each survivor (diff,
tests that ran with `file:line` and time, nearest miss, `verify` command) goes to stdout
when its mutant finishes; progress, phase, plan, recycle and warning lines go to stderr.
Colour only with the `ansi` option (the task sets it for a TTY), so a pipe or file gets no
control sequences. The reuse line adds its basis: `Reused 1 result (recorded run time
3.0 s; from the recorded durations of the reused results, not measured in this run)`.

### 5.2 Agent JSON (`--format agent`), format 1

One JSON document, keys in this order (built with `Jason.OrderedObject`), UTF-8 only
(invalid bytes replaced with U+FFFD before encoding). Stable: a key is never renamed or
removed within format 1; new keys may be added.

```json
{
  "format": 1,
  "kind": "run",
  "summary": {
    "run_id": "20261123T150102Z-7f3a",
    "verdict": "fail",
    "exit_code": 1,
    "lane": "gate",
    "scope": {"kind": "changed", "base": "main", "files": 3, "core": false},
    "commit": "84d4297", "dirty": true,
    "counts": {"mutants": 412, "killed": 380, "survived": 9, "no_coverage": 1,
               "timeout": 2, "ignored": 18, "equivalent": 1, "compile_error": 1,
               "unproven": 0, "harness_error": 0, "pending": 0, "reused": 120},
    "kill_kinds": {"assertion": 301, "exception": 70, "timeout": 2, "crash": 1, "boot": 8},
    "signal_deaths": {},
    "score": {"run": 97.4, "core": 100.0,
              "files": {"lib/notbot/brain/client.ex": 83.8}},
    "thresholds": {"core": 100, "changed": 80, "per": "file"},
    "failures": [{"rule": "changed", "file": "lib/notbot/brain/client.ex",
                  "score": 78.0, "threshold": 80}],
    "new_ignores": [{"file": "lib/x.ex", "line": 12, "prefix": "juggernaut:ignore",
                     "filter": ["integer:zero"], "reason": "retry count"}],
    "triage_claims": [{"id": "Grant.check/2:relational:4be1c09", "core": true,
                       "acked": false}],
    "durations_ms": {"wall": 41230, "phases": {"plan": 210, "sync": 95, "compile": 3120,
                     "pool_boot": 2600, "probe": 9800, "mutants": 24900, "report": 60}},
    "reused": {"results": 120, "recorded_ms": 51200, "basis": "recorded durations of the reused results",
               "miss": {"globals": null, "mutants": {"new": 40, "code": 12}, "unkeyed": []}},
    "cache_written": {"written": false, "entries": 0, "reason": "the inner lane only reads the cache"}
  },
  "survivors": [
    {
      "id": "Client.backoff/1:integer:0a91c3e",
      "status": "survived",
      "core": false,
      "file": "lib/notbot/brain/client.ex", "line": 106, "column": 22,
      "function": "Notbot.Brain.Client.backoff/1",
      "operator": "integer", "variant": "pred",
      "diff": "@@ -106 +106 @@\n-    min(attempt, 10)\n+    min(attempt, 9)\n",
      "excerpt": {"start_line": 104, "lines": ["  defp backoff(attempt) do", "..."]},
      "selection": "tests",
      "selection_reason": null,
      "tests_ran": [{"id": "test/notbot/brain/client_test.exs:88",
                     "name": "test backoff caps at a minute", "ms": 14, "passed": true}],
      "nearest_miss": {"test": "test/notbot/brain/client_test.exs:88", "site_hits": 3},
      "suggested_test_file": "test/notbot/brain/client_test.exs",
      "verify": "mix juggernaut.check 0a91c3e --format agent"
    }
  ],
  "page": {"page": 1, "per_page": 20, "total": 10, "more": 0, "next": null}
}
```

- `survivors` holds `survived` and `no_coverage` (with `tests_ran: []`), core first, then
  by file and line. Timeouts scored as survived (config) are included with
  `"status": "timeout"`.
- `selection_reason` (F0, after `selection`): why the job ran the tests it ran, from
  `Coverage.Selection` (a `file` selection names the file and counts the tests of other
  files that ran with it, so a 57-test job is never read as one file); `null` for a
  `tests` selection.
- `nearest_miss`: the covering test that executed the mutated site most times and passed;
  `null` when nothing covered it. Nothing records it yet, so it is always `null` today.
- `suggested_test_file`: the test file of the nearest miss, else the conventional path
  (`lib/a/b.ex` → `test/a/b_test.exs`) when it exists, else `null`.
- `excerpt` (V1): the source lines from the nearest `def`/`defp`/`defmacro(p)` head at most
  20 lines above the mutant (else 3 lines above) to 3 lines below; `null` when the source
  was not supplied. The mutant carries no function range, so the head is found by text.
- Summary keys added in V1 (allowed within format 1): `advisory` after `exit_code`. Every
  `failures` entry has all five keys (`rule`, `file`, `mutant_id`, `score`, `threshold`),
  `null` when not applicable, so its shape never varies. `new_ignores` and
  `triage_claims` entries have their keys sorted. A run without a summary renders with
  `verdict: null` and zero counts.
- Views are pure (V1): the caller passes what a run does not hold as view options
  (`Juggernaut.View`): `thresholds`, `timeouts`, `page`, `per_page`, `sources` (file →
  original text), `test_files` (existing test files), `ansi`, `report`, `ci`.
- When more survivors exist than the page: `"more": N, "next": "mix juggernaut.survivors
  --run RUN --page 2 --per-page P --format agent"`.
- R1: after `survivors`, `not_scored` lists every `harness_error`, `compile_error`,
  `unproven` and `pending` mutant (`id`, `status`, `file`, `line`, `function`, `operator`, `reason`,
  and from 0.6.0 `origin`, why an `unproven` one was not decided),
  never paged, so an agent that gets exit 3 or an incomplete run sees which mutants and
  why. `summary.scope.files` is the number of files with mutants (as the human summary),
  not the length of the `--files` list.
- `check` and `explain` emit `"kind": "check"` / `"kind": "explain"` with the same mutant
  object shape (an explained killed mutant adds `killed_by` and `kill_kind`). Each
  `check` mutant adds `survivor`: whether it counts as a survivor, as the gate scores it
  (`true` for a `killed` mutant of kill kind `timeout` under `timeouts: :survived`, whose
  human line says so).
- Errors (exit 2/3) emit `{"format":1,"kind":"error","exit_code":2,"error":{"type":"config",
  "message":"...","category":"config","retry":false,"file":".juggernaut.exs"}}`.
- 0.5.0: `summary.error` (after `advisory`) is `null`, or for a run that ends with harness
  errors `{"category", "retry", "message"}` (`View.harness_error/2`: the category the
  harness errors share by `Error.reason_category/1`, else `harness_error`; `retry` only
  when each can pass). Each `not_scored` entry adds `category` and `retry` after `reason`
  (`null` but for a harness error), and the `check` document `error` after `exit_code`.
- E7: `summary` also holds `new_ignores`, `triage_claims` (each `id`, `core`, `acked`,
  `state`: `applies`, `unacked` or `lapsed`, `reason`, `by`), `weakening` (each `kind`,
  `file`, `detail`, `commit`: tests weakened since a cached result's commit) after
  `failures`, and `reused` (`results`, `recorded_ms`, `basis`) after `durations_ms`. The
  human summary prints `Reused N results (recorded run time X s)`, one `Triage:` line per
  claim and one `Weakened tests since <commit>:` line per finding.
- I1 (the V1 view now renders runs): `summary` also holds `seed` after `dirty` and
  `recycles` (the number of worker recycles) after `reused`; the human summary prints the
  triage claims on one `Triage` row and the weakening findings on a `Weakened` row.
- E1 (test lanes, §10.6): `summary.counts` also holds `integration_only` (after
  `reused`), the kills only an integration test made; they count in `killed` too. After
  `not_scored`, `integration_only` lists each of them, never paged (`id`, `core`, `file`,
  `line`, `function`, `operator`, `variant`, `killed_by`), each a change no unit test
  catches (`View.integration_only/2`: a timeout scored as survived is a survivor
  instead). The `check` mutant object and the `explain` document add `test_lane` after
  `kill_kind`. The human summary has a `Lanes` row naming them, when there are any, and
  `explain` a `lane` row under the killing test.
- Unproven (0.5.2, HOL-171): a mutant not decided (status `unproven`, with its reason;
  poison isolation's compile budget ran out, or the worker died by a signal twice (HOL-175,
  §10.7)) is counted in `counts.unproven`, listed in `not_scored`. Under `unproven: :fail`, the default from 0.6.0 (HOL-182), one
  the build left in a core file fails the rule `unproven` for its file; under `:warn` it fails
  no rule, as in 0.5.2. One left by deaths by signal is judged by `incomplete` instead.
  Origin (0.6.0, review D-3): the result says why in `origin`: `:build` (never ran; the only
  origin the rule `unproven` judges), `:signal` (two deaths by a signal from outside) or
  `:timeout` (the timeout kill did not repeat when confirmed, or never rested on a test that
  passed with no mutant on its worker first: HOL-473); the last two ran, and are judged
  by `incomplete`. The rules key on `origin`, not on `signals`, so an unproven mutant with no
  signals is not taken for a build one. Stored in `mutants.ndjson`; a result recorded before
  0.6.0 reads `:signal` when it has `signals`, else `:build` (`Store.Codec`). The human summary has an
  `Unproven` row counting them per file, core files first (`View.unproven/1`), and every
  format ends a run that has any with a stderr warning: the count, each file with its count
  and one reason, core files first and named so (`View.Live.unproven/1`).

### 5.3 NDJSON stream (`--stream`), format 1

One compact JSON object per line on stdout. Every event has `v` (1), `event`, `run_id`,
`t_ms` (ms since run start). Planned: the same lines in `runs/<id>/events.ndjson` (not written yet, I1).

| `event` | Extra keys |
| --- | --- |
| `run_started` | `lane`, `scope`, `commit`, `dirty`, `seed`, `workers`, `config_fingerprint` |
| `phase_started` / `phase_finished` | `phase`, (`duration_ms` on finished) |
| `plan` | `mutants`, `by_file` (`{path: n}`), `ignored` |
| `reuse` | `reused` (results the cache gave), `recorded_ms` (their recorded durations), once the cache is looked up; not sent with the cache off |
| `worker` | `worker`, `state` (`up`, `recycled`, `down`), `reason`, `duration_ms` |
| `mutant` | `id`, `file`, `line`, `operator`, `status`, `kill_kind`, `test_lane` (E1: `unit`, `integration`, or `null` but for a kill), `selection`, `tests`, `duration_ms`, `worker`, `reused` |
| `survivor` | `survivor`: the full agent survivor object (§5.2); follows its `mutant` line |
| `boot_lane` | `mutants` (run in the boot lane), `concurrency`, `reason` (why that many at once), before the lane's first boot |
| `warning` | `code`, `message`, `file`, `line` (`lock_takeover`: a checkout lock taken over, §7.1; `unmatched_core`: a core pattern that names no source file, every run under `unmatched_core: :warn`; `unused_route`: a `raw_calls` or `skip_calls` entry that matched no call, full scope only; both 0.5.2, HOL-176; `unused_exclude`: an `exclude` glob that excludes no source file, every run, 0.6.0, HOL-186; `deprecated_ignore_prefix`: `mutare:ignore` comments honoured through the default `ignore_prefixes`, every run, 0.6.0, HOL-217; `widened_to_core` or `not_widened`: the files that widened a `changed` scope, sent before any check can stop the run; `test_followed_by_name`: a changed test file (but one added since the base) the coverage index does not know, its `file`, followed by name; `unscored_core`: the core files planned whole that scored no core mutant, every run, 0.6.0, HOL-185; `index_not_whole`: the functions the build left `unproven` mutants of, so a `--full` run marks no test whole in the coverage index, 0.6.0, HOL-461; `unmatched_claim`: the triage claims whose key no mutant has, full scope outside the inner lane only, HOL-601; `unclear_column`: a line whose mutants are left out, as characters of several codepoints make their place unclear, §6, HOL-601; `index_moved_aside`: a coverage index in a store the run moved aside, unused; `new_ignores_not_compared`: the comparison for `new_ignores` failed and the run goes on with `new_ignores_since` null, 0.6.1, HOL-597) |
| `run_finished` | `verdict`, `exit_code`, `error` (a harness error's kind, as `summary.error`; 0.5.2, HOL-195), `counts`, `durations_ms` |
| `report` | with `--format agent`: the agent document as `document` (after `run_finished`) |

```
{"v":1,"event":"mutant","run_id":"20261123T150102Z-7f3a","t_ms":18342,"id":"Grant.check/2:relational:4be1c09","file":"lib/notbot/approvals/grant.ex","line":41,"operator":"relational","status":"killed","kill_kind":"assertion","selection":"tests","tests":2,"duration_ms":31,"worker":3,"reused":false}
```

### 5.4 Markdown, GitHub, mutation-testing-elements

- `markdown`: summary table, failures, survivors grouped by file with diff blocks, paged.
- `github`: one `::error file=F,line=L,col=C,title=Survived mutant ID::operator: diff`
  line per survivor (core and failing files) and `::warning` for others; then the summary.
  V1: the message is `family:variant: <diff>` followed by the tests that ran; values are
  escaped as the Actions toolkit does (`%`, CR, LF; properties also `:` and `,`). A failed
  `per: :run` threshold makes every survivor an `::error`. The summary is one annotation
  holding the human summary: `::error` unless the verdict is `pass` (`::notice`). Every
  survivor is printed; GitHub shows only a limited number of annotations per step.
  `markdown` (V1): headline, counts table, failed rules, a files table (score and the
  threshold that applies), the survivors page grouped by file with `diff` fences longer than
  any backtick run in the diff, then the measured phase table and the labelled reuse line.
  E1: after the survivors, markdown has a `Killed only by integration tests (N)` table
  (mutant, location, killing test) when there are any, and github a `::notice` at each
  one's line, after the summary annotation (so a passing summary is never crowded out).
- `json`: mutation-testing-elements, `schemaVersion: "2"`, written for every run to
  `runs/<id>/mutation.json`. Mapping (deps:mutation-testing-elements, decision taken here):

| Juggernaut | Schema `status` | Notes |
| --- | --- | --- |
| killed `assertion`, `exception` | `Killed` | `killedBy`, `coveredBy`, `testsCompleted` filled |
| killed `timeout` | `Timeout` | |
| killed `crash` | `Killed` | `statusReason`: the crash (exit status, `System.halt`, atom table) |
| killed `boot` | `Killed` | `static: true`, `statusReason`: app start failure |
| `survived`, `no_coverage` | `Survived`, `NoCoverage` | |
| `ignored`, `equivalent` | `Ignored` | `statusReason`: the ignore or triage reason |
| `compile_error` | `CompileError` | |
| `harness_error` | `RuntimeError` | `statusReason`: the diagnostic |
| `unproven` | `Pending` | `statusReason`: why it was not decided (0.5.2, HOL-171) |
| `pending` | `Pending` | partial/streaming export, budget |

Per mutant, extra keys go in one `"juggernaut"` object: `key`, `kill_kind`, `test_lane`
(E1), `selection`, `reused_from`, `worker`, and for a `harness_error` its `category` and
`retry` (0.5.2, HOL-195). The report also has a top-level `"juggernaut"` object: `run_id`,
`verdict`, `exit_code` and `error` (`summary.error` of the agent document, `null` without
a harness error), so a report kept with `--output` says what kind of exit 3 it was.
Decision: an integration-only kill is told by
`test_lane` alone, not by `statusReason`, which `Import.MTE` reads as a kill in doubt. `mutatorName` is the family name; `description` is
`family:variant`. Ids in the export are short ids (unique per run by §6).

V1 decisions (`Juggernaut.View.MTE`): a crash kill is `Killed` (not `Timeout`), with
`statusReason`; `thresholds.high` and `.low` are both the configured `changed` threshold
(Mutare writes a single minimum score the same way); `performance.setup` sums the
`config`..`pool_boot` phases, `initialRun` is `probe`, `mutation` is `mutants` plus
`boot_lane`, all recorded; `testFiles` lists every test a result names, with the
`file:line` id that `killedBy`/`coveredBy` use; optional keys with no value are omitted
(the schema has no nulls); a mutant with no result is `Pending`. `config` carries the run
id, lane, scope, base, commit, dirty flag, seed and config fingerprint. The schema copy
for the tests is `test/fixtures/mte/schema.json`, checked by `Juggernaut.SchemaCheck`
(test support: the keywords the schema uses; an unknown keyword fails the check).

## 6. Mutant identity

Canonical key (a string, the cache and triage key):

```
<Module>|<fun>/<arity>|c<clause>|p<path>|<operator>:<variant>|r<rhash>
Elixir.Notbot.Approvals.Grant|check/2|c1|p2.0.1|relational:>=|r3fa9c1d2e4b5
```

- `clause`: 0-based index of the clause among the module's clauses of that name/arity in
  source order. `def`, `defp`, `defmacro(p)` count; `fn` clauses are part of their
  enclosing clause's path.
- `path`: `Sourceror.Zipper` child indices from the clause node to the site, dot-joined
  (deps:sourceror, "AST paths"; literal wrapping adds a step; pinned by tests).
- Code outside any function (the module body) runs at compile time and is never mutated
  (§10.3); `--dry-run` lists such sites as `compile_time`. No key exists for them.
- `variant`: the Mutare variant label, or `-` for families without labels.
- `rhash`: first 12 hex of SHA-256 of the replacement text (E2: the text that replaces the
  site in the diff; for most sites that is the node rendered with
  `Sourceror.to_string(locals_without_parens: [])`, comments stripped).
- Sites that are not one node (E2): a whole clause (`clause_drop`) has the empty path `p`;
  a pipe whose call changes only in its last stage is narrowed to that stage (the path
  gains `.1`, the diff shows `|> Enum.filter(f)` for `|> Enum.reject(f)`); a removed pipe
  stage (`call_removal`) spans from its `|>` to the stage's end. Both start on the
  stage's line, which is where Mutare reads an ignore comment for a stage.
- Location (E2, `Juggernaut.Diff`): Sourceror's range, corrected for a string or sigil
  with escaped delimiters, a heredoc (to its closing delimiter), `a not in b` (from `a`),
  an operand written in parentheses (`a and (b)`, `(not x) or y`, whose parentheses
  Sourceror ranges outside the operator) and a parenthesised node (whose replacement is
  wrapped in the same parentheses). Not corrected: an anonymous call such as
  `(fn x -> x end).(1)`, ranged from inside the callee's parentheses.
- Columns (HOL-601, `Juggernaut.Columns`): counted in characters, so an emoji of several
  codepoints is one. The parser counts so in strings, sigils and quoted atoms, but by
  codepoint in names (`नाम`) and in a string that starts with a combining mark. On a line
  where the two counts differ, and only there, the text of a range is parsed and compared
  with the node, read in characters first, then in codepoints. When neither fits (after both
  a name and an emoji), or the same text stands twice between the two readings, the mutants
  there are not made and the run warns (`unclear_column`). The diff, the metamutant and the
  lifted functions all use this one place, so the edit made is the one shown.

Short id (shown everywhere): `<Alias>.<fun>/<arity>:<operator>:<h7>`, where `Alias` is
the module's last segment and `h7` the first 7 hex of SHA-256 of the canonical key.
If two mutants of a run share `h7`, both get one more hex digit until unique
(deterministic). Lookup by `h7` or a unique prefix of ≥4 hex digits.

Stability: an edit outside the clause keeps every key in it. Adding a same-name clause
before it shifts `clause`, which is a cache miss, never a wrong hit.

## 7. Storage under `_build/juggernaut/`

```
_build/juggernaut/
  LAYOUT                      "1" (layout version; another value, or content without LAYOUT:
                              the directory is renamed to the sibling juggernaut-old-<UTC ts>
                              and a fresh one started; nothing is deleted.
                              Content without LAYOUT that is only real, writable advise/,
                              cache/, coverage/, history/, report/ and runs/ directories,
                              with a coverage index that reads, is adopted instead: CI may
                              restore coverage/ alone. A run, or the server, that moves a
                              store holding an index aside warns of it, index_moved_aside)
  lock                        checkout lock (§7.1)
  sandbox/                    persistent mirror, compiled in place (§10.2)
  sandbox.json                per-file {hash, override, size, mtime, target} of synced files (§10.2)
  sandbox_deps/               mirror of the project's deps/, MIX_DEPS_PATH of the compile (§10.2)
  sandbox_deps.json           its manifest (§10.2)
  schemata/<Module>.etf       switch ↔ key map and span map (poison map); written from S1 (§10.4)
  coverage/index.etf          coverage index (§10.5)
  advise/verified.json        warm/fresh pairs recorded by `mix juggernaut.advise --verify` (§10.8)
  cache/results/g-<globals>/<file>.json  per-mutant result cache, one shard per source file (§7.3)
  history/runs.ndjson         one summary line per finished run, append-only
  runs/<run_id>.started       mark of a run that is not recorded yet (0.6.1, HOL-608)
  runs/<run_id>/run.json      the Run (§14.1) without mutants/results
  runs/<run_id>/mutants.ndjson  one {mutant, result} per line
  runs/<run_id>/events.ndjson   the NDJSON stream
  runs/<run_id>/mutation.json   mutation-testing-elements export
  runs/<run_id>/harness.log     worker stderr and diagnostics
  report/index.html           last dashboard
  server/server.json          {"port","os_pid","version"} of the running server (§12)
  server/token                24 random bytes, unpadded Base64url, mode 0600
```

Rules:

- Every JSON file carries `"format": N`; ETF files hold `{:juggernaut_<name>, N, data}` and
  are read with `binary_to_term(bin, [:safe])`. A reader that meets another version
  rebuilds (indexes, cache) or skips the line with a warning (history). Never crash on old
  data.
- Writes go to a temp file in the same directory, then `File.rename/2` (atomic).
  `history/runs.ndjson` is appended by the controller only, one line per run.
- `run_id` = `YYYYMMDDTHHMMSSZ-<4 hex>` (UTC), sortable.
- Decode our files with string keys (deps:jason); never `keys: :atoms`.

### 7.1 Checkout lock

One mutation run per checkout. The lock holds
`{"format","run_id","pid","os_pid","host","started_at","heartbeat_ms"}`: the holder's host
name and the interval of its heartbeat (`Store.Lock.heartbeat_ms/0`, 60 s), the refresh of
the file's modification time. It is never visible half-written:
the record is written to a temporary file that is then hard-linked to `lock` (a link fails
when `lock` exists, so exactly one of several concurrent acquirers creates it). A held
lock is exit 3 naming the holder and the lock path. A stale lock is replaced, and the
replaced holder is returned so the caller warns about it. Stale means:

- same host: the holder OS pid is gone;
- another host: the last heartbeat (the file's modification time) is older than twice the
  interval the record states; a record without one (an older Juggernaut) after 5
  minutes. Decision (E1): each `bin/dev` run is a fresh container with its own pid
  namespace and host name, so a pid from another container cannot be checked. Every
  holder calls `Store.Lock.refresh/1` each `heartbeat_ms` (E6 runner, S1 server), which
  touches the file only while it still holds that run's record (it never creates it).
  B1 decision (round 4: a server container removed with `docker rm -f` left its lock,
  and the next run was refused for 5 minutes): two missed beats prove the holder gone
  (one is tolerated: a slow file system, a busy scheduler); sooner than that nothing can
  tell a removed container from a live one on another host, so the lock is still
  refused, naming the holder and `--force-unlock`;
- the file is unreadable and was last modified at least 2 seconds ago (so a lock being
  written by another tool is not taken for an abandoned one); `replaced` is then
  `%{"unreadable" => true}`.

Replacing a stale lock is a compare-and-swap. The acquirer hard-links its record to
`lock.replace-<first 16 hex of SHA-256 of the stale record>`; only one acquirer that judged
that record stale succeeds. It checks that `lock` still holds the stale record and renames
its own record over it; the others judge again and find the new holder, or report the lock
as contended (exit 3). A marker left by a crashed acquirer is cleared once 2 seconds old.

A lock taken over carries a message saying whose it was and why its holder is known to be
gone (`Store.Lock.takeover_message/1`); a run shows it as a `warning` event (code
`lock_takeover`), the server task on stderr. `--force-unlock` (`force: true`) removes any
lock first, whoever holds it, and says so the same way: the user's call that the holder is
gone, for the case the rules above cannot prove.

The server holds the lock for its lifetime; clients attach instead of locking.

### 7.2 History record (`history/runs.ndjson`, format 1)

`{"format":1,"run_id","started_at","finished_at","actor","commit","dirty","dirty_hash",
"base","lane","scope","argv","config_fingerprint","juggernaut","elixir","otp","seed",
"workers","phases":[{"name","ms"}],"counts","kill_kinds","score","verdict","exit_code",
"error","reused":{"results","recorded_ms"},"recycles","selection":{"tests","file","suite",
"boot"}}`

- `actor` = `JUGGERNAUT_ACTOR` (trimmed) or `null` when unset or blank.
- `dirty` and `dirty_hash` look only at the run's inputs (F0, B6: `git status -- .`
  counted a log directory beside notbot, so every trial run read `+dirty`): `paths`,
  the test paths, `config`, `priv`, `mix.exs` and `mix.lock`, the pathspecs the cache's
  clean check uses. `dirty_hash` = SHA-256 of `git diff HEAD` plus the contents of
  untracked files there; `null` when clean.
- `error` (F0, B5): the message of the infrastructure error that ended the run with
  exit 3, else `null`. Such a run is recorded too (verdict `error`, the phases it got
  through, the results it had, no cache entries), so `profile`, `history` and `report`
  show where its time went; the error's details name the run (`run_id`). Having stopped
  part way, it is never the run that the previous killers (ordering), `check` and
  `triage` read: they take the latest *scored* run, the newest whose `error` is `null`
  (`Store.Runs.load_scored/1`; F0 verify decision). The test is `error`, not the
  verdict: a run that finished with verdict `error` because some mutants are
  `harness_error` holds all its results and is scored, so its ids stay resolvable. `latest` in `explain`,
  `survivors`, `profile` and `report` still names the newest run, error or not.
- A run that was killed, or that crashed, has no record, so `latest` names the run before it
  (0.6.1, HOL-608). From when it holds the checkout lock until it is recorded a run has a
  mark, `runs/<run_id>.started` (`Store.Unfinished.track/3`): the run id of the lock it goes
  on under (its own or its server's) and whether it ended without a record. A run refused with
  exit 2 takes its mark away, and a recorded run takes away those before it too. A mark later
  than the newest record makes every task that reads the latest run say so on stderr
  (`CLI.Inputs.load_shown/2`), and the documents carry `unfinished_run`, only then, so no
  other document changed in a patch release. The lock is the evidence, not the pid: without
  its lock a run is gone (`stopped`); while the lock may still be held, as for two minutes after a
  container is killed, it is `unknown`, and that is said as well, because silence there would
  hide the case this is for. A mark that cannot be written never stops a run.
- `base` is the run's `scope.ref`; `scope` is the scope kind; `recycles` is a count;
  `selection` counts results per selection reason. Summary fields (`counts`,
  `kill_kinds`, `score`, `verdict`, `exit_code`, `reused`) are `null` for a run without a
  summary. The record is built by `Store.History.record/1` from the `Run`.

### 7.3 Result cache (`cache/results/`, format 2)

Keyed by canonical mutant key. Entry:

```json
{"status": "killed", "kill_kind": "assertion", "killed_by": "test/a_test.exs:42",
 "footprint": {"Elixir.A|f/2": "h…", "Elixir.B|g/1": "h…"},
 "tests": {"test/a_test.exs": "h…"}, "covering": ["test/a_test.exs:42"],
 "duration_ms": 31, "run_id": "…", "commit": "…"}
```

- Whole file is invalid (rebuilt empty) when its `globals` differ: config fingerprint,
  SHA-256 of `mix.lock`, of every file under `priv/`, of `test_helper.exs` and test support
  (`elixirc_paths(:test)` outside `lib`), of `config/`, and of the data files
  (`cache_inputs`), and
  (0.6.0, HOL-189) of the value of each variable named in `cache_env`.
- `footprint`: the `{module, fun/arity}` set executed by the killing (or, for a survivor,
  every covering) run with the mutant active, each with its function AST hash (SHA-256 of
  the Sourceror AST of all clauses, metadata stripped). Recorded in the peer by the probe
  recorder during that job, only in a run that may write the cache (call-count tracing,
  about 7 ns a call, up to 13 times on a tight loop; a `--no-cache` run traces nothing).
  The job deadline comes from untraced baseline durations, and a run past it has no
  footprint, so it is never confirmed again (HOL-188 confirms only a per-test timeout
  kill with a complete footprint): a mutant that only slows code can be killed by its
  deadline in such a run and survive a `--no-cache` one, a wrong PASS (l1, §10.10).
- A `killed` entry stands while every footprint hash and the killing test file hash match.
- A `survived` entry stands while every footprint hash (as for a kill: every function its
  covering run executed with the mutant on), every covering test file's hash match and
  the coverage index lists no new covering test. (R1 decision: resting on the mutated
  function alone reused a survivor after a caller started to use the mutated value, a
  wrong verdict on an ordinary refactor.)
- `weakening_patch?` (ported from notbot `gates/mutation_cache.ex`, same author): a diff since the entry's commit that changes
  test support or config, deletes a test module, adds a `skip` or excluded tag, or
  configures ExUnit inside a test module invalidates every entry.
- Written only when the working tree is clean under `paths`, `test_paths`, `config/`,
  `priv/`, `mix.lock` and the data files (clean-HEAD rule; with `cache_inputs: :tracked`,
  no tracked file of the project outside its documentation, nor a document the code or
  the tests name, may be modified). The inner lane only reads. `--no-cache` and the
  release lane neither read nor write.
- Why a run was cold (0.5.0, HOL-130). Each write also writes `cache/results/inputs.json`
  (`Juggernaut.Cache.Inputs`): the parts of the globals it was written under (the
  fingerprint, the index's globals, and each file under `priv/` and each data file with
  16 hex of its SHA). A lookup whose globals have no shard directory compares its own
  parts with those and names what changed, in `summary.reused.miss.globals`, beside the
  per-mutant misses by reason (`miss.mutants`: `new`, `code`, `tests`, `coverage`,
  `weakened`, `boot`). `summary.cache_written` (`written`, `entries`, `reason`) says what
  the run wrote, or why nothing: the lane, `--no-cache`, `cache: false`, uncommitted
  changes when the run started or by its end (the first three paths `git status` lists),
  HEAD moved, no new result, or an error. Before, an agent could not tell a cold run's
  cause from its output.

E7 decisions (as built; `Juggernaut.Cache`, `.Cache.Footprint`, `.Cache.Weakening`,
`Juggernaut.Engine.Reuse`, `Juggernaut.Peer.Footprint`):

- Function hash: SHA-256 of the function's module *context* (every module-body expression
  that is not read as a function clause or a nested module, nor is a doc attribute: `use`,
  `import`, `alias`, attributes, `defstruct`) and all its clauses, Sourceror AST, metadata
  stripped. What `ModuleScan` reads as no clause (`def unquote(name)(x)`), as a wrong one
  (`def unquote(head)`, `def f(unquote_splicing(args))`) or as no module (`defmodule
  :my_mod`, `defimpl P, for: [A, B]`) is therefore context (0.6.0, HOL-610): before, it was
  in no hash at all, and the computed function's own key resolved to a context without it.
  Rationale: a function reads `@attr` and calls through aliases, so an edit there must
  change its hash; comments and layout do not. An arity a default argument makes resolves
  to the hash of the clauses that declare the default, an anonymous function or a
  comprehension (`-run/1-fun-0-`) to the hash of the function that holds it (HOL-610). Any
  other function the source does not write (`__struct__/0`, a schemata copy) resolves to
  its module's context hash, a module the file does not define to `"file:" <> content sha`.
- Surroundings (0.6.0, HOL-610; `Juggernaut.Cache.Surroundings`): code of a file is also
  compiled into that file's own functions, which no function hash shows and the xref graph
  does not either, as it has no edge from a file to itself. Each file with a function in
  the footprint, or recorded under `#exports`, is recorded under `#around` too: the hash of
  the code around the file's functions. Kept apart from the function hash, which triage and
  warm-safe claims rest on, so that those claims do not lapse. It is all the code of the
  file, metadata stripped, when a function of the file can run while it compiles or loads,
  as found by form, never by name (finding it by name missed `unquote(Limits.max())`,
  `require Limits, as: L` and more): the file defines more than one module (`defimpl`,
  `defprotocol` and `Module.create` count, in any form and place) or any macro; it has code
  outside its module but `alias`, `import` and `require`; or the module has a compile hook
  attribute (`Module.put_attribute/3` of a hook, of `:compile` or of a name not written as
  a literal counts too), `@compile` with `:inline` or a value worked out as it compiles
  (`@compile @opts`; the compiler copies an inlined function into its callers, so it is
  never counted as run), or reads its own definitions
  (`Module.get_definition`, `definitions_in`, `defines?`). The cost: 2 of the 208 files here count whole, and 72 of the 635 dependency files with a
  function [M].
  Any other file is one module, and its `#around` is the file in source order with each
  clause stood in for by `[kind, name, arities]`, one entry for a function whose clauses all
  stand together (nothing between them; HOL-610 round 4: else a clause moved from one run
  of them to another, past an attribute, would change nothing): the
  names of its functions, which code reads at run time (`function_exported?/3`,
  `__info__/1`), and where each clause stands among the attributes, decorators and `for`s,
  but no function body and, for a function whose clauses stand together, not how many
  clauses it has (a clause added, removed or reordered changes only its hash). Of its
  documentation attributes, `@derive`, `@behaviour`, `@callback`, `@macrocallback` and
  `@optional_callbacks` count always; `@doc`, `@moduledoc`, `@typedoc`, `@spec`, `@type`,
  `@typep`, `@opaque` and `@impl` when the module reads the attribute, has a `use`, or
  calls `Module` (but `concat`, `safe_concat` and `split`), else not, as they then change
  no compiled function. (A changed `@derive` was seen before too: the implementation it
  generates is a module the source does not define, so its key is the whole file's.) A
  doctest is seen: `doctest Mod` makes Mod's file, with Mod's own compile-time inputs and
  not what Mod calls at run time, a whole compile-time input of its test file (a `doctest`
  edge, `Peer.CompileTrace.doctests/1`). Not seen: a compile hook or an inline that a
  `use` or an imported macro sets, docs read at run time (`Code.fetch_docs/1`), a
  documentation attribute that a macro or function of another file reads without a `use`,
  a function body that a `__before_compile__` of another file reads, a file that a module
  body reaches only through another module of its own file, line numbers, a sigil's
  delimiter, and `m.a` against `m.a()` (keeping `no_parens` would change the hash of nearly
  every function once, and every triage claim would lapse, for a case that changes only
  which error is raised).
- Boot record (0.6.0, HOL-610): a worker counts the functions run from the start of its
  setup steps until its test files are loaded (`Peer.Footprint.arm_boot/1`, `take_boot/0`),
  as a GenServer's `init/1` or a closure made then runs in no job; arming restarts the
  counters, so its own `module_info/1` calls are not counted. A module loaded again in that
  time (Mimic.copy/1 in a test helper) counts as run, every function of it. The union over
  the pool's workers is recorded as a footprint in `inputs.json`, with the compile-time
  inputs of its files (whole or by exports, as an entry's) and every file with a function
  `@on_load` runs (it ran as its module loaded; such modules load once the test helper
  and the test files have loaded, with counting on, after what the app or the helper set as
  they would on first use without it, so what the function
  calls in other files is counted), and the next run's globals take it only while it
  stands (`Engine.Reuse`). It rests on `#around` too (an `init/1` may call
  `function_exported?/3`), so any edit to one of its files drops the whole cache, and the
  miss names the file, unless the edit is inside a function of the file that did not run
  (or adds or removes a clause of one whose clauses stand together, with no attribute
  between them) and the file does not count whole: a file that counts whole
  drops it on any edit to its code, and a compile-time input or an `@on_load` file on any
  change, a comment included. The modules the test files use as they load (a struct built
  as `%S{}`, an import, a doctested module) are in it, so a new function in a doctested
  module measures every mutant again; and a module that a test starts or stops using as it
  loads (a new `doctest`, the first `%S{}` of an existing struct, a new import, or a new
  schema with its test) makes the run after the one that adds it measure every mutant
  again, as that run writes under a new start. A run whose workers ran other code as they
  started writes its results under new globals, without the earlier ones, so no result of
  an older start comes back; `inputs.json` keeps why (`restarted`), for the next run that
  misses. A start that could not be counted writes nothing. The globals also hold a digest
  of what each test file runs as it loads, outside its tests (`Cache.Footprint.loads/1`):
  when the cache answers every job, no worker starts, so the boot record alone would miss a
  new test file whose body changes global state; it holds each constant such code reads
  (also through `Module.get_attribute/2`), every module the file defines but its test cases
  when such code runs outside it (a helper it may call; none inside a test or a setup). A
  test file counts whole (HOL-610 rounds 7b and 7c) when any module of it has a compile
  hook of any form (`@on_load`, a hook set by `Module.put_attribute/3`), defines a macro
  (a `use`, `require` or `import` of a sibling matters at load only through its macros),
  or defines a hook callback by its default name (`__after_compile__/2`, which a hook a
  project macro sets may call); when it names `Module` other than as the module of a direct
  call (`alias Module, as: M`, `m = Module`); or when its modules `use`, `import` or
  `require` one another. Round 7d inverts the rest (rule D, `Juggernaut.Cache.LoadProof`):
  load code, test and `describe` names and `unquote` fragments included, is trusted only
  when every call in it goes to a module the file does not define, after alias expansion,
  that the sandbox built or the VM loads (`Juggernaut.Cache.known/1`); a call into the
  file, an unknown module, a call on a value, `apply`, an atom or module made at run time and
  `Code.eval_string/1` count the file whole. Round 7e adds rule N: any mention of a module
  or function of the file in load code (data, an MFA, a capture, `__MODULE__`, an alias
  bound twice or to `__MODULE__`) counts it whole, checked before resolution; and rule H:
  the narrow digest holds the text of all load code, test names, setup arguments,
  directive and `defdelegate` options and `unquote` fragments out of a `quote` included,
  but literals and variables. Rule E folds the content of the files its load code names
  as strings, and its literal `@external_resource` files, into the load inputs, one entry
  per path so that a miss names it; a named directory counts only inside the project and
  not at its root. The narrower rules do not read the code such a
  file reaches as it loads, and the round 6 and 7 reviews found stale cold kills through
  each way of naming a sibling or `Module`; these rules do not depend on the naming. Such
  files are rare (three of Juggernaut's 194 test files: one defines a `defmacrop`, two hand
  their own module or function to code at load; and one of its 35 fixture test files, which
  names a module by code); one loses reuse on any edit to it. Only `test`, `property`,
  `describe`, `setup`, `setup_all`, `doctest` and `doctest_file` count as tests: a
  library's test macro (Wallaby's `feature`, Mock's `test_with_mock`) is load code, so an
  edit to its body measures every mutant again. On the server's warm pool, a changed
  module whose file ran as a worker started, or that a test file was compiled against, recycles that worker
  instead of being hot loaded (§10.9).
  Not seen: an `@on_load` that a macro of another file sets (its module loads before
  counting), and code found at run time at start (a `start/2` that calls `boot/0` on every
  module that exports it) when a module with one is added, load code that reaches
  `Module` through a function outside the file, and a path load code builds from parts
  (`Path.join("docs", "x.txt")`, interpolation): a file is seen only when one plain string
  names it whole (a string literal, a `~s`, `~S` or `~c` sigil without interpolation, a
  constant attribute load code reads, a literal `@external_resource`; HOL-610 round 7e).
- The entry stores the whole encoded `Result` (`"result"`) instead of flat keys, so a reused
  result is the recorded one (kill kind, killer, tests, duration), plus `"status"`,
  `"footprint"`, `"tests"` (file → hash), `"run_id"`, `"commit"` (full SHA). The footprint
  is grouped by file, `{"lib/a.ex": {"sha": content sha, "functions": {"Elixir.A|f/2":
  hash}}}`: the files are needed to re-hash, and a file whose content sha is unchanged is
  not parsed at all. On disk the entries are sharded (D1, below).
- `globals` = SHA-256 of the config fingerprint (which already covers `mix.lock` and the
  versions), the coverage index's globals (`mix.lock`, `config/`, every non-test file
  under the test paths: helper and support), every file under `priv/` and the digest of
  the data files (`Juggernaut.Engine.Reuse.data_files/2`: each file with its content SHA,
  `"missing"` when unreadable). `Juggernaut.cache_inputs/1` (0.6.0, HOL-201) lists them
  for a project's own test, with the `cache_env` names and the path dependencies no key
  covers; before, projects called the internal `data_files/2` to prove a file counted.
- `cache_env` (0.6.0, HOL-189): the same commit run under another value of a variable
  its tests read reused 100% where the truth was 83.3%. Each variable named in
  `cache_env` joins the data digest with the SHA-256 of its value in the run's
  environment, or `"unset"` (`Juggernaut.Cache.env_hashes/2`), and `inputs.json` keeps
  16 hex of each, so a cold run names the variable (`environment variables changed:
  NAME`), never its value. The environment is the request's, which for a run attached to
  the server is the server's, the one its workers have. With no variable named, the digest
  is the data files' alone, as before.
- Build key (0.6.0, review C-1, C-6): Mix does not recompile for a file read in a module
  body without `@external_resource`, an environment variable, or a config value read with
  `Application.compile_env/3` (it checks those against the compiled `.app` and stops the
  compile instead, exit 3). So after such a change the cache key moved but the sandbox
  kept code compiled from the old value, and the run decided, and cached, its results on
  it; `--no-cache` on the kept sandbox was stale too. The run's build key
  (`Juggernaut.Engine.Reuse`, computed in every mode) digests the data files, the
  documents the code or the tests name, the `cache_env` values and every file under
  `config/`; the sandbox keeps the key it was last built under (`_build/juggernaut.key`),
  and a run whose key differs compiles with `--force` before any mutant runs, keeping the
  new key only once that compile succeeds. Review R2-1: the cache key's other global
  inputs were left out, so lib code that read `test/fixtures/limit.txt` while compiling
  dropped the cache ("the test support changed") but ran on the old build and wrote 4
  wrong results. The build key now digests every input of the cache key that code can
  read while it compiles: `mix.lock`, every file under `priv/` and every file under the
  test paths but the tests (`*_test.exs`), which only the workers load.
- Data files (R1 final review): a test can read a file at run time that is neither code
  nor a test, such as notbot's `personas/*.md`. The sandbox mirrors it, so a change
  reaches the tests, but no footprint hashes it; a cached verdict stood while the honest
  run failed. By default every tracked file outside `paths` and the test paths counts.
  0.5.2 (HOL-173): so does every file under `paths` that is not a compiled Elixir source
  (`.ex`): a data file a function reads, an `.exs` file read with `Code.eval_file`, or an
  EEx template compiled in with `@external_resource`, is in no function hash, and until then a commit that changed one
  reused the old verdicts. A template commit now drops the whole cache, as `priv/` does.
  0.5.0 (HOL-130) leaves the documentation out of `:tracked`: the Markdown files at the
  root (`*.md`, git's glob, which does not cross `/`), `docs/**` and `.github/**`. Every
  user-facing commit adds a CHANGELOG line, so under the 0.4 default reuse never carried
  across commits in the three projects. Markdown below the root stays in, so notbot's
  `personas/*.md` still count. `:all_tracked` is the 0.4 default; a list of globs
  narrows further. 0.6.0 (HOL-140): a document that a file under `paths` or the test
  paths names as a string (`"STANDARDS.md"`, or a path ending in it, `".../docs/a.md"`)
  counts under `:tracked` too, and an uncommitted change to one keeps a gate run from
  writing. One project's test reads the root `STANDARDS.md` at run time, so
  under 0.5.x a commit that changed only it reused the results that test decides; it
  needed `:all_tracked`, and no longer does. Neither 0.5.2 nor HOL-183 covered it: the
  compile-time inputs see a file read while compiling, not one a test opens as it runs.
  Only a string literal counts: a mention in a comment or a doc (`see README.md`) keeps
  docs-only commits reusing, and a path built from parts (`Path.join("docs", "a.md")`)
  is not found. Review C-4: as a data file, such a document dropped the whole cache, so
  any test that named `"CHANGELOG.md"` for a fixture of its own (Juggernaut's do) made every
  changelog commit reuse nothing (0 of 1295 where 0.5.2 reused 1289). A document is now an
  input of the entries whose jobs ran tests of a test file that names it
  (`Juggernaut.Cache.Docs`). Review R2-2: it was first also scoped to the entries whose
  footprint or compile-time inputs held a compiled source naming it, but code can run
  where no footprint sees it: an application's `start/2` that read `STANDARDS.md` at boot
  was in no entry, so a change to it reused 5 of 5 where a fresh run failed 4 of 5 (at
  b8cf212 it dropped the cache). Only a test file scopes a document now, since it runs
  only in the jobs that ran its tests; one named by the code, test support, a helper or a
  data file under `paths` is a data file of every entry, as before C-4. Measured on the review's script, a README-only commit now reuses 1320 of
  1320. Tracing file opens in the workers (the issue's follow-up) would find
  those too, at the cost of a trace on every file call of every test.
- Path dependencies (0.5.2, HOL-174): a path dependency is not in `mix.lock` and its
  sources are outside `paths`, so no footprint hashes them; a change to `Shared.limit/0`
  in a sibling app reused 4 results (PASS) where a fresh run failed (75.0). The mix task
  hands the engine the directories of the project's path dependencies (`Mix.SCM.Path`,
  `request.path_deps`; an umbrella child cannot run in the sandbox yet, so umbrella
  siblings are not claimed). An API caller that leaves `:path_deps` out gets none. Git places each one (`git -C <dir>
  rev-parse --show-toplevel --show-prefix`, which resolves a symlink and gives the
  spelling git uses, so a `../Shared` on a case-insensitive disk is `shared/`, and a
  project below the top of its repository is placed the same way). Those in the
  project's repository join the data files with every file git tracks in them but their documentation
  (root `*.md`, `docs/`, `.github/`, as `:tracked` leaves out the project's) and their
  `test/` (round 2, R2-1: keying only `mix.exs`, `mix.lock`, `lib/`, `priv/` and
  `config/` missed `src/*.erl` and data files and gave a stale PASS), named
  from the root (`../shared/lib/shared.ex`), whatever `cache_inputs` says, and
  join the clean-HEAD rule. One outside the repository cannot be listed or diffed and is
  in no input; a run that uses the cache warns of it (`path_dep_outside_repository`) and
  names it in `summary.reused.miss.unkeyed` (review F4: it was silent). The mix task
  leaves `:juggernaut` out of `path_deps`: its code is in the config fingerprint
  (`Juggernaut.code_id/0`), and warning of it on every run of a project that uses a
  read-only checkout would teach users to skip the line (review R2-2).
- `cache_inputs` globs (0.5.2, HOL-174): a glob is expanded from the root, so one that
  leaves the project but stays in the git repository (`../shared/lib/**/*`) is hashed
  as named from the root. Before, `Path.relative_to/2` kept such a match absolute and the
  hash read it rejoined to the root, so it hashed `"missing"` whatever it held. A glob
  that leaves the repository is a config error (exit 2) when a run that reads or writes
  the cache starts: it is also a `git status` pathspec, which git refuses there. A run
  that does not use the cache (`--no-cache`, the release lane, `cache: false`) reads no
  glob, and one without git never writes the cache (it is never clean), so each only
  warns (`cache_inputs_outside_repository`) and goes on (the owner's decision on review
  F3; R2-3 for the run without git, which 0.5.1 ran correctly). Only the literal prefix (up to the
  last `/` before the first wildcard) is expanded, the pattern is kept as written, and a
  `..` in the pattern (`{../x,lib}/*`, `lib/*/../..`) is refused: where it leads cannot be
  told before matching (review F8: `Path.expand/2` read `{..` as a directory, so such a
  glob passed the check and matched outside).
- The footprint is measured in the worker with call counting in a trace session of its
  own (deps:trace-call-count), armed once per worker, for jobs of runs that may write.
  It is every function of the project's own modules (sources under the sandbox, kept
  only under `paths`) that ran in any run of the job with the mutant on, strike and rest,
  plus the mutated function. Controls are not measured. A module reloaded mid-job makes
  it incomplete and no entry is written. The functions' hashes do not cover code
  expanded at compile time (a changed macro does not change its callers' hashes) nor
  code outside `paths`: 0.6.0 adds the compile-time inputs (next).
- Compile-time inputs (0.6.0, HOL-183): code another file compiles in is in no function
  hash. A struct's defaults (`%B{}` expands to B's defaults where it is written), a
  macro's body, an attribute computed by a call to another module (`@limit B.limit()`)
  and a `use` all kept every cached result when they changed: F3 measured 100.0% PASS
  cached where a fresh run gave 71.4% FAIL, and 4 variants alike. Each entry now also
  rests, whole (the footprint key `*`, which resolves to the file's content hash), on
  the compile-time inputs of its footprint's files and its test files
  (`Juggernaut.Cache.CompileInputs`): through a `compile` dependency, every file the
  target reaches (what Mix calls compile-connected); through an `export` dependency (a
  struct, an import), the target and its own compile-time inputs; and the external
  resources of all of them. The graph of the project's files is Mix's own, `mix xref
  graph --format json` (documented since Elixir 1.19), read in a subprocess in the
  sandbox at record time with the external resources of each beam (`@external_resource`
  is a persisted attribute), so only a run that records pays it (about 1.2 s on a small
  project). Test files are not compiled by Mix, and the reporter's struct case is in a
  test (`refute A.big?(%B{})`), so each worker traces its test files as it loads them
  (`Juggernaut.Peer.CompileTrace`, a compiler tracer): a macro, a function called in
  the module body, and a module named in the body count as `compile`/`export`, `doctest
  Mod` as `doctest` (Mod's file whole, with its own compile-time inputs), the document
  `doctest_file` reads (tagged with its path, which a wildcard or an attribute may build)
  as an external resource of the file, with the names of the files with its extension in its
  directory (a listing, `CompileInputs.listed/1`, HOL-610 rounds 7b and 7c: a document a
  wildcard newly picks up), a struct expansion anywhere as `export`, a call inside a test as
  nothing (the footprint has it). Not traced: a module alias kept in a test's module
  attribute (`@subject Mod`), which the compiler reports inside `__info__/1`.
  Considered and rejected: the md5 of each footprint module's beam (the spike the issue
  proposed) changes with any edit to the module, line numbers included, so it would
  drop function-level reuse; reading Mix's manifest directly is private API whose
  record layout changes between versions. A run that cannot read the graph writes
  nothing (`cache_written.reason`: `the compile-time inputs could not be read: ...`),
  never entries that would miss a change. An unchanged or docs-only commit still finds
  every result in the cache (the F3 repro and a follow-up, run on the branch; a gate
  then reuses its survivors and measures its kills again, §10.10). An edit to one function
  costs more than in 0.5.2: see the measurement below.
  Review (hit rate): resting whole on every file an `export` dependency reaches made a
  one-function edit to `error.ex` reuse 60% where 0.5.2 reused 82%, since every test that
  builds `%Juggernaut.Error{}` rested on all of `error.ex`. Mix recompiles a file for an
  export dependency only when the target's exports change, so such a file is recorded
  under the key `#exports` (`Juggernaut.Cache.Footprint.resolve/2`): the hash of each of
  its modules' contexts (attributes, `defstruct`, `use`, aliases) and of its sorted
  function names, which an edit in a function body keeps. A file reached both ways, or
  that is an external resource, is whole. Measured on the review's hit-rate script (6
  files, 1320 cached results), the same edit reuses 1044 (79%) when the sandbox was
  already built before the warm run, and 806 to 825 (61% to 62%) when the warm run built
  it from nothing, the same with any seed; 0.5.2 reuses 1279 of 1289 (99%) on the
  review's host. The gap to 0.5.2 is the reach of a `compile` edge: through one, every
  file the target reaches by any edge, `runtime` included, is a whole input
  (`Juggernaut.Cache.CompileInputs.of/2`), so a test that compiles against a module
  whose run-time calls reach `Juggernaut.Error` rests on all of `error.ex`. Leaving the
  `runtime` edges out would be unsound: a macro, or the code a `use` runs, may call any
  function its module reaches while the caller compiles, and the compiler records that
  call as a `runtime` edge of the macro's module (Mix recompiles across such edges for
  the same reason). Narrowing it needs the functions that actually run while each file
  compiles (traced at expansion time), not the files; that, and why a sandbox built from
  nothing records more whole inputs than one already built, are open (0.6.x).
- Protocol implementations (0.6.0, review C-3): a `defimpl` added in a new file changes
  what a protocol call dispatches to, but it is linked at consolidation, so it is in no
  footprint, no test file and no compile graph: a cached run reused 4 of 4 where a fresh
  one failed 3 of 4 (0.5.2 alike). At lookup, each protocol the sandbox was compiled
  with joins the globals, with the SHA-256 of the types its implementations are for (the
  `__impl__` attribute of each implementation beam), with or without consolidation. Not
  the consolidated beam: its bytes change with every full compile, implementations
  changed or not (measured: a README commit, which forces a compile since `install_test`
  reads the README, dropped every result as "protocol implementations changed:
  Enumerable, Inspect, Jason.Encoder"). A change drops every result and is named in
  `miss.globals` (`protocol implementations changed: Lim`). Keying only the results that
  call the protocol would need its call sites, which no footprint records.
- Timeout kills (0.6.0, HOL-188): a kill past the job deadline was never cached (its
  footprint is incomplete), but a kill by ExUnit's per-test timeout was, so a stall the
  mutant did not cause (a 1.5 s pause on a loaded host, in the report) became a cached
  kill that every later run reused. In a run that writes the cache, such a kill's killing
  run is made once more after its control, mutant on, with twice the per-test timeout and
  deadline. Timing out again (or killed another way), the kill stands, and only a timeout
  again is recorded. Passing, the evidence disagrees with itself: a host stall (truly a
  survivor) or a mutant that slows its tests 1 to 2 times (truly a kill) cannot be told
  apart, so the mutant is `unproven` with `kill_kind: :timeout` and a reason naming the
  test, not cached, and counted as a survivor by the `incomplete` rule, as the 0.5.2
  signal-death rule does (review C-2; C-8: a confirmation that cannot run says so the same
  way). A run that writes no cache runs no confirmation, so its timeout kills stand.
- Timeout kills (0.6.0, HOL-473): code that sets itself up on first use (a library's
  cache, a lazy table, a dependency's modules loading; the project's own are loaded at
  boot) makes a test's first run on a VM slower than any later one, so a mutant that
  changes nothing could pass a per-test timeout or the deadline there and be killed.
  Nothing about a worker says which tests have paid that cost on its VM: the probe and
  the baseline split the tests between workers, and other mutants' jobs run first (a first
  design asked whether the run was its VM's first job, and a review found the wrong PASS
  with eight workers). So every kill that rests only on a timeout, in every lane, is
  settled by `Juggernaut.Runner.Retime.next/1`, a pure function of what the job has seen,
  before the HOL-188 confirmation:
  - its tests run with every mutant off on the same worker (the kill's runs replayed, as a
    control replays them; in the gate and release lanes this is the control), then the
    mutant again there with the normal limits, and that verdict stands: passing, it
    survived; an assertion kills it; a timeout kills it again, but only on a test that
    passed with no mutant on that VM first (each worker result names its VM, `vm`);
  - a timeout on another test (the replay stops where the kill did, so a later test can
    meet its own set-up) runs the whole job with no mutant, then the mutant once more;
    a third such timeout is `unproven` (origin `:timeout`);
  - the first run with no mutant that times out is made once more, the same tests: a mutant
    that passed its deadline or drifted leaves a fresh VM, where a set-up that outlasts the
    test's limit times out the run with no mutant too, and is done by the next one. Without
    it such a loop was `unproven` on every run, and a core file with one failed the gate
    (the reviewer's model: 599 of 1038 such loops killed without it, 955 with it). A second
    one that times out leaves the mutant `unproven`; one that fails otherwise is a control
    that failed, recovered on a fresh worker as any control is, else exit 3;
  - where no VM stays warm (a job that drifts recycles its worker after every run), like
    is compared with like: the mutant timing out as the first job on a fresh VM (`cold`)
    on a test that a run with no mutant passed as the first job on another stands. Known
    gap, left for 0.6.1: with a set-up near the limit, runs that come out late, in time
    and late again still kill a survivor by bad luck, when every run drifts and no cache
    is written (a run that writes it confirms with twice the limits). With a first run
    late with chance p that is p²(1-p): 0.01% at p = 1%, 0.9% at 10%. A boot-lane kill
    compares one run with one control, so there it is p(1-p);
  - a boot-lane kill is that already: its own control boots fresh with no mutant, in
    every lane (the inner lane makes one for a timeout kill only; a boot that itself hangs
    ran no tests, and in the inner lane has no control and stands), and it stands when
    that control passed the tests it rests on, is `unproven` when the control timed out.
    One the slot's control covers (gate and release lanes) is held for it: passing, it
    stands; timing out, it is `unproven`; failing otherwise, it is a harness error (as any
    other held kill is whenever that control does not pass).
  The cost is one more run with no mutant and one more run of the mutant per timeout kill
  (a looping mutant pays its deadline twice); a second pair at most when the second
  timeout falls on another test, and one more run with no mutant when one times out: six
  runs at most, the kill's own included (a run here replays the kill's strike and rest).
  Accepted limits: a set-up that still times out the second run with no mutant leaves a
  real loop `unproven`, never killed; and any mutant of code that runs once per VM, not
  only a loop, whose first run timed out can be scored survived, because the run with no
  mutant has already done that work there. Both err toward the safe side.
- Lookup happens after the probe (in `:probe`), not at mutate: "no new covering test" needs
  this run's coverage. So a run whose results are all reused still compiles, boots the
  pool and probes (incrementally); only jobs, controls and reconfirmations are saved.
  0.5.0 (HOL-132): it no longer boots the pool when it can know without one. A pool gives
  the run two things it cannot read from the project: the test inventory and the boot set.
  Every run that boots one keeps them in `coverage/warm.etf` (`Juggernaut.Coverage.Warm`)
  under a fingerprint of the config fingerprint, every `.ex` file under `paths`, every
  `*_test.exs` file, the index's globals and `priv/`, with the keys of its mutants and
  those of the boot set among them (runs at one fingerprint add up). A later run at the
  same fingerprint whose mutants the record all knows, none of them in the boot set, with
  a coverage index that marks no runnable test file stale (a file whose every test is
  excluded is never probed, so never indexed), takes its selections from the index and
  looks the cache up before any pool; when every job's result stands and nothing goes to
  the boot lane, it has no `pool_boot`, `mutants` or `boot_lane` phase, and its `probe`
  phase is that lookup. That holds only where a reused result is trusted as it is: the
  inner lane. A gate run that reuses any result boots its pool (0.6.0, §10.10), to run
  the baseline of every mutant's tests and its cached kills' jobs. Otherwise it boots its
  pool as before, and the lookup is made again there (a failed attempt costs the lookup's
  time once more, in no phase).
  A survived entry stands while every footprint function and every recorded test file hash
  the same and the job's tests now are all in recorded files (a survivor whose job was
  not measured, or measured incomplete, is not recorded). A killed entry stands while every
  footprint function and the killing test's file (every job test file when the kill has
  no single test, a deadline or a crash) hash the same.
- Storage (D1, format 2, `Juggernaut.Cache.Shard`): `cache/results/g-<16 hex of the
  globals' SHA>/<16 hex of the file's SHA>.json`, one shard per mutated source file (each
  entry carries its `"file"`). A shard writes once what its entries share and refers to
  it by index: `sources` (`[file, content sha, [[function key, hash], ...]]`),
  `test_files` (`[file, hash]`) and `tests` (`[id, module, name, file, line]`; a
  result's tests are `[index, duration_ms, outcome]`). Reading gives back exactly the
  entries written. A lookup reads only the shards of its jobs' files; a write rewrites
  only the shards of the files that gained entries, each from the loaded entries plus the
  new ones, and removes shard directories of other globals and the format 1 file
  (`cache/results.json`). Every source file the new entries' footprints rest on is
  parsed once per write (`Footprint.scan/2`), in parallel. Rationale: round 6 on notbot
  wrote a 157 MB format 1 file in 7 min 13 s, 21% of the cold wall; replaying that
  cache, the footprints re-parsed each file once per entry (about 262 s for 1,622
  entries, extrapolated from 200 [E]) where one scan of the 186 files and all the
  footprints took 1.8 s, and the shards came to 10 MB (written in 6.6 s, encoding
  included).
- Not recorded: `no_coverage` (decided by the probe every run at no job cost), boot-lane
  results, reused results (their entry stays), kills whose control did not pass (gate
  and release), harness, pending, compile-error, ignored and equivalent results.
- Weakening is checked per commit of the cache's entries: `git diff -U0 <commit> -- <test
  paths> config` plus untracked files there as added lines. Findings (`skip_tag`,
  `exunit_configured`, `test_deleted`, `support_changed`, `binary`, and
  `assertions_deleted`: a test module with more assertion lines removed than added)
  invalidate every entry of that commit and are surfaced as `summary.weakening`
  (`kind`, `file`, `detail`, `commit`); a commit git cannot diff against invalidates its
  entries silently. Rationale for counting assertion deletions as global: the spec asks
  weakening to stop reuse, and a lost assertion is the commonest weakening; the file's
  own entries fall by hash anyway.
- Clean-HEAD rule: `git status --porcelain` empty over `paths`, test paths, `config`,
  `priv`, `mix.lock`, *and* `mix.exs` tracked (a project inside a directory its repository
  ignores is never clean), checked when the run starts and again before writing, at the
  same commit; otherwise nothing is written (the hashes written are read after the run,
  so they must be of the tested code). No git or no commit: nothing is written.
- `mode`: gate reads and writes, inner reads only, release, `--no-cache` and `cache:
  false` neither; `check` never uses the cache. `[:juggernaut, :cache, :lookup]` is emitted
  once per run that reads.

### 7.4 Triage file (`.juggernaut.triage.json`, committed)

```json
{"format": 1, "entries": [
  {"key": "Elixir.Notbot.Approvals.Grant|check/2|c1|p2.0.1|relational:>=|r3fa9c1d2e4b5",
   "id": "Grant.check/2:relational:4be1c09",
   "file": "lib/notbot/approvals/grant.ex",
   "verdict": "equivalent",
   "reason": "...", "function_hash": "…",
   "by": "agent:builder-3", "at": "2026-11-23T15:00:00Z",
   "core": true, "ack": {"by": "holsee", "at": "2026-11-23T16:00:00Z"}}
]}
```

- Entries sorted by key; pretty-printed with 2-space indent, one stable layout, so diffs
  are reviewable.
- An entry applies only while `function_hash` matches; otherwise it is reported as
  `lapsed` and the mutant runs.
- A core entry without `ack` does not change the mutant's status; it is surfaced in the
  summary as an unacknowledged claim. `--ack` needs `--as NAME`; agents are told (in
  docs and the AGENTS.md section) never to ack.
- Status `equivalent` is not scored (like `ignored`).
- E7: `function_hash` is the §7.3 function hash (clauses plus the module's context), so an
  edit to an attribute the function reads lapses the claim too. A claim made again for the
  same key replaces the old one and drops its `ack`. The summary's `triage_claims` holds
  one map per claimed mutant of the run: `id`, `core`, `acked`, `state` (`applies`,
  `unacked`, `lapsed`), `reason`, `by`. A mutant whose claim applies gets an `equivalent`
  result before compile (it is not compiled, like an ignored one) with the reason
  `equivalent (<by>): <reason>`; `unacked` and `lapsed` claims leave it to run. A mutant
  counts as core for a claim when it is core now or was when claimed.
- HOL-601: a claim whose key no planned mutant has is in no `triage_claims`, which goes by
  the run's mutants. A run of the whole code base (`--full`, outside the inner lane) warns
  of such claims (`unmatched_claim`); a narrower run cannot tell.

### 7.5 Warm-safe declarations (`.juggernaut.warm_safe.json`, committed)

```json
{"format": 1, "entries": [
  {"function": "Elixir.GenserverApp.Limits|limit/1", "name": "GenserverApp.Limits.limit/1",
   "file": "lib/genserver_app/limits.ex", "function_hash": "…",
   "reason": "its tests check it against constants",
   "evidence": {"pairs": 13, "killed": 7, "survived": 6,
                "sources": ["run 20261126T030356Z-1338"], "mutants": ["Limits.limit/1:…"]},
   "by": "holsee", "at": "2026-11-26T03:09:00Z", "core": false, "ack": null}
]}
```

- Entries sorted by `function` (`Juggernaut.Cache.Footprint.key/3`); keys in a fixed
  order, 2-space indent. A malformed file (not JSON, another format, an entry without
  `function`, `file`, `reason` or `function_hash`) is a config error, exit 2, for runs
  and for `mix juggernaut.advise`.
- States (`WarmSafe.state/3`): `lapsed` (the function's hash differs, or it is gone),
  `unacked` (core now or when declared, no `ack`), `applies`. Only `applies` settles
  mutants warm (§10.8), and never in the release lane.
- Written only by `mix juggernaut.advise --warm-safe` (a person, on evidence that
  allows it), `--ack` (a person) and `--revoke`. Declaring again replaces the entry and
  drops its `ack`.

## 8. Mutation model

### 8.1 Operators

All 47 Mutare families, with Mutare's names and variant labels exactly
(`docs/research/mutare-operators.md`). Each family is a module implementing
`Juggernaut.Operator`:

```elixir
@callback name() :: atom()
@callback category() :: :operator | :literal | :call | :condition | :function | :pattern | :clause | :otp
@callback variants() :: [String.t()]
@callback positions() :: [:runtime | :pattern | :guard]
@callback mutate(node :: Macro.t(), ctx :: Juggernaut.Mutator.Context.t()) ::
            [{variant :: String.t() | nil, replacement :: Macro.t()}]
```

`ctx` gives the position (runtime, pattern, guard), enclosing module/function/clause,
whether the module uses GenServer, raw/skip routing, and argument marks (timeouts).
Sentinels: `"juggernaut"` for strings/charlists/words, `:juggernaut` for atoms,
`Juggernaut.Sentinel` for aliases. Parity compares by family and variant, not sentinel
text. (E2 decision: the alias sentinel was `Juggernaut.Mutant`, but that module exists
and workers load Juggernaut's code, so a mutant using it could behave as a real module;
`Juggernaut.Sentinel` is guaranteed not to exist.)

Decisions taken in E2, each pinned by a golden test (`test/juggernaut/operators_test.exs`)
and listed with every difference from Mutare in `docs/research/mutare-operators.md`,
"Juggernaut E2 differences":

- Mutare's "runtime" positions include guards: the literal families (`integer`, `float`,
  `boolean`, `string`, `atom`, `convention`, `tuple`, `map`, `bitstring`, the sigils)
  mutate inside `when` too. notbot ignores an `integer` mutant in a guard.
- Keyword keys are `atom` sites (`open?:` in a map, `timeout:` in an option list →
  `juggernaut:`), as in Mutare; block keys (`do:`, `else:`, ...) and struct fields are
  not. Only `atom` is offered a key.
- A module attribute read (`@limit`) is a value: a return path for `return_value`.
- In the body of a capture (`&(&1 + 1)`), a replacement that drops a `&N` is not made
  (it would not compile).
- `integer` and `float` label a step that lands on zero `zero`, not `pred` (`1` → `0` is
  `integer:zero`), as Mutare does.

### 8.2 Raw and skip calls

Resolved by alias-expanded module and function. A raw call's arguments are not walked: the
listed positions, or every argument in its brackets when none are listed. The value piped
into a raw call is position 0, and is walked unless 0 is listed (0.5.2, HOL-172; before, an
entry without positions hid every stage piped into the call). A skipped call is not walked
and offers no call-level mutants, and takes its piped upstream with it. A route that matches nothing in a `--full` scan is a warning.

The grammar of `Ecto.Query`'s macros is never walked, raw or not (0.6.0, HOL-181,
`Mutator.EctoGrammar`; Google's arid nodes and cargo-mutants' unmutated macro calls are
the prior art): a binding (`o in src` walks only `src`), a binding list, a join's
qualifier, and the keys of `from/2`'s clauses, a join's options, an ordering (`asc:`,
`desc:`) and an update or window. A call matches as an `{Ecto.Query, fun}` route would.
Those mutants never compiled: the F1 repro's three `from/2` queries offered 69 mutants,
of which 24 were compile errors and 18 unproven even with the budget per function; they
now offer 36, with no compile error and none unproven. The values under the keys are
walked as any expression. Inside an argument of an `Ecto.Query` call (`Context` `ecto_query?`,
which the children keep), the literal grammar of `Ecto.Query.API`, written there as local
calls, is skipped too (0.6.0, review D-4): a fragment's first argument, and the interval
unit of `ago/2`, `from_now/2` (position 1) and `datetime_add/3`, `date_add/3` (position
2). Ecto checks both when it compiles the query, so a mutant there never compiled. Their
other arguments (a fragment's values, a count) are walked. A module's own `fragment/1`
or `ago/2` outside a query is ordinary code. [M: `WalkTest`]

### 8.3 Ignore comments

Mutare's grammar under each prefix in `ignore_prefixes`
(`docs/research/mutare-operators.md`, "Ignore comment syntax"): line, `-start`/`-end`
regions, `-file`; filters `family` and `family:label`; precedence most specific filter,
then narrowest scope. Resolved by line from the file's comment list, not by the node that
carries the comment (deps:sourceror). Errors (unpaired or nested region, unknown label for
a known family) are exit 2. Warnings (directive that suppresses nothing, unknown family,
malformed filter, misspelt verb such as `mutare:ingore`) are reported and become exit 2
under `strict_ignores`. Ignored mutants stay in results with their reason and are not
compiled. New ignores are listed in the summary.

HOL-597 (0.6.1): `Juggernaut.Ignore.Added` finds them, in the `:mutate` phase. It compares
the parsed comments of the planned files, not their mutants (a `--since` run makes none of an
unchanged clause), with those at the base of a `--changed` or `--since` run, else at the
commit of the latest scored `--full` run in the history (for `--files` also one of the same
`argv`). The lines of the two versions are paired by `List.myers_difference/2` on their
trimmed text, each ignore comment at the end of a line cut off first, at the column where
the parser found its `#` (0.6.1 review: a reworded one was named as new; round 2: found by
its prefix's text, the prefix in a string before it could hide an edit of the code). The
parser counts that column in code points after an identifier or unquoted atom and in
graphemes in a string; where it misses the `#` (a non-ASCII identifier whose graphemes are
several code points), the line is kept whole: a reworded comment there is named again, an
edit is never hidden. A comment is new when a code line it covers had no pair, or its pair
was not covered for an operator it names. A `-file` comment is compared by its filter
alone. What it compared with is `new_ignores_since`, nil when there was nothing. The
comparison decides a report, never the run: one that fails (git cannot show a file,
anything raises) leaves it nil with a `new_ignores_not_compared` warning, and a compared
version that is not valid UTF-8 (a Latin-1 file the change re-encodes; 0.6.1 review: it
was exit 3) has no comments, so each comment of the file is named. Not seen: a comment
that a change to `ignore_prefixes` turned on, one in a planned file git ignores (git lists
no such file as changed or untracked), new `exclude`, `skip_calls` and `raw_calls`
entries, and under `--since` a comment that came to cover code only because lines were
deleted, as such a file is not planned.

E2 decision: a `juggernaut:ignore` directive (line, `-start` or `-file`) without a reason
after its filter is an error (exit 2), so every new ignore says why; `mutare:ignore` keeps
Mutare's rule (reason optional) so comments written for it stay valid. Deprecated in 0.6.0
(HOL-217): a run that honours a `mutare:ignore` comment only because the default
`ignore_prefixes` lists it warns once (`deprecated_ignore_prefix`, not an ignore warning, so
never an error under `strict_ignores`); 1.0 drops it from the default. A config that sets
`ignore_prefixes` keeps what it lists, and is not warned. A comment on a
code line covers that line; on its own line it covers the next code line. Matching is by
the mutant's first line.

### 8.4 Inner-lane reductions (I21)

Only in the inner lane, never on core files:

- Arid calls skipped: `Logger.*`, `IO.*`, `:telemetry.*`, `Kernel.raise/1,2` message
  arguments, `@doc`/`@moduledoc`, plus `arid_calls`.
- One mutant per line: the first by family order in the registry, ties broken by key.
  Chosen among the mutants not ignored; ignored mutants stay listed.
- E2: arid calls are a routing (`Juggernaut.Routing.new(opts, true)`): `Logger`, `IO`,
  `:telemetry` and `arid_calls` are skipped like `skip_calls`; the message argument of
  `raise/1,2` is raw. `@doc`/`@moduledoc` are module-body code and never mutated anyway.

## 9. Lanes

| | inner | gate (default) | release |
| --- | --- | --- | --- |
| Default scope | `--since base` (changed clauses) | `--changed` (changed files, whole) | `--full` expected (warns if not) |
| Operators | configured, minus §8.4 (core exempt) | configured | configured |
| Cache | read only | read and write (clean tree) | off |
| Control re-run on kills | off | on | on |
| Cold reconfirm of core survivors | off | on | on |
| `--fail-fast` default | on | off | off |
| Verdict | advisory (`"advisory": true` in summary; exit codes as usual) | gate | gate |

## 10. Engine

### 10.1 Data flow (one run)

1. **Config** (`Juggernaut.Config`): load, validate, fingerprint; env refusal; lock.
2. **Plan** (`Juggernaut.Plan`): resolve scope to `{file, [clause ranges] | :all}` with
   `git merge-base`, `git diff -U0`, `git ls-files --others`. No git when needed: exit 2
   ("name files with --files").
3. **Mutate** (`Juggernaut.Mutator`): parse each file once with Sourceror, collect
   comments and ignore directives, walk sites, apply operators, build `Mutant` structs.
   Triage and cache lookups mark reusable results. `--dry-run` stops here.
4. **Sync** (`Juggernaut.Sandbox`): mirror inputs incrementally (§10.2).
5. **Schemata** (`Juggernaut.Schemata`): render metamutant source for each file with
   unresolved mutants, assign switches, write into the sandbox, compile (§10.3), isolate
   poison (§10.4).
6. **Pool** (`Juggernaut.Pool`): boot workers (or reuse the server's), hot-load changed
   beams.
7. **Probe and baseline** (§10.5): the coverage probe of the test files the index says
   are stale (the index is written back), then the sharded baseline of every test a job
   will run; proves every worker's partition and records per-test durations. E6
   decision: the probe comes first, so the baseline runs exactly the tests the jobs
   need (the whole suite only when there are boot-lane mutants, whose suite run needs
   every duration), and no duration a timeout is calibrated from is missing. Both are
   the `probe` phase. In a gate run (0.6.0, HOL-610) the baseline is planned from every
   mutant of the build, reused survivors included, as a `--no-cache` run plans it, and
   any reused result boots a pool for it (§10.10); the inner lane plans it from its
   jobs alone and boots no pool when the cache answers it whole.
8. **Schedule and run** (§10.6-§10.8): order, pack, dispatch jobs; control; reconfirm;
   then, with the pool stopped, the boot lane. `Juggernaut.Engine` drives steps 2-10.
9. **Cache** (gate lane, clean tree): the result cache is written as the `cache` phase,
   before the verdict, so its time is in the phases and the recorded wall. F5 fix (E5-3):
   it was written after the run files, in no phase; on notbot a 150 MB cache took 318 s
   that the run never showed (68 min 20 s recorded, 74 min 06 s measured). A failure to
   write it is an infrastructure error, recorded with the phases so far. The phase runs
   only when the write will happen (`Engine.Reuse.recordable?/2`: a writing lane and the
   tree still clean at the start commit), so a run whose tree changed meanwhile shows no
   empty `cache` phase. D5 fix (E6-3: 9.5 s and 26.3 s fell between `mutants` and `cache`
   in notbot's pre-warm runs): that check is itself `git status` over the project, twice,
   which takes seconds on a large tree; it ran before the phase opened. The phase now
   opens whenever the run may write (`Engine.Reuse.writable?/1`: a writing lane, the tree
   clean at the start and the cache loaded) and holds the check, so a run whose tree
   changed shows the check's time as a `cache` phase that wrote nothing.
10. **Verdict** (`Juggernaut.Verdict`): merge reused and fresh results, apply thresholds
   (the `report` phase); then **record**: run files, history line, MTE export, views.

Telemetry spans wrap the run and each phase; the NDJSON stream is fed from the same
events (§15).

D5 (the server's first request reached `run_started` after 15.2 s on notbot): the work
before the run's span (the checkout read, `Engine.Reuse.start/2`: the triage file, the
clean-tree check and the digest of `cache_inputs`, which with `:tracked` reads and hashes
every tracked file outside the code and the tests; and the checkout lock) is the
`prepare` phase, timed from the request (`started_ms` 0), so it is in the recorded wall;
it has no telemetry span (it ends before the run's span starts) and its two phase events
follow `run_started`. `mix juggernaut.profile` shows what is left of the wall after the
phases as "in no phase" (JSON `unphased_ms`); the run files and the history line are
written after the clock stops, so they are in neither.

### 10.2 Sandbox mirror (I8)

`Juggernaut.Sandbox`, `Juggernaut.Sandbox.Sync`, `Juggernaut.Sandbox.MixExs` (E3).

- Path `_build/juggernaut/sandbox/`, stable so Mix does not rebuild on path change
  (deps:mix-compile). It is a Mix project of its own with its own `_build/test`.
- What is mirrored (E3 decision): every file git lists for the project (`git ls-files
  --cached --others --exclude-standard`, run in the project root), plus everything under
  `lib`, `test`, `config`, `priv` and the configured `paths` (ignored files included),
  plus `mix.exs`, `mix.lock` and `.formatter.exs`. `_build`, `deps`, `.git`,
  `node_modules` and `.elixir_ls` are never mirrored. Reason: the first design listed
  only Mix's source directories, and notbot's application did not start in the sandbox
  because it reads `personas/*.md` at boot; the project's own file list is the honest
  boundary. Without git, only the directories and root files are mirrored. F0 decision
  (B2: a notbot worktree whose gitdir was not mounted mirrored only those, and the app
  failed to boot on a missing `personas/*.md` with nothing naming git): when git cannot
  list the files of a project root that has its own `.git`, the sync is an
  infrastructure error (exit 3) naming git and its message, never a partial mirror. A
  `.git` only above the root is left to git, which may rightly stop before it (a mount
  boundary).
- `mix.exs` is copied with every relative literal `path:` made absolute against the
  project root (path dependencies such as `{:juggernaut, path: "../.."}` resolve from
  another depth otherwise). A computed path is left alone.
- Sync writes a file only when its wanted content (the metamutant override, or the
  input) differs from what the sandbox holds, decided by content hash (a new mtime
  alone is no change), and deletes every sandbox file with no input, found by walking
  the sandbox with the same skips as the inputs (E3 review: deletions taken from the
  manifest alone left stale files after a lost manifest). The manifest,
  `_build/juggernaut/sandbox.json` (format 3), records per file the hash written, the
  input's size, mtime and mode, and the sandbox file's size, mtime and mode after the
  sync. An input with the same size, mtime and mode and no override, whose sandbox file
  still has its recorded size, mtime and mode, is not read again; a sandbox file changed since (a test or a
  mutant writing under cwd = sandbox) is read, compared and restored, and a file a test
  wrote is deleted, so one bad write never carries into later runs. Known limit: a
  same-size change within the second of the sync is not seen (mtimes are in seconds).
  With no manifest (first sync, lost manifest), the sandbox file is read and compared,
  so a lost manifest does not recompile the project.
- Written files get the time of writing, and when that equals the file's previous mtime
  (a rewrite within the same second) the mtime is set one second earlier. Reason [M]:
  Mix looks at a file again only when its mtime or size differs from what it recorded;
  a same-size rewrite in the same second was not recompiled (deps:mix-compile). Copying
  source mtimes (the first design) has the same hazard.
- Every mirrored file (project and deps) gets its input's permission bits, and a change
  of mode alone is mirrored (an override takes the bits of the file it replaces). E3
  review: files were written with the default mode, so executables a test runs
  (notbot's `test/support/fake_claude`, `bin/claude-bridge`) or a dependency's build
  script came out 644 and failed with `:eacces`.
- The sandbox may not be the project root, above it, inside a mirrored directory, or
  anywhere else under the project root unless below a skipped directory such as `_build`
  (usage error; E3 review: every untracked file git lists is an input, so a sandbox at
  `<root>/sb` was mirrored into itself on every sync); every write is under it. The fixture tests snapshot the project tree
  before and after a build, and the notbot verification mounted notbot read-only.
- Deps: mirrored once per build into `<sandbox>_deps` (`_build/juggernaut/sandbox_deps`,
  `Sandbox.sync_deps/2`: everything but `_build`, so `.git`, `.hex` and `priv` come
  along; files a dependency writes into its own directory while it compiles are left in
  place), and `MIX_DEPS_PATH` points at the mirror; the sandbox has its own
  `_build/test`, so deps compile once into it and again only when `mix.lock` changes.
  E3 review: the first design pointed `MIX_DEPS_PATH` at the project's `deps/`, but
  compiling a dependency can write into its directory (phoenix's compile alias copies
  templates into `deps/phoenix/priv`), which failed on a read-only `deps/` and wrote
  into the project. The project's `deps/` is now only read.
- Mutants never touch the working tree; workers run with cwd = sandbox. Paths in stack
  traces under `sandbox/` map back to the project for test files (verbatim copies); lib
  locations always come from the mutator, never from compiled code.

### 10.3 Schemata (I9)

`Juggernaut.Schemata` (`units/1`, `build/3`), `.Schemata.Unit`, `.Schemata.Site`,
`.Schemata.Lift`, `.Schemata.Text`, `.Schemata.Compile`, `Juggernaut.Peer.Switch` (E3).

- Runtime switch: `:persistent_term` key `:juggernaut_active`, a small integer, set at
  most once per job (deps:code-loading: well under 1 ms at notbot's process counts).
  `0` (or unset) = every mutant off; a positive switch = that mutant on; `-1` = probe:
  every mutant off and each site that runs records a hit. E3 decision: one key instead of
  a separate probe flag, because the probe runs with no mutant on anyway, and one read
  per site is cheaper than two.
- Every site reads the switch through `Juggernaut.Peer.Switch.site(first, count)`, where
  `first..first+count-1` are the site's switches (consecutive by construction). It
  returns `0` for the original code or `i` for the site's `i`th mutant; in probe mode
  it hands `first` to `Juggernaut.Peer.Recorder.hit/1` and returns `0`. A hit without the
  recorder's table is dropped, never raised. HOL-600 (0.6.1): it also counted each hit in
  a table of its own (`arm_hits/0`, `hits/0`) that no worker ever created, so every
  probe hit raised and rescued an `ArgumentError`; nothing read the counts, and the
  counter is gone: a probe hit took 7.3 µs, now 0.25 µs (20 000 hits, five runs each). E3 decision: a remote
  call per site instead of the hoisted `jg_active` variable of the first design.
  Reasons: no variable is introduced into user code (no capture, shadowing or
  unused-variable hazards), the original stays the first branch with no catch-all (so
  it is written once, never duplicated per branch), and the cost is one remote call
  plus one `persistent_term` read (deps:code-loading [M]: 73 ns per read).
- Switch numbering: each file has a fixed block of switches (in input order, from 1),
  a multiple of 64 with at least one to spare (HOL-601: without room, one more mutant in
  an early file renumbered every later file and Mix compiled them all again);
  within it sites are numbered in source order. Taking mutants out of one file
  renumbers only that file, so the others' metamutant text stays the same and Mix does
  not recompile them.
- Inline sites (`Schemata.Site`): a runtime-position mutant whose original and
  replacement parse in parentheses, whose original binds no variable (bindings inside a
  `case` branch would not reach later code), whose replacement is not empty, and whose
  place accepts any expression becomes
  `(case Juggernaut.Peer.Switch.site(17, 2) do 0 -> (<original>); 1 -> (<m17>); 2 -> (<m18>) end)`
  on the original line, so the original code keeps its line. Mutants at the same range
  share one `case`; nested sites nest; a site whose range crosses another's (rather
  than nesting) is lifted. Places that do not accept a `case`: the right side of `|>`,
  the operand of `&`, `.`, `@`, `::`, `^`, `when`, `unquote`, an alias, a
  comprehension's `uniq:` value, and anything inside the pattern of `match?/2` or the
  head of a `->` clause other than a `cond` condition (a `rescue` spec such as
  `e in [A, B]` is walked as runtime but must stay a pattern). These were found by
  building Juggernaut's own and notbot's metamutants (§17 E3 notes).
- Lifted dispatch (`Schemata.Lift`), for every other mutant (patterns, guards, dropped
  clauses, removed or narrowed pipe stages, keyword keys): the function's clauses stay
  in place under their own name, kind and arity; each binds its arguments and its body
  becomes a dispatch on the site:
  `def f(x = jg_a1) when x > 0, do: (case Juggernaut.Peer.Switch.site(5, 2) do 0 -> (x); 1 -> __jg_5_f__(jg_a1); 2 -> __jg_6_f__(jg_a1) end)`.
  Arguments no clause matches reach a catch-all clause after the last one (left out
  when the last clause matches anything) that dispatches the same way and at switch 0
  raises `:erlang.error(:function_clause, args)`, which Elixir reports as the
  function's own `FunctionClauseError`. A body with `rescue`/`catch`/`else`/`after`
  keeps them in a `try` inside the `0` branch, so a copy never runs inside the
  original's `try`. E3 review: the first design moved the clauses into a private
  `__jg_0_f__` behind a dispatcher, so at switch 0 `__ENV__.function`, stack frames,
  `FunctionClauseError` and Logger's `:mfa` named `__jg_0_f__`, and a test checking
  any of them failed only in the sandbox. Each lifted mutant gets a copy of every
  clause with only that mutant applied, renamed `__jg_<switch>_f__` and written after
  the last clause; a module attribute a copy reads is snapshotted on its clause's line
  (`@jg_<site>_<clause>_<name> @name;`), so the copy sees the value its clause sees even
  when the attribute is set again between clauses (E3 review). E3 decision: one copy
  per mutant instead of guarded clauses in one helper, because a guard cannot read the
  switch and a copy needs no guard rewriting; the cost is code size (one function copy
  per lifted mutant). Known limit: while a lifted mutant is on, its code runs under the
  copy's name, so a test checking the function's own name kills it. Exports never
  change, only private functions are added. Copies always get every argument; default
  arguments written on a clause with a body move to a header before the first clause
  (inline sites inside a default are rendered into the header); a lift-only mutant
  inside a default would never be reached and is left out as a compile error with that
  reason. A clause whose last argument is a keyword list without brackets cannot bind
  it, so its function is not lifted. A function named by an operator or `unquote` is not lifted (its lift-only
  mutants are `unproven` with the reason: nothing was compiled, so nothing is proven; 0.6.0,
  HOL-182).
- Macros: a mutant in a `defmacro`/`defmacrop` body runs at compile time and no run-time
  switch can reach it; it is a compile error with that reason (E3 decision; Mutare
  compiles such mutants one at a time, which Juggernaut does not do yet).
- Module-body sites (module attributes, compile-time code) are not mutated: they run at
  compile time and cannot be switched. They are listed in `--dry-run` as `compile_time`.
- Rendering is a text splice over the original source (`Schemata.Text`), not an AST
  render: every byte outside a site keeps its spelling and comments, so there are no
  formatter workarounds to maintain (the first design rendered the AST). Each output
  chunk carries its owner (code as written, a site's or lifted function's wrapping, or
  one mutant's branch), giving the span map that poison isolation reads.
- Compile (`Schemata.Compile`): a subprocess `elixir -e <script>` in the sandbox with
  `MIX_ENV=test` and `MIX_DEPS_PATH`; the script loads `mix.exs`, runs `loadconfig` (0.2.1:
  before it, code that reads the config while it compiles got its defaults, such as
  Phoenix's `~p` reading `sort_verified_routes_query_params`; a worker's `app.config` then
  recompiled the affected modules with the config, which hid it until a boot stopped
  compiling; a sandbox `_build` without `juggernaut.build` naming format 2 is removed once,
  `Sandbox.ensure_build_format/1`), puts
  `infer_signatures: false` into the project's `elixirc_options` when
  `Code.compiler_options/0` has the option (E3 review [M]: Mix's Elixir compiler sets the
  option from `elixirc_options`, default on, so `Code.put_compiler_option/2` before the
  compile was overridden; the project config is replaced on `Mix.ProjectStack`, a Mix
  internal, and a test reads the option during a real compile), runs `loadpaths`, loads
  `Juggernaut.Peer.Switch` from Juggernaut's own beam unless the project provides it,
  and runs `Mix.Tasks.Compile.run(["--no-verification", "--return-errors"])`, writing
  `{status, diagnostics}` as an external term. If `--no-verification` raises, it runs
  once more without it. The switch is loaded because code run at compile time
  (a module attribute, a template, a macro calling a function) reaches metamutants:
  notbot has no Juggernaut dependency, and appending the path did not survive Mix's code
  path pruning [M].
- Compile server (D3): a build compiles the sandbox once per poison round, and each
  subprocess paid for starting the VM, loading `mix.exs` and `loadpaths` (about 1.5 to 3 s
  on a loaded host [M]) while an incremental compile of one changed file took 20 to
  300 ms. `Schemata.build/3` therefore opens one `Compile.open/2` server per build: an
  `elixir -e` subprocess reading one request per line (`out<TAB>args`), which sets the
  project up on the first request (the sandbox may still be empty when it starts) and,
  before each later one, re-enables the compile tasks as IEx's `recompile` does
  (`Mix.Task.Compiler.reenable/1`, `compile.protocols`), then answers by writing the
  result file and printing a per-server random marker line. End of input stops it. A
  server whose VM exits (a module body that halts) is never used again: that compile and
  the later ones run one-shot, and the output says the server exited. A compile not
  done after 2 hours (no setting) is killed and is an infrastructure error, with no second
  compile (HOL-601); only its VM is killed, not a program it started (`make`, `cargo`).
  Mix sees a change by size or by an mtime other than the one it recorded, so a same-size rewrite within
  the second must move the mtime; `Sandbox.Sync` already does (the old mtime minus one),
  and with compiles this fast it matters on every round. Measured on `ecto_app`
  (`items.ex`, 35 mutants, 21 compiles, a loaded host): build 79.7 s one-shot, 5.5 s
  with the server (first compile 3.4 s, the others 20 to 270 ms), the same switched and
  excluded mutants, and the same beams (stripped, compared in one sandbox path) [M].
- Only files with switchable mutants get a metamutant; others are copied verbatim.
- Known limit (self-run): the sandbox's source files are the metamutant text, so a test
  that reads the project's own sources (`File.read!("lib/...")`) sees the metamutants.
  Ignored mutants are not compiled.

### 10.4 Poison isolation (I10)

`Juggernaut.Schemata.Poison` (E3), per file (E3 decision: per file, not per module,
because a file is what is rendered and written).

- Only error diagnostics are read. Mix's summary ("cannot compile ... (errors have been
  logged)") is ignored next to the errors it repeats.
- Each error in a metamutant file is blamed, in order, on: the mutant branch at its
  position; else the sites its message names (`Juggernaut.Peer.Switch.site(N, k)` and
  `__jg_N_` helper names, which errors raised away from their cause print, such as a
  comprehension option or an Ecto macro given generated code); else the site or lifted
  function whose wrapping is at the position.
- A blamed inline mutant is first moved into a lifted copy of its function (its place
  could not take a `case`, but the mutant alone may compile, as in an Ecto `where`
  argument); a blamed lifted mutant becomes `compile_error` with `compile error:
  file:line: message`. The file is rendered again and the sandbox compiled again.
- At most 5 rounds per file; after that, or when an error is traced to no mutant, the
  file's mutants are bisected (`Juggernaut.Schemata.Bisect`, `build/3` option `:bisect`,
  default 32 compiles per function): the file is compiled with no mutant first (an error
  there is outside the mutants: the file is compiled as written and every mutant in it
  is `unproven` with the diagnostic, since none was shown not to compile; 0.6.0, HOL-182); then each group is compiled together with
  the mutants already proven. A group that compiles is proven; a failing group of
  several functions is split in two between functions; a failing group of one function
  with inline mutants has them all lifted and is tried again; a failing group of lifted
  mutants is split in two; a failing single lifted mutant is `compile_error`. After the
  budget, the mutants not yet proven are `unproven` ("poison isolation stopped after N
  compiles"; they were proven neither to compile nor not to) and the proven stay switched. A group is proven only by a compile
  that passed: Mix gives no diagnostic to a file it never compiled (one that requires a
  module that failed), so a failed compile with no error in a bisected file proves
  nothing and its group waits for the next compile. The group fails when its file has
  an error, or when no other file's errors can be acted on (the first waiting file then
  takes them). The budget is each function's (0.6.0, HOL-180, as Stryker.NET's Safe Mode is
  scoped to the method): a function takes part in at most `bisect` compiles, counted
  across bisections of its file, and then its mutants not yet proven are `unproven`, so
  a query whose grammar is mutated cannot take the other functions' mutants with it
  (0.5.x spent one budget per file: the F1 repro lost all 22 mutants of `discount/2` to
  three `from/2` queries). A file whose functions have no compiles left is compiled as
  written. The file has a cap too, `bisect_file` compiles in all (0.6.0, review D-5;
  `Unit.bisect_compiles`, counted across bisections): per-function budgets alone let a
  file of many poisoned functions spend `bisect` compiles on each. Past the cap, the
  mutants not yet proven are `unproven` with the file's reason, never dropped, and a file
  with none left is compiled as written. [M: `BisectTest`, `NextTest`] The build loops until no file is bisecting. The run continues.
  E3 review: the first bisection proved a group whenever its own file had no
  diagnostic. With two files poisoned at once and one failing file reported per compile
  (a stand-in compile, 2 files of 31 live mutants with 1 poisoned lifted mutant each), it
  took 62 compiles, restarted bisection 6 and 8 times and excluded 5 mutants per file (4
  good). With the fix, the same stand-in run [M]: 21 compiles, one bisection per file,
  and each file loses only its poisoned mutant (one file alone took 14 compiles).
  E3 review (measured on `ecto_app`, below): the first design compiled the file as
  written after 5 rounds. An Ecto query macro raises, so a compile reports one error
  per file, and each binding drop (`[i]` to `[]`) costs two rounds (inline, then its
  lifted copy); three of them in one file used up the rounds and all 35 mutants of the
  file became `compile_error`. Raising the round limit would only move the cliff;
  bisection finds k bad mutants among n in about k·log2(n) compiles and keeps every
  good one. Lifting a whole failing group trades lifted copies of good mutants (which
  run under the copy's name while on) for fewer compiles, since inline sites inside a
  macro's argument are the usual cause.
- Errors only in files with no metamutant (or already as written) mean the compile
  failed outside the mutants: an infrastructure error (exit 3). While a metamutant file
  has errors, others' errors are ignored (a broken module fails the modules that need
  it).
- The span map lives in memory for the run (`Unit.spans`); `schemata/<Module>.etf`
  (§7) is written when the server or hot loading needs it (S1).
- Covered by the `ecto_app` fixture (`EctoApp.Items.stocked/1`, `where/3`, `order_by/3`
  and `select/3` mutated, `from` raw, as in notbot): the three binding drops (`[i]` to
  `[]`) are the only compile errors, and the six mutants inside the value pinned with
  `^(case ...)` are switched and kill the fixture's test when on
  (`test/juggernaut/schemata/ecto_build_test.exs`).

### 10.5 Workers, baseline and probe (I1-I3, I5, I7, I18, I19)

`Juggernaut.Pool` (Supervisor), `.Pool.Worker`, `.Pool.Env`, `.Pool.Output`,
`.Pool.Baseline`; in the peer `Juggernaut.Peer.Boot`, `.Peer.Runner`, `.Peer.Formatter`,
`.Peer.Snapshot`, `.Peer.Health` (E4).

Worker start (`Juggernaut.Pool.Worker`, one GenServer per `:peer`; the boot runs in
`handle_continue`, so all workers of a pool boot at once and `Pool.await/2` waits for
them):

- `:peer.start_link(%{connection: :standard_io, peer_down: :crash, wait_boot: 60_000,
  args: [~c"+S", n, ~c"-pa", ...], env: ...})` (deps:peer). The `-pa` paths are only
  Elixir's own applications (`elixir`, `mix`, `ex_unit`, `logger`, `eex`) and
  Juggernaut's ebin (`Pool.Env.code_paths/0`); Mix adds the project's. The env
  (`Pool.Env.os_env/3`) is `MIX_ENV=test`, `MIX_DEPS_PATH` = the sandbox's dependency
  mirror, Mix's build-location variables unset, then the rendered `env` templates.
  E4 decision: `peer_down: :crash` stays although the dying `:peer` process logs a
  GenServer termination report in the controller (stderr): with `:continue` a peer that
  halts mid-call is seen only at the call's timeout [M], so a halting mutant would cost
  its whole deadline.
  F0 decision (B10): the worker installs a primary `:logger` filter in the controller
  (`Pool.PeerReports`) that drops exactly those `:peer` termination reports. A worker
  killed while the pool stops (busy booting again, so its shutdown timed out) made its
  peer print its whole state (command line, environment, port) over the run's own exit-3
  error; the worker already records why a peer went.
- Output (E4 decision): over `:standard_io` the peer relays all of its output (tests, the
  app, Logger, Mix) as IO requests to the group leader of the process that started it
  [M]. The worker sets its own group leader to a `Pool.Output` device before starting
  the peer, which keeps the last 64 KiB (shown when a boot fails) and drops the rest, so
  nothing reaches the controller's stdout. The first design captured inside the peer,
  which cannot reach output from processes the app starts. The device must answer
  `getopts` (the `elixir` application asks at start; a `StringIO` fails it [M]).
- Boot call (`Juggernaut.Peer.Boot.boot/1`, `:peer.call/5` with `boot_timeout_ms`,
  default 600 s), in timed stages, each returning `{:error, %{stage, message}}` instead
  of raising:
  - `project`: load the worker modules before Mix prunes code paths; cd to the sandbox;
    `Mix.start`, env `:test`, archives; compile `mix.exs`; turn inference off in the
    project's `elixirc_options` as `Schemata.Compile` does, so Mix sees the same options
    and its compile is a no-op (beam mtimes unchanged, asserted); `loadconfig`, which the
    `mix` command line runs before any task and a peer must run itself (E4: the
    `ecto_app` repo had no config without it); `app.config --no-compile
    --no-deps-check`. D4 measurement (a fresh peer on a 4-module fixture, 3 boots, host
    under load): `app.config` 1.7-2.2 s with its checks, 0.17-0.26 s without, of a
    4.1-4.7 s boot. The compile phase builds the sandbox and its dependencies before any
    worker boots, and the boot was already asserted to compile nothing, so the checks
    found nothing to do on every boot, recycle and boot-lane job.
  - `setup`: the `worker_setup` steps, each run with `Mix.Task.rerun/2` and retried 4
    times, 500 ms apart and doubling, then exit 3; never a kill.
  - `start`: set the switch when this is a boot-lane worker; `app.start`.
  - `tests`: `ExUnit.start(autorun: false)`; each test path's `test_helper.exs`; the test
    files (`.exs` files under `test_paths` kept by the project's `test_load_filters`,
    default `*_test.exs`) with `Kernel.ParallelCompiler.require(files,
    return_diagnostics: true)`.
  - `ready`: one run that selects nothing, which takes the modules that queued themselves
    in ExUnit's server as they loaded; the inventory (`{module, name}` → file, line, and
    whether the project's tag filters exclude it, from `__ex_unit__/0`); the snapshot and
    the fingerprint, kept in one `persistent_term` key written once.
  - Boot set (E5): on a worker that is not a boot-lane worker, `start` arms the recorder
    (`Recorder.arm_boot/0`) and puts the switch in probe mode before `app.start`; the
    end of `tests` takes the sites hit (`boot_sites` in the boot info) and sets the
    switch back to 0. So the boot set holds what the app start, `test_helper.exs` and the
    test files' load ran: none of it runs again in a job. A boot-lane worker keeps its
    mutant's switch on through both stages instead.
- `worker_setup: :test_alias` takes the string steps of the project's `test` alias other
  than `test`. A function alias (notbot's `test: &test/1`) cannot be read, so it gives no
  steps; such a project lists its steps (§13).
- Partition (I19): `Pool.await/2` checks that each worker saw exactly the env values it
  was given (the boot reports them), and that no database (the `:database` of each repo
  in the app's `ecto_repos`) is used by two workers; either is exit 3. The sharded
  baseline then proves each worker by running tests on it.
- Connection budget (I3): `connections: [budget:, per_worker:]` (§4). The pool size is
  `Config.workers/2` cut to `div(budget, per_worker)` (`Pool.Env.size/2`);
  `per_worker: :auto` is twice `worker_schedulers` (a repo sized from
  `schedulers_online * 2` under `+S`). A budget below one worker is exit 2. Boot-lane
  workers are counted against the same budget and the same pool size (§10.8).
- Recycle: after a job reporting drift, past its deadline (the peer is stopped), when
  the peer died, when a canary fails, or on request; each recycle is recorded with its
  reason and the job count. A boot that fails leaves the worker failed: every later call
  returns the boot's exit-3 error (no retry loop).
- Spares (D4): each peer is started by a holder process linked to the worker (the
  `:peer` process's parent), which parks it (`Boot.park/1`: the `project` stage only, in
  the keeper that later runs the other stages) and lives as long as it, so a peer's death
  is its holder's exit. With `spare: :after_recycle` (pool workers, `spares: true`, §4)
  a worker that has recycled once parks a second peer beside its own in the background;
  a recycle stops the old peer, then boots the spare the rest of the way
  (`Boot.resume/1`: `setup`, `start`, `tests`, `ready`) and parks the next. Soundness: a
  parked peer has run only what does not read the switch or touch the database (Mix
  started, `mix.exs`, `loadconfig`, `app.config`), so it can wait beside
  a peer on the same partition, holds no connection (the budget is unchanged) and boots
  exactly as a fresh peer would; the database is touched only after the old peer has
  stopped (`:peer.stop/1` returns once it has). `test files loaded` stays out of the
  spare: loading them runs code of the boot set after `app.start`, so it cannot come
  first. A reload replaces the spare, which loaded the project before the beams
  changed. `Worker.stats/1` counts `boots` and `spare_boots`.
- Coverage of the worker modules (E4): they run in peers, not in the test VM. A worker
  started with `cover: dir` cover-compiles them in its peer and exports there after the
  boot and after each job; Juggernaut's fixture tests import the exports into the test
  VM's cover server, so the CRAP gate scores what the peers ran.

Job protocol (`Juggernaut.Peer.Runner.run_job/1`, serial per worker):

1. Refuse a selection that is not a non-empty `MapSet` of tests in the inventory
   (`harness_error`): ExUnit runs nothing for a list [M].
2. `ExUnit.configure` every key it relies on: `only_test_ids`, `max_failures` (1, or
   `:infinity` for the baseline), `seed`, `timeout`, `formatters:
   [Juggernaut.Peer.Formatter]`, `autorun: false`, plus `juggernaut_collector` and
   `juggernaut_job` (a fresh ref) that ExUnit passes to the formatter's `init/1`
   (deps:exunit). The formatter sends each finished test as `%{id, state, time_us,
   failure}` (`failure` = kind, exception module, banner cut to 2,000 characters) and the
   end of the run, tagged with the ref.
3. Set switch; `ExUnit.run(modules)` with only the selected tests' modules; reset switch
   to 0.
4. Verify the tests reported (run + excluded + skipped) equal the number selected, fewer
   only when `max_failures` stopped the run; else `harness_error`.
5. Restore (`Peer.Snapshot`, compared with the boot snapshot, only differences written):
   the env of every application loaded at boot (changed keys set back, added keys
   deleted), `System.get_env`, and the project's `persistent_term` keys (a key that is
   one of the app's name and modules, or a tuple led by one); never `telemetry`'s,
   other libraries' or Juggernaut's keys (deps:telemetry). ExUnit's own env is part of
   it, so `after_suite` callbacks and settings never pile up. Modules loaded from memory
   since boot (modules a test defines, fixtures a test compiles, the `:elixir_compiler_N`
   modules `Code.compile_string/2` leaves loaded) are deleted and purged. Self-run
   finding: Juggernaut's own suite compiles code in tests, so every job drifted, and the
   baseline, recycling on the first run and drifting again on the fresh worker, failed
   with exit 3.
   R1 decision (a review reproduced false survivors from a memo): the ETS tables of the
   project's applications (owner's application is the project's), public and protected,
   are recorded at boot with their contents; F0 decision (B3: Ecto's pool queue,
   `DBConnection.ConnectionPool.Queue`, a protected table in the app's tree whose contents
   change with every checkout, made 68 of notbot's probe jobs "cold" and recycled their
   workers): only tables whose owner runs the project's code count (its initial-call
   module is one of the project's, or it is the application's start process); a library
   process in the app's tree (Ecto's pool, a `Registry` partition) owns state its
   library manages, never a memo, and is neither put back nor residue; after a job a public table whose contents
   differ is put back (objects deleted, the boot objects inserted). A protected table
   (only its owner may write) and the state of a project server (a worker of the app's
   supervision tree whose initial-call module is one of the project's, read with
   `:sys.get_state/2`, 200 ms) are not written back, since a server's state may hold
   pids, refs and timers; at the start of each job the peer reports what of them differs
   from boot as `residue`. Residue is not drift (a memo filled by the baseline would
   recycle every worker and fail the baseline): it makes a survivor run again on a
   fresh worker (§10.8), and a probe job run again on a fresh worker (recycled first
   unless the job's drift recycled it), whose hits stand. R1 decision (a review
   reproduced false core survivors): a probe job that finds a memo filled by an earlier
   job records no hit for the memoised sites, so its file was never selected for their
   mutants, nor for a core survivor's reconfirmation, and the cold-survivor rerun used
   the same selection. Limits: private tables cannot be read; state in other libraries'
   processes is not watched.
6. Health check (`Peer.Health`) against the boot fingerprint, compared up to 5 times 20 ms
   apart (processes a test left can take a moment to exit): registered names, named ETS
   tables, Logger level and handler ids, the app's supervision tree (each child with an
   id by pid, so a restart shows; the child count of supervisors whose children have no
   id), and growth of the ETS table, process, port and live `{:sql_sandbox_owner, _}`
   process counts, and of modules loaded from memory. F0 decision (B1: notbot's
   baseline exited 3 on every attempt because a Req request started a Finch pool under
   `Req.FinchSupervisor` and tests left children under
   `Notbot.Computers.WatcherSupervisor`, state meant to last, as it does in a plain `mix
   test`): the subtrees of the `lasting_supervisors` (§4) are left out of the
   fingerprint (their processes, and those naming one among their `$ancestors` or as
   their parent, the names and ETS tables and ports they own, their children); the
   supervisor itself is still watched for a restart. A change there is reported per
   job as `lasting` (the process count under each, against boot), which makes a
   survivor run again on a fresh worker as residue does; the probe ignores it. Drift
   names the supervisors registered at boot that the new state was created under ("the
   new state is under [...]: if tests are meant to leave it there, list them in
   :lasting_supervisors"), and the baseline's error names the test modules of each
   drifted shard. Limit: lasting state accumulates on a worker between recycles. Verified on notbot (F0 verify):
   with the three supervisors listed, the 10 core files run cold to exit 0 (2052 killed,
   0 survived, core 100%; trial run `20261124T104024Z-517a`, notbot-jugg-trial
   `jugg-verify/RESULTS.md` §6), and against Mutare's report 2002 mutants pair with
   no status change. E4 decision: counts are checked
   for growth only (ports opened during boot close later [M]), and loaded modules are
   those with no file on disk (modules a test defines), since modules from beams load
   lazily on first use and would recycle a healthy worker. ExUnit's config is restored
   in step 5 instead of checked. Drift: recycle the worker after reporting the result.
   A canary job (`Worker.set_canary/2`, a job that passed the baseline) every 200 jobs,
   with a deadline of its per-test timeout for each selected test; it proves the worker
   only when it passes with no drift, and recycles it otherwise.
7. Return per-test outcomes, counts, what was restored, the drift, the job's clock,
   memory and atom counts after the job, and `hits`: a probe job's `{site, label}`
   pairs (`[]` for any other job). A probe job is one with switch `-1`: step 3 runs it
   between `Recorder.start_job(self(), apps)` and `Recorder.finish_job/0`. The cache's
   footprint (E7) is not recorded yet.

A job past its deadline (`deadline_ms + slack_ms`, slack 2 s) returns `%{status:
:timeout}`; a peer that dies during a job returns `%{status: :down, reason}`; both
recycle the worker (§10.7 maps them to kill kinds in E6). 0.5.0: before stopping a
peer past its deadline the worker asks it what it was running (`Peer.Runner.running/1`,
2 s to answer): the formatter keeps the tests and modules started and not finished
in a named ETS table the job owns, deleted when the run ends so the health check never
sees it. The timeout result then carries `running` and `running_modules`, and a probe
timeout names the test that hung (or its module, outside its tests). ExUnit's own
per-test timeout names a test that hangs in its body; the deadline is what catches a test
with a longer `@tag timeout` and a hang in `setup_all` or `on_exit`.
Each job also gives its tests an IO device (`Peer.TestOutput`, 0.5.0) as the group leader
ExUnit's processes inherit: it passes every request on unchanged and keeps what each test
wrote (found by the process label ExUnit gives a test process, or through `$callers`), and
the formatter puts the last 4 000 bytes in a failure as `output`, which the probe and
baseline errors carry. Output outside the group leader (a port's or an OS command's own
stderr, Logger) is not seen. The device and the running table go before the health check.

Baseline and probe:

- Tests needed (E6) = the union of the tests of every scheduled job, after the probe;
  every runnable test when any mutant is in the boot set. Nothing when no job needs a
  test (all mutants ignored, uncovered or not compiling). In a gate run (0.6.0,
  HOL-610) the jobs counted are those a `--no-cache` run would schedule: every mutant of
  the build, the reused survivors' included, not the misses and held kills alone
  (§10.10). The inner lane counts its own jobs only.
- Sharded across workers (`Pool.Baseline`), longest first by duration (I14), each
  test to the least loaded shard; the run passes no durations yet, so each worker gets the
  same number of tests. Every worker runs at least one shard (partition
  check, I19): with fewer tests than workers, tests are repeated. `max_failures:
  :infinity`. E5 decision: the probe is a pass of its own (`Coverage.Probe`), not a
  flag on the baseline, because file attribution needs one test file per job while the
  baseline packs tests; the runner (E6) may fold the two together.
- A failing test is re-run once on the same worker. Still failing: exit 3 "tests fail
  with every mutant off"; passing the second time: exit 3 "flaky baseline". E4 decision:
  both stop the run (the first design stopped only the first), because a mutant scored
  against a flaky test is a false kill, as Mutare's baseline also refuses. Each test's
  duration is recorded; memory and atoms come with every job result. A re-run that does
  not complete (harness error, deadline, dead peer) is exit 3 too, never read as a pass.
  A shard whose run drifts has recycled its worker, so it runs again on the fresh peer;
  that second run is the one that proves the worker and whose failures are re-run, so
  the re-run happens on the same VM. Drift again is exit 3 "the baseline drifts on a
  fresh worker". HOL-216 (0.6.1): that message named only the shard's modules, so on
  notbot nobody could tell that `client_test.exs` left a process behind, and a run was
  lost finding it. The second drift recycled the worker; the shard's modules now run on
  it one at a time, in the shard's order. One rule (0.6.1 review, round 4): a module
  "left it" only when its tests gave the results they gave in the shard's run (none
  failing that passed there; a test failing in both is said, "<file>, a test of it
  failing alone as in the shard", also past the first 5, as a leak may be on its failure
  path, V6 of round 5, or on another test of it, V4 of round 6) and it added a name
  (registered names, named tables, modules) that run added, the one fact a run alone
  shows; the search stops there, and the message adds "Run on a fresh worker one test
  module at a time, test/x_test.exs (XTest) left it: <its drift>" (the file from the
  inventory the engine passes). Every other such module whose drift is of the shard's
  kind is a candidate, and the search goes on past it: of a kind the shard added a name
  of when it added names (a process leak comes with most), else of a kind of state it
  shares (processes, ETS tables, the tree). Candidates are worded as such, also one
  alone ("a candidate, run alone with its tests passing, left state of the same kind:
  <file>: <drift>"; several "N candidates, each ...: <file>: <drift> -- <file>:
  <drift>", the first 5 with their drift, then "and N more: <files>"). With neither, "no
  module, run alone with no test failing that passed in the shard, left the same state"
  (with a module failing in both named, the phrase "run alone with its tests passing"
  becomes that too). What a module leaves alone shows neither that it leaves it in the
  shard nor that another does not: a leak may show only alone (one module's state set up
  by another), be removed by a later module, or be under a name unique per run. Review
  rounds: the first version named the first module that drifted alone, also one whose
  tests failed alone and leaked on their failure path (R1), or one whose state another
  module of the shard removes (R2); the second said "it comes from several together"
  where one module had left a name unique to its run (R4); the third named the first
  module of the same kind (R9, R13); and from the first on, when the shard added no
  name, a module of the same kind was said to have left it (N1d, N6d, found in the
  fourth). The search stops at a run that says nothing (then the message is as before),
  and costs at most one more run of the shard, on a run that fails anyway, and a worker
  recycle for each module whose run alone drifts (each drift recycles the worker it was
  on).
- Probe (`Juggernaut.Coverage.Probe`, E5): one job per test file (its runnable tests,
  switch `-1`, `max_failures: :infinity`). HOL-600 (0.6.1): the files wait in one queue,
  longest first by the time each took when it was last probed (the index record's `us`,
  kept for a record a change made stale; a file never probed first, then by name), and
  each worker takes the next file when it is free. Before, the files were packed onto
  the workers by test durations the engine never passed, so all cost 0 and they were
  dealt by name: a slow file could start last behind others on its worker. On a copy of
  `plain_lib` with eight files of 0.9 s and one of 6 s, 4 workers, after a
  `test_helper.exs` change, with the index kept: the probe took 7.83 s, now 6.01 s (three
  runs each, within 10 ms); a first probe, with no times recorded, goes by name and takes
  as long as before. Which test the index credits with a site it reaches only through state
  the residue check cannot see (a private ETS table) follows the order the files run in,
  now each file's last time and, with several workers, which is free first (0.6.1
  review). A failing test, a job that does not complete or a worker error is exit 3:
  coverage from a broken job would be wrong; no worker takes a file after it, and of the
  files that failed the first in the queue's order is named. A job that drifted has
  recycled its worker; its hits stand.
  D4: a probe job also reports what it leaves (`left`, the residue check after the job);
  one that leaves residue recycles its worker once the worker has taken its next file, so
  that file runs once on a fresh worker instead of running, finding the residue and
  running again (notcomputer's probe recycled 58 times on `Notcomputer.Debug.Buffer` and
  `Backend.Fake` state, each a boot plus a second run); a worker that finds the queue
  empty is not recycled. The entry check still runs.
  Passing the probe's per-test times to the baseline was tried and dropped: the baseline
  took 1.81 s with them and without them on the same project, as dealing the tests in
  order already spread its four slow tests over the four workers.
- Recorder (`Juggernaut.Peer.Recorder`, E5): a public ETS set owned by a holder process
  of its own (a `:peer` call's process exits when the call returns). `Switch.site/2` in
  probe mode calls `Recorder.hit(first)`, which stores `{site, label}` once, in the
  hitting process. Labels come from process provenance, never from time windows (I6):
  1. the process's own label, when ExUnit set it (`{module, name}` with `module` a test
     module; ExUnit 1.20 labels each test process, deps:exunit) → `{:test, id}`;
  2. else a walk, depth first, each pid once, at most 64 pids, over the processes it acts
     for: `$juggernaut_from` (the caller of the GenServer call it is serving), `$callers`,
     `$ancestors`, then its spawning parent (`Process.info(pid, :parent)`); each pid
     reached is resolved through its own `$callers`, `$ancestors` and parent, but never
     its `$juggernaut_from`: a server's served caller is whichever caller it serves now,
     not the one it served when it spawned a helper, so following it from another
     process would be timing-based attribution. A helper or `Task` a server spawns is
     therefore unattributed unless its own `$callers` reach a test. A test label found →
     that test;
     the job's own process (the one in `ExUnit.run/1`) reached → `:job`, which the
     controller turns into `{:file, file}`;
  3. else `{:none, {kind, who}}`: `kind` is the message the process was handling
     (`:call`, `:cast`, `:info`) or `:process`, `who` its registered name or initial call.
  The walk's answer is kept in the process dictionary until `$callers`, the served caller
  or the message kind changes, or the process that gave the label dies; a dead pid ends
  its branch (its links cannot be read), so a process outliving its test is unattributed.
  E5 decision (replaces "instrument `handle_call/3` at clause entry"): the served caller
  comes from a `:sys` debug function (`Recorder.debug/3`, ServerCalls generalised) that
  `start_job/2` installs on every idle `gen_server`/`gen_statem` worker of the app's
  supervision tree (named and anonymous children) and `finish_job/0` removes. It needs
  no change to the schemata, and covers every hit in the server's process, whatever
  module the hit is in and whether or not the callback module is mutated in this run
  (in a `--changed` run it often is not). Limit: a server started during a probe job
  (a `DynamicSupervisor` child started by a test's call) has no debug function until
  the next job, so its calls in that job are unattributed (whole suite: conservative).
  `setup_all` (its process's parent is the module's process, whose parent is the job's)
  and `on_exit` (callbacks run in a runner spawned by the module's process) reach the job,
  so they map to the whole file, with no stack inspection (an `on_exit` closure's frame is
  gone by tail call [M]).
- Coverage index (`coverage/index.etf`, `Coverage.Index`, E5): one record per test file
  (its SHA-256, the SHA-256 of each mutated source file it was probed against, the
  fingerprint of each source file's mutant keys it was probed for, the source files it
  hit, its hits by mutant key, its clock), plus `globals`, the SHA-256 of `mix.lock`,
  `config/` and every file under the test paths that is not a test file (helpers,
  support), and `key_sets` (the keys behind each fingerprint; format 2). Keys, not
  switches, because switches change with every build; test ids as strings, so reading
  the index (`binary_to_term(_, [:safe])`) creates no atoms. Re-probe (`stale/2`):
  everything without an index or when `globals` changed; else new or changed test
  files, test files that hit a source file that changed, test files probed before a
  source file was mutated, and test files probed for fewer of a source file's mutants
  than the run has (its keys not all among the probed ones: another operator set, a
  Juggernaut upgrade, an earlier run over a subset). Hits are stored only under the keys
  a probe ran for, so without that last rule a new mutant on a probed site would find no
  labels and be reported `no_coverage`. A run over a subset of the probed keys reuses
  the index. Limit: a test file that never hit
  a changed source file is kept, although the change could make it reach that file
  through code that had no sites. F0 decision (B4: a one-line edit in
  `Notbot.Status` re-probed the whole suite, 168.65 s, because every test file was
  probed for fewer of `status.ex`'s mutants than the edited run had): format 3 keeps,
  per test file and source file, the functions it ran sites of (`hit_functions`), the
  functions that had mutants then (`site_functions`), and the hashes of both
  (`Cache.Footprint`). A changed source re-probes a test file only when a function it ran
  sites of hashes differently; new mutant keys re-probe it only when they are in a
  function it ran sites of, or, when it hit that file, in a function that had no
  mutants when it was probed (who runs such a function was never seen). F0 verify
  decision (format 4): `functions` also holds the hash of every other function the
  source writes, and a changed source re-probes every test file that hit it when a
  function without mutants there was added, removed or edited (a test file can reach
  new sites through it). Limit, the general case of site-level coverage: an edit can
  send a test file to sites it never hit through code the index cannot see it run, so
  the file is kept when the edited code is in a source it never hit (a file without
  mutants, or one it reached only through functions without sites) or in a function
  with mutants whose sites it never ran (entered through a clause with no sites). Its
  coverage of what it reaches now is missing until it is probed again, so a mutant only
  it kills can read as survived or `no_coverage`; a core survivor's reconfirmation runs
  every test file that hit its source, which recovers the second case, not the first.
  Beside the records, `seen` (HOL-461) keeps every function each test file was ever seen
  to run sites of, by source file. Only the `--changed` scope reads it (§3): a record
  holds the last probe alone, and every run that probes writes one before its baseline, an
  `inner` run, a check and a run that then stops included. Nothing is dropped from it. A
  first design forgot the older contents of a test found unchanged against its base, and
  an order of edits and runs fooled it (`--lane inner --since HEAD` after the weakening
  commit); so did dropping coverage under one content (a source edit, gated, then
  undone). The cost is following a changed test to code it covered long ago. `whole`
  beside it names the contents a whole run probed (`--full`, not the inner lane), with
  every test or without the excluded ones, as a run over some files says nothing of the
  others; `--changed` warns of, and `require_index` refuses, a test whose content at the
  base is not among them. Neither says anything of a test added since the base
  (`Git.changes/3`; not a rename's new path), which cannot have weakened anything: it is
  only followed by name. A whole run probes every test that has no such mark, whatever
  else `stale/2` says, so the cache alone never answers it. Format 4 still: an index
  without `seen` reads, its records being what it has seen, none of it whole.
  The marks are kept by `Config.mutant_rules/1` (`paths`, `exclude`, the operator
  families, `raw_calls`, `skip_calls`, `ignore_prefixes` and the version, not the code id,
  so that another build of one release keeps them): a path added since has code no probe
  looked for. Each names the source files the test ran then, and does not count once one
  is gone from the tree and from the base, as `seen` names functions by file (review
  0.6.0-461, B1). The next whole run probes such a test again and replaces its mark, so a
  rebuilt index is quiet. One the branch itself moved or deleted still counts: what took
  its code is a changed file, planned whole. A branch that changes the config, `mix.exs`
  or `mix.lock` is warned, not refused, when the index knew the base under other rules, as
  no index its base can have knows the new ones. A build has no site for a mutant it
  left `unproven`, so no probe sees which tests run its code: such a run marks no test at
  all (N2), and warns (`index_not_whole`). A proven mutant of the same function does not
  help, as a test may run its guard and not its body.
- Selection per mutant (`Coverage.Selection`, E5), from the labels of every hit on its
  site over every test file, first rule that applies: boot set → `boot` (§10.8), keeping as `warm` the selection the rules below give, for its warm-first job; any
  `{:none, _}` → `suite`, reason naming up to three hits ("a cast to
  GenserverApp.Counter"); any `{:file, f}` → `file`, every test of those files plus the
  tests that hit it; tests → `tests`; nothing → `none` (`no_coverage`, no job). A label
  naming a test no longer in the inventory is dropped. The unattributed-to-file rule:
  "provably confined to one file's run" is proven by provenance (the process descends
  from that file's job), never by when the hit happened.

### 10.6 Scheduling (I14)

`Juggernaut.Runner.Schedule` (pure) and `Juggernaut.Runner` (dispatch), E6.

- Tests within a job: the previous killer (last recorded run; the cache, E7) first, then
  ascending recorded duration. `max_failures: 1` ends the job at the first kill. E6
  decision: ExUnit orders the tests of one run itself (modules, shuffled by the seed),
  so the order is made real by a *strike*, a first run of some tests alone, and the rest
  only when it does not kill: the previous killer when it is one of the job's tests; else,
  for a `tests` selection of at least three tests, the cheapest of them; else no strike.
  A strike costs one extra job when it misses, and saves the rest of the selection when
  it kills.
- Probe-guided order (D2): a `suite` or `file` selection keeps its `hits`, the tests the
  probe saw hit the site themselves (`Coverage.Selection`). A job's tests order as the
  previous killer, then the hits, then the rest, each by ascending duration
  (`Schedule.order/4`); a `suite` or `file` job whose hits are some but not all of its
  tests strikes with the hits. Every run of a job, its control's included, sends the
  job's module order (`Runner.module_order/1`: each module where its first test is),
  and the worker names the selected modules to ExUnit in that order, the others after,
  sorted (`Peer.Runner.modules/2`). A subset of the job's tests keeps the same relative
  order, so a control still replays the kill's sync modules in its order. Rationale:
  since `3a8c573` sorted the modules for that replay, a suite job ran every module
  sorted before the killer's (notbot: suite-job p50 151 ms to 6.1 s). The boot lane
  keeps sorted modules: its slot control is one suite run shared by every kill of the
  slot, so a per-mutant order could not be replayed by it.
- Test lanes (E1, `Juggernaut.TestLanes`): the boot inventory lists each test's set tags
  (`Peer.Boot.inventory/2`), and `test_lanes.integration` (tags and file globs; default
  the tag `:integration` and `test/integration/`) makes a test an integration test; every
  other is a unit test. A job's unit tests come first and its integration tests after,
  each lane ordered as above with a strike of its own, and its runs are staged
  (`Schedule.stages/3`): the unit lane's strike, the rest of the unit lane, then, only
  when all of them passed, the integration lane's strike and the rest. The boot lane runs
  its suite the same way (`BootLane.staged/3`), and its control makes the suite's lane
  runs, so it covers a kill in either lane (`BootLane.lane_runs?/2`). A kill made by an
  integration-lane run is `test_lane: :integration`: killed only by integration, since
  every unit test of its selection passed first. It counts as killed for the gate and
  is reported apart in every view (`counts.integration_only`). Decision: lanes are
  staged per job, on the same worker, rather than in two passes over the pool: it needs
  no second dispatch, the control replays the kill's runs as before, and a mutant's
  integration tests run only when its unit tests have all passed, which is what "killed
  only by integration" means.
- Jobs: estimated cost = sum of selected tests' recorded durations; dispatched longest
  first (LPT, ties by mutant id) to the first idle worker. Each job runs in its own
  process, so a crash on the controller's side is that mutant's `harness_error`. A worker
  that cannot boot again after a recycle takes no more jobs; jobs left with no worker are
  `harness_error`. Warm-first jobs (§10.8) are ordinary jobs of the pool's queue. Boot-lane
  jobs (the whole boot set; a warm-first kill gives its job a strike) are queued
  separately and run after the pool stops, as many at once as the lane's concurrency.
- `--max-mutants N` takes the first N in dispatch order (boot-lane jobs get what is
  left of N); `--budget` stops dispatch once spent, counted from the start of the run;
  `--fail-fast` stops dispatch once `Verdict.failed_already?/3` holds: the gate fails
  even if every mutant still to run were killed (a core survivor; a file whose survivors
  already exceed what its threshold allows; a NoCoverage under `no_coverage: :fail`).
  Jobs already running finish. Unrun mutants are `pending` with the reason.

### 10.7 Statuses, kill kinds, timeouts

- Timeouts are per test lane (E3): each run is one lane's (§10.6), and has that lane's
  timeout and deadline, the unit lane from `timeout`, the integration lane from
  `test_lanes.integration.timeout` (each key defaulting to `timeout`'s), calibrated from
  that lane's tests only.
- Per-test ExUnit `timeout` = `max(min_ms, multiplier × the slowest selected test's
  recorded time)` (ExUnit has one timeout per run). Job deadline = `max(that timeout,
  multiplier × estimated cost)`, plus the worker's 2 s slack; past it the controller
  kills the worker: status killed, kind `timeout`, worker recycled. E6: the deadline is
  never below the test timeout, so a test's own timeout fires first and keeps the worker.
- Kill kind (`Juggernaut.Runner.Classify`, its table golden-tested in
  `test/golden/status_table.md`) from the first failing test's state (deps:exunit
  table): `ExUnit.AssertionError` → `assertion`; other exception, throw or exit →
  `exception`; a test made invalid by a failing `setup_all` → `exception`;
  `ExUnit.TimeoutError` → `timeout`; `{:EXIT, pid}` reason → `crash`; worker death with
  the switch set and an exit status of the VM's own (`peer_down: :crash`: `System.halt`,
  `:init.stop`, an atom table or memory abort, all below 128 [M]) → `crash`; app start
  failure in the boot lane → `boot`. [M] Each of assertion, exception, throw, test
  timeout, linked exit, `System.halt`, an abort and a passed deadline is produced by a
  real worker in `test/fixtures/kill_kinds`.
- Death by signal (F6, HOL-175; replaces "exit 137 → `crash`" above, by design until
  0.5.1). A worker killed by a signal with the switch set is not decided by that death:
  the OOM killer, a CI timeout or `pkill` kills workers whatever their mutant, and 0.5.0
  scored each as a crash kill (the Phoenix feedback, measured: every worker `kill -9`'d
  once turned 57.1% FAIL into 100.0% PASS). The port reports a death by signal N as exit
  status 128 + N (`Pool.Signal`; [M] SIGKILL 137, SIGABRT 134, SIGSEGV 139). The VM
  traps SIGTERM and stops cleanly with status 0, like `System.halt(0)` [M], so each
  worker leaves SIGTERM to the OS (`Peer.Boot.park/1`, `:os.set_signal(:sigterm,
  :default)`) and dies by it with 143 [M]. Owner decision (prior art: StrykerJS and
  Stryker4s retry): the mutant runs once more on a fresh worker (the worker recycles
  itself after a death; a boot-lane job boots again). That verdict stands, unless the
  worker dies by a signal again: then a fault the VM raises on itself (SIGSEGV,
  SIGABRT, SIGILL, SIGFPE, SIGTRAP: the mutant's doing) is a crash kill whose reason
  names the signal, and any other (SIGKILL, SIGTERM, SIGINT, SIGHUP, ...: from outside
  the tests) leaves the mutant `unproven` ("the worker died by SIGKILL twice ..."). The
  second death decides. Signals with numbers that differ between Linux and macOS (SIGBUS
  among them) are named `signal N` and read as from outside, so they can make a mutant
  unproven but never a false kill. A mutant that halts with status 129 or more would read
  as a signal; no operator writes one. A death while every mutant is off (a control) is
  still a failed control (§10.8). The result's `signals` lists the deaths in order, and
  the summary counts them by signal (`signal_deaths`, the `Deaths` line), since under
  real memory pressure the retry may die too. A run that died is never cached: it has no
  footprint (§10.5) [M: `RunnerFootprintTest`]; owner decision (review Finding 2): a
  retry that settles is a whole run on a fresh worker with its own footprint, so its
  result is cached as any, with the death it followed in `signals` [M:
  `RunnerFootprintTest`, `CacheTest`]. Owner decision (review Finding 1, the s5 repro: a
  second round of kills turned 57.1% FAIL into 100.0% PASS through `unproven`): when no
  rule fails, but one would with every mutant left `unproven` by two deaths by a signal
  (from 0.6.0: of `origin` `:signal` or `:timeout`) counted as survived, the verdict is `incomplete` (exit 1, the rule for `pending`), and
  each such rule is an `incomplete` failure with the file (`null` for the run) and the
  score it would have; the mirror of `failed_already?/3`, which leaves them out, so
  `--fail-fast` runs on. A mutant the build left `unproven` (`origin: :build`) fails
  nothing in 0.5.x, and from 0.6.0 fails the rule `unproven` in a core file (below). [M] `test/fixtures/kill_kinds` kills its
  own worker with SIGKILL and SIGTERM (unproven) and aborts it (crash, SIGABRT twice).
  Cost (review, measured with a 1.2 GB container): a mutant whose own memory use brings in
  the OOM killer dies by SIGKILL twice and is `unproven`, where 0.5.1 made it a crash kill,
  so its file's score can fall. To keep such a mutant killed, cap each test process's heap
  so the test fails before the VM is killed: `env: [{"MIX_TEST_PARTITION",
  "${MIX_TEST_PARTITION}_jg{worker}"}, {"ERL_FLAGS", "+hmax N +hmaxk true"}]` (`env`
  replaces its default, so the partition template is repeated). Memory that runs out
  inside the VM (a failed allocation under `ulimit -v` or strict overcommit: `Cannot
  allocate`, a crash dump) exits with status 1, no signal, so it is a crash kill at once,
  without a retry [M review: `binary_alloc: Cannot allocate`, exit 1]; where the other
  workers used up the memory, that kill is false, the F6 harm by another route. Reading
  the worker's output for `Cannot allocate` is a follow-up. A control whose worker dies by
  a signal stays a failed control, but its reason names the signal and its category is
  `control` with a retry that can help (`Error.reason_category/1`).
- A job that raises in the peer outside the tests, or a selected-count mismatch, is
  `harness_error`, retried twice on a recycled worker first. A worker death while every
  mutant is off (a control) is a failed control (§10.8).
- Statuses: `killed`, `survived`, `no_coverage`, `ignored`, `equivalent`,
  `compile_error`, `unproven` (not decided, with the reason why: the compile budget ran out,
  the worker died by a signal twice, or a timeout kill did not repeat when confirmed
  (0.6.0, HOL-188); counted, not scored; under `unproven: :fail`, the default from 0.6.0,
  one the build left in a core file fails the rule `unproven`, and one left by deaths by
  signal or by a timeout kill can make the run `incomplete`), `harness_error`,
  `pending`. Score = killed / (killed + survived +
  no_coverage) × 100, where `timeouts: :survived` moves timeout kills to survived and
  `no_coverage: :fail` additionally fails the gate on any NoCoverage. Scores are shown
  rounded down to one decimal; rules compare the exact value.
- Gate rules (`Juggernaut.Verdict`): each core file's scored mutants at least the `core`
  threshold (default 100; E6: per file, which at 100 is the same as every core mutant
  killed); each non-core file (`per: :file`) or all non-core mutants together (`per:
  :run`) at least `changed`; `no_coverage: :fail`: one failure per NoCoverage; `unproven: :fail` (the
  default from 0.6.0, HOL-182): one failure per core file with a mutant the build left
  `unproven`, so a core score never rests on mutants that did not run; `failed_already?/3`
  (`--fail-fast`, the inner lane) leaves this rule out, as it knows its mutants before any
  runs, so those runs still run every mutant (review D-1); any
  `pending` → rule `incomplete`, as is each rule that only mutants left `unproven` by
  deaths by signal or by a timeout kill would fail (above). Verdict: any `harness_error` → `error` (exit 3;
  survivors still reported); else any `incomplete` failure → `incomplete` (1); else any
  failure → `fail` (1); else `pass` (0). The inner lane sets `advisory: true` with the same exit codes.

### 10.8 Control, reconfirm, boot lane (I7, I17)

- Control (gate, release): after a kill, replay the job's runs (the strike, then the rest
  when it ran) with the same tests and seed, so in the same order, with switch 0 on the
  same worker. Fails: recycle and run the control first on the fresh worker, before the mutant
  can write anything there. Fails there too: `harness_error` "test fails without the
  mutant: FILE:LINE", `control: :failed`. Passes: recycle again and rerun the mutant (no
  strike) on that fresh worker; its verdict stands (`control: :recovered`). R1 decision:
  the first design reran the mutant and then controlled on the same fresh worker, so a
  mutant that writes a wrong value into shared state (an ETS memo) failed its control
  twice and became a `harness_error`, a false exit 3. R1 final review: the control first
  reran the killing test alone, so a kill caused by state an earlier test of the same run
  leaked (each test passes alone, the second to run fails) passed its control and stood,
  and was cached; the verdict then depended on the worker count. F5 fix (E5-1, round 5 on
  notbot): the replay of the last run is narrowed to the tests that run reached
  (`Runner.control_runs/1`): those it reported finished and those ExUnit started but
  never reported. The kill's run stopped at its first failure (`max_failures: 1`), so
  the tests ExUnit never started never ran with the mutant on; replaying the whole
  selection, as f13131c did, made each `suite` kill's control a whole suite run (notbot:
  suite job p50 151 ms to 55.6 s, cold gate 0.88x of Mutare). The order is kept, within
  a module and across sync modules. Within: ExUnit shuffles a module's whole test list
  with the seed before it drops the tests not selected [M: 20 seeds in
  `Pool.FixtureTest`]. Across: ExUnit runs sync modules in the order it is given them,
  and a worker gives them in the job's order (`Peer.Runner.modules/2`, D2). F5 review: the first
  narrowing named them in the selection `MapSet`'s order, which is sorted only up to 32
  tests and hash order above, so a control of more than 32 tests could run sync modules
  in another order than the kill [M: 48 tests in 8 sync modules, `Pool.FixtureTest`].
  The tests still running in another async module when the kill stopped the run are
  replayed too: ExUnit does not report a test that finishes once `max_failures` is
  reached, so the worker reports it `unfinished`, from ExUnit's `test_started` event
  [M: `Pool.FixtureTest`, an async test in flight at the stop]. Without that, a kill
  caused by state such a test leaked could pass its control and be cached. A kill with
  no outcomes (a passed deadline, a dead worker) replays in full. A struck boot-lane
  kill's own replay is narrowed the same way. A control costs no more than the killing
  run.
- Cold survivor (all lanes): a survivor whose runs reported `residue` (§10.5) recycles
  its worker and runs again (with its strike); the fresh worker's verdict stands. A
  reconfirmation (already fresh) is not run again.
  `control` is `:passed`, `:recovered`, `:failed`, `:skipped` (a kill in the inner lane,
  but for one that rests only on a timeout: that one runs its tests with no mutant in
  every lane, HOL-473) or `nil` (no kill). A boot-lane kill is `:passed` once its slot's
  control passed (a struck kill: once its own replay on a fresh boot passed); in the inner
  lane it is `:skipped`, but a timeout kill whose boot ran the tests has its own control,
  and a boot that hangs does not. A warm-first kill is controlled as any job's.
- Reconfirm (gate, release): a survivor on a core file is rerun on a fresh worker (its
  worker recycled first) with every test of the test files whose probe hit its source
  file. Killed there: status killed, selection `reconfirm`, reason "a selection miss",
  for `profile`. Survived there: the first result stands. Any other result there (a
  `harness_error`) replaces the survivor's, so the run exits 3 instead of reporting a
  survivor it could not confirm (R1: such results were dropped). Not run when dispatch stopped
  early (`--fail-fast`, `--budget`, `--max-mutants`), nor by `check`. [M] Each
  reconfirmation costs a worker boot (about 1.5-1.8 s on `plain_lib`).
- Warm-first (B1, round 5: on notbot's core the boot lane ran 430 `Notbot.Bots.Config`
  mutants one at a time on fresh workers, p50 7.8 s, 93.3% of the cold wall): a
  boot-set mutant whose site the probe also saw tests run after boot (its selection's
  `warm`, §10.5 rules without the boot set: `tests`, `file` or `suite`) first runs as an
  ordinary job on a warm worker with those tests, the mutant switched on after boot
  (selection `warm_first`), controlled as any job's (§10.8 control: replayed with switch
  0 on the same worker, then on a fresh one). Its result is never a verdict (B1 review
  decision, replacing "a kill settles it"): on a warm worker the app booted with the
  mutant off, so state that boot computed from the site (a value kept in a
  `persistent_term`, a parsed config) comes from the original code while the tests call
  the mutated code. A test comparing the two then fails warm and passes its switch-0
  control, yet passes in a real boot, where both sides are mutated: a false kill. Seen on
  a copy of `genserver_app` (`Application` keeping `Limits.limit(5)`, the only test
  `assert Limits.stored() == Limits.limit(5)`): `min` → `max` and the return value →
  `nil` were scored killed warm and survive a boot. No cheap rule tells such a test
  apart (it would need to know which state boot built from the site), so every warm
  result is deferred, never reported, and the boot lane decides every boot-set mutant.
  A warm kill (`Runner.strikes?/1`: a kill, controlled where the lane controls, other
  than a timeout) gives its boot-lane job a strike: the warm job's tests run first on
  the fresh worker, and the rest of the suite only when they pass (`BootLane.strike_then_rest/4`).
  The boot lane's verdict stands either way; the strike only saves the rest of the
  suite when the warm killers also kill after a real boot. Its boot-lane reason says what
  the warm run found (a survivor's reason is kept, so a warm kill that a boot did not
  confirm reads "... killed it, so its tests ran first here (a warm kill is no verdict:
  the app booted with the mutant off)"). `genserver_app`'s `Limits.window/1`, kept at
  boot and checked only against a fresh call, is the fixture: its mutants are killed
  warm and survive in the boot lane. A warm-first job is never looked up in the cache
  (miss `:boot`) and never recorded, since its result is not the mutant's. Counted per
  run in `Run.boot_lane` (boot set, tried warm, killed warm and the job time that took,
  run in the boot lane, killed there by a test of their strike), shown by `profile` and
  the dashboard's Performance page. Cost: the warm jobs' time, on the pool; the saving
  is the rest of the suite for each strike that kills [M on `genserver_app` below; on
  notbot, rounds 5 and 6: 430 tried warm, 430 killed warm in 41.6-51.0 s of job time,
  247 killed again by their strike in the boot lane].
- Test files loaded by run (0.3, `BootLane.lazy_files/2`, `Peer.Boot.load_pending/0`):
  a boot-lane job of more than one run boots with only its first run's test files
  loaded, and loads the rest (every test file not yet loaded, whether or not its tests
  are runnable) before its second run. A struck kill's own control replays the kill's
  runs with the same files at each run. A job that reaches a second run has every test
  file loaded before it, so a survivor has loaded and run the whole suite with the
  mutant on, as with no strike. What changes is when a test file's own load runs the
  mutated code: after the strike instead of before it. A file that fails to load then is
  a boot kill (as at boot), checked by the slot's control, which loads every file. A
  boot whose first files fail to load boots again with all of them, since a test file
  can need a module another one defines; only that boot's failure counts. A load takes
  the snapshot and health fingerprint again (§10.5), so the next run is compared with
  the worker as it now is. Why [M, notbot, `mix juggernaut.profile` "Boot-lane jobs by
  part", 0.2.2 plus boot clocks]: the `tests` stage (all 189 test files compiled on the
  worker's 2 schedulers) was 11.6 s p50 of each boot and each struck kill's control boot
  12.4 s p50; together about 90% of the boot lane. After [M, `docs/benchmarks.md`
  "Boot-lane test files"]: `tests` 722 ms p50, control boot 1.1 s p50, notbot's
  boot_lane 14 min 55 s to 3 min 12 s and its cold core gate 1035 s to 332 s, with the
  same 2052 kills.
- Open, needs the operator's decision (B1 review): round 5 asked for the boot lane to
  run in parallel and warm-first, so that notbot's 430 `Notbot.Bots.Config` boot-set
  mutants mostly settle on warm workers. Warm settling was withdrawn (above: a warm kill
  is not a sound verdict), which changes that brief item, and the speed target is not
  met: every boot-set mutant still gets a fresh boot. What is left, measured on
  `genserver_app` (`docs/benchmarks.md`, "Final behaviour", medians of 3 against
  `ce167af`): boot_lane phase 59.5 s to 46.0 s (1.29x with 4 slots), wall 107.4 s to
  96.9 s (1.11x); the warm-first jobs add 7.9-11.8 s of pool job time and decide
  nothing; 6 of 11 strikes kill after a boot, each then paying its own control's boot.
  Choices for the operator: keep warm-first as strikes (as now); drop warm-first (saves
  the warm jobs, loses the strikes); or accept a narrower warm verdict that needs the
  project to declare which state boot builds from which code. Measured on notbot as
  committed (warm kills as strikes; rounds 5 and 6, `docs/benchmarks.md`): 0 of 430
  settled warm, boot_lane 38 min 37 s to 19 min 34 s with 8 slots (1.97x), each boot
  3.4x slower at p50. Decided in the plan agreed with the operator (E2, 2026-11-25): the
  third choice, as warm-safe declarations (below); warm-first stays as strikes for
  everything else.
- Warm-safe declarations (E2, `Juggernaut.WarmSafe`, the committed
  `.juggernaut.warm_safe.json`, §7.5): a person declares that a function's boot-set
  mutants may be judged on a warm worker. In the inner and gate lanes such a mutant, when
  tests run its code again after boot (its selection's `warm` is `tests`, `file` or
  `suite`), is an ordinary job with those tests (`Schedule.plan/2` `:warm_safe`,
  selection `warm_first` without the `warm_first` flag): controlled as any job's, its
  result is the verdict, and it is not listed for the boot lane. A boot-set mutant no
  test runs after boot still boots fresh, declared or not. The release lane ignores every
  declaration, and so does a request with `warm_safe: false` (`mix juggernaut.advise
  --verify`): every boot-set mutant boots fresh there. A warm-settled result is never
  looked up in the cache nor written to it (miss `:boot`), so revoking a declaration
  takes effect on the next run. Evidence: each run records, for every warm-first attempt
  that was killed or survived, its outcome and the hash of the mutated function as the
  run saw it (`Run.boot_lane.warm`); with the boot lane's result for the same mutant
  that is a *pair* (`WarmSafe.pairs/2`). A declaration needs at least one pair at the
  function's current hash and no pair that disagrees (warm killed and fresh survived,
  the false kill above, or the reverse); it records the function's hash and lapses when
  that changes, like a triage claim. On core code it changes nothing until a person
  acknowledges it. Declaring and acknowledging are refused to an actor whose name
  starts with `agent` (`JUGGERNAUT_ACTOR`, `--as`). Soundness: the declaration is the
  project's claim, checked against every pair seen at that code, that nothing boot
  builds from the function makes a warm result differ from a boot's; `genserver_app`'s
  `Limits.limit/1` (all pairs agree) can be declared and `Limits.window/1` (warm kills,
  fresh survivors) cannot. Limit: the pairs are a sample of the function's mutants in
  the runs seen; a mutant never paired may still differ, which is why a person decides
  and the release lane never relies on it.
- Boot lane: each boot-set mutant runs on a fresh worker with the switch set before
  app start. App fails to start: killed `boot`. Otherwise the whole suite runs with
  `max_failures: 1` (its strike first, when it has one). It runs after the pool has
  stopped. D4: with `spares: true` (§4) each slot has a held worker
  (`BootLane.start_held/2`) whose parked spare is the slot's next VM: a job reboots it
  with the mutant's switch, from the spare, and the next spare parks while the job runs.
  A parked VM holds no connection, so the slots and the budget are as below; a held
  worker's recycle mid-job reboots with the same switch, as a fresh worker per job did.
  B1 decision (replaces E6's one at a time): up to `BootLane.concurrency/2`
  boot workers run at once, one per slot
  (`{:boot, slot}` in the runner), each with its own partition (`{worker}` = `boot<slot>`,
  so its own database, created and migrated by its `worker_setup` once and reused by the
  slot's later boots) and its own progress file and cover export; a slot never runs two
  boots at once, so no two boots share a database or a file. Concurrency: every peer
  holds the same connections (`per_worker`, §4), so with a `connections` budget the lane
  gets what the pool workers still up leave of it (none in a run of its own; the
  server's stay up); with no budget and the pool stopped, as many as the pool had, whose
  connections the pool's boot already held at once; with no budget beside a live pool
  (server), one at a time. Never more than the pool size or the jobs. The lane never
  goes over the budget (B1 review fix, replacing the accepted limit of one boot worker
  over it beside a full server pool, which the brief's "stay within the connection
  budget" did not allow): the server sizes its pool with one peer's room kept out of a
  budget that binds (`Engine.pool_options/2` with reserve 1, `Env.size/3`), so the lane
  beside it has room for one boot worker. The cost is one warm worker fewer, only when
  the budget (not `workers`) sets the server's pool size. A budget that fits only one
  peer still gives the server one worker; the lane then has no room, does not run, and
  its mutants are `pending` with the reason ("... leaves no room for a boot worker, so
  the boot lane does not run (a budget of 8 gives it one: 2 peers at 4)"). The choice and its
  reason go out as a `boot_lane` event (shown live) and into `Run.boot_lane`. notbot
  (`SHOW max_connections` on `nbdev-db`: 100; 4 connections a peer) runs 8 at once.
  Limit: a mutant that writes outside the test sandbox at boot can leave data in its
  slot's database for that slot's later boots; a kill it causes there, after the slot's
  control has passed, stands (each slot's control runs once, at its first kill).
  `Juggernaut.Runner.BootLane.run/2` (E5): a boot that fails in the `start` or `tests`
  stage (switch on) is `{:killed, :boot, message}`; a peer lost once the switch is on
  (the boot marks a progress file just before setting it, `Boot.mark_switched/1`) is
  `{:died, signal, message}` when it died by a signal (`details.signal`; the runner
  boots the mutant once more, §10.7), `{:killed, :crash, message}` when it died
  otherwise (`System.halt`, VM abort) and
  `{:killed, :timeout, message}` when it hung past `boot_timeout_ms` (the worker's boot
  error says which: `details.lost`); one that fails in `project` or `setup`, or a peer
  lost before the mark (switch not yet on), is an infrastructure error (the mutant's
  `harness_error`); otherwise `{:ran, result}`, classified as a job (with a strike that
  passed, the rest's result with the strike's outcomes and counts in front). The worker
  is stopped (unlinked first, so only its peer takes the shutdown).
- Boot-lane control (gate, release; R1 final review): the lane runs its suite once on a
  fresh boot worker with switch 0, the same tests and the same seed as every boot-lane
  job. The pool baseline is sharded, so it never showed the whole suite passing in one
  VM, nor a boot partition at all; without this, a boot-lane kill could come from an
  order-dependent suite and stand uncontrolled. B1 decision (item 3 of round 5: f13131c
  ran it before the first mutant, serially, in every run with boot-lane mutants): it is
  the cheapest sound control, one whole-suite run that serves every kill, since a
  boot-lane job's order is fixed by the seed over the whole suite and any shorter replay
  would change it. So it is kept, but made lazy and parallel, and it is per slot: a
  slot's first boot-lane kill asks for that slot's control, which runs on that slot
  (its worker came back idle with the kill, so the control goes before the slot's next
  job) while the other slots go on, and the slot's kills wait for it (held, not
  reported). It passes: those and every later kill from that slot are
  `control: :passed`. It fails (a test fails, the app does not start, the worker does
  not boot): each kill from that slot is a `harness_error` "the boot lane's control
  failed: ...", `control: :failed` (exit 3); survivors stand, since they ran the whole
  suite with the mutant on and nothing failed. Kills at boot (`boot`, a dead or hung
  peer) wait for it too: the pool's boots used other partitions, and a slot's
  environment (its database) is what the control proves. It runs the whole suite, never
  a job's strike. R5 final review fix (replacing one control on the next free slot for
  the whole lane): each slot has its own database, and it outlives the run, so a row
  left there (by an aborted run, by a test writing outside the sandbox, by an earlier
  boot-time write) can make every job on that slot fail. With one control, a kill from
  slot 1 ran it on slot 1, it passed, and every later slot-2 kill stood as
  `control: :passed`, about 16 false kills hiding survivors on a 30-mutant fixture
  (`ecto_app` copy with a boot-time setup and one row in slot 2's database); which slot
  the first kill came from decided whether the run reported false kills or exit 3.
  Cost: up to one control per slot that kills (notbot: 8 slots, so up to 8 whole-suite
  runs where there was 1, overlapped with the other slots), against no false kill from
  a slot's leftover state. A polluted slot still makes its own kills `harness_error`
  (exit 3) rather than verdicts; the lane does not reset slot databases.
  Struck kills (B1 review fix): a kill whose runs were not the whole suite in one run
  (its strike alone killed, or its strike passed and the rest killed) is not covered by
  the lane's control, which never makes those runs: a test that passes only after state
  an earlier test or job left (notbot's `lasting_supervisors`) fails as the first test
  of a fresh boot, so it kills in the strike, and passes both the warm control (the warm
  worker held that state) and the lane's (in the whole suite it runs after the test that
  sets it up). So a struck kill gets a control of its own: `BootLane.run/2` reports the
  runs it made (`:runs`: `[strike]` or `[strike, rest]`), and the runner, in the same
  job and slot, boots a fresh worker with switch 0 and makes exactly those runs again
  (`:replay`, `BootLane.replay/3`), same tests and seed, so in the same order, stopping
  at the first that fails. Passing: `control: :passed`. Failing (a test, the app not
  starting, no verdict): `harness_error` "the kill's own control failed: ...",
  `control: :failed`. Such a kill is never held for the lane's control. Cost: one more
  boot per struck kill, plus the strike's tests (a strike kill) or the whole suite (a
  rest kill); a strike kill still skips the rest of the suite with the mutant on and in
  its control. A kill at boot (`boot`, a dead or hung peer) and a kill in one
  whole-suite run (no strike, or one covering the suite) still wait for the lane's
  control. Not run in the inner lane (kills `:skipped`, but for a timeout kill whose boot
  ran the tests: it has a control of its own there, HOL-473), nor when no boot-lane mutant
  is killed. Cost of the lane's control: at most one boot and one whole-suite run per
  slot with a kill, overlapped with the lane's other slots. No kill is left held at the
  end: a boot slot always comes back idle with the kill that wants its control, and a
  wanted control starts on it before the runner dispatches again (the earlier fallback
  for a control with no slot was unreachable and is removed).

### 10.9 Hot loading (server and watch)

After a recompile, for each changed beam: `:code.soft_purge/1`, then load; if soft purge
returns false, recycle the worker (deps:code-loading). A changed beam whose source file
ran as the worker started (its boot footprint, §7.3), or any changed beam when that is
not known, recycles the worker too: what the start did (a GenServer's state, a
persistent term) stays as the old code made it (HOL-610). A warm worker must measure
what a fresh one would, so it hot loads a changed module only when nothing it built at
start depends on more than that module's code; otherwise it recycles: a module loaded from
memory (`Mimic.copy/1`) whose beam changed, and a module a loaded test file depends on as
the compile trace records it (§7.3): through its exports (a struct) on a code change, at
compile time (a macro, a call as the file compiles, `doctest Mod`) on any change to its
beam, docs included, as a doctest is built from them (`Peer.Reload.remember/2`). A module
added or deleted recycles it too: counting reads the modules of the application spec the
worker loaded at start, so a new one would never be counted and a deleted one would stay
loaded. So does a change to a file a loaded test file read as it compiled (a document it
doctests, an `@external_resource`), whose tests were built from it. A changed test file starts a new pool.
An edit that adds or removes a mutant renumbers the metamutants of the later files of the run, so they compile
again with their sources unchanged: a worker recycles when one of them ran as it started or
a test file was compiled against it, and the reason says `renumbered` (its checkout source
was not modified since the worker loaded it). The beam compare stays: hot loading such a
module keeps what its start or its test files were built from, and HOL-610's round 5
review measured wrong warm results without the recycle. Load the
metamutants of one compile unit with `:code.atomic_load/1`.

A warm run never writes the cache (HOL-610 round 7; in the gate or inner lane it reads it,
the release lane and `--no-cache` read nothing): a reload recycles on
what it can see, and the round 6 and 7 reviews found routes it does not: a module moved
to another file with its code unchanged, an edit to a persisted attribute (one read
through `__info__(:attributes)`), project code that `config/runtime.exs` calls (HOL-629)
and a document a `doctest_file` wildcard newly matches. Rather than chase each route, a run
whose workers did not all boot fresh for it (a pool reused from an earlier request, so any
run where a worker was hot loaded) writes no result, no coverage index and no warm record,
and says so in `cache_written` (`a warm run does not write the cache`). A pool the server
booted for the request writes as a cold run does. A wrong warm verdict then lasts only for
the edit loop: the gate decision comes from a cold run (CI), which a warm run cannot
poison.

### 10.10 Verification of cached kills (HOL-610)

A wrong PASS from the cache needs a stale *kill*, or a check the cached run skipped and a
run without the cache makes: its baseline (round 4). Eight review rounds made the cache's inputs more
complete (the load code of test files, rounds 7b to 7e), and each found another way to
write load code; what Elixir runs at compile time cannot be read completely. So the
soundness of a gate is closed at the output instead (`Engine.Verify`): in the gate lane
(the release lane reads no cache), no result the lookup gives as `killed` is reused.

- Invariant: a cached kill is measured by its mutant's normal job, so its result is a
  fresh result of this build by construction. After the lookup (`baseline/6`) the
  reused results split in two: kept (every status but `killed`) and held (every kill, a
  timeout kill included). A held mutant is a miss: it joins the main plan with its normal
  selection, lanes, limits and queue place, and its job's killer (`Schedule.plan/2`'s
  `:killers`, the test struck first) is its cached `killed_by`, over the previous run's
  killer (`killers/1`); a kill with none (a crash before any test failed) keeps that.
  So its job is the job a `--no-cache` run whose history named that killer builds, and
  the runner treats it as any other: retime, control, recycling, signal deaths.
- Why not a job of its own: three review rounds each found a way such a job differed
  from the fresh one and passed a gate that should fail. Round 1 (B1): a kill by timeout
  alone counted. Round 2 (E1/E2): the killing test alone was timed tighter, and what a
  cut-off run left (a persistent term, a lock directory) decided the retimed run.
  Round 3: an integration-lane killer ran alone, where the fresh job runs the unit lane
  first and stops there (G1); the jobs kept another order and recycled nothing after a
  timeout, so one mutant's cut-off run decided another's (f2).
- A result of a held mutant that is a kill again is marked `verified: true` (on the
  result, in the event stream and the run files, never in the cache, whose entries
  stand for no run). The `:reuse` event counts the kept results only.
- Invariant (round 4): a gate run's baseline is a `--no-cache` run's. Its needed tests
  come from the plan of every mutant of the build, the reused results' included, not of
  the misses and held kills only, so a test that covers only a reused survivor runs in
  it too: one that now fails (an environment, a file on disk the cache cannot see) stops
  the gate with exit 3, and one that now writes state on disk does so before the jobs,
  as without the cache. The main jobs are still the misses and the held kills.
- A run the cache answers whole (HOL-132) boots no pool only outside the gate lane: in
  it, any reused result boots one, for that baseline (`Engine.answered/6`).
- The guarantee, exactly: a gate counts no cached kill; every kill it counts was measured
  in this build, after the same baseline, by the job a `--no-cache` run would run whose
  history named the same killers (a held kill's cached `killed_by` struck first, over
  the last scored run's killers, `killers/1`; j-F8), with the exception l1 below.
  Reused survivors' jobs do not run; a
  survivor can only lower the score, provided the tests share no state outside the VM
  between jobs (h-sv): side effects of a mutant's job outside the VM (a file, a shared
  tmp dir) that change another mutant's result are not reproduced, and no residue check
  sees them. The round 4 review's `sv_spur` is such a suite: a held kill's fresh job
  "killed" on a file another job left, where `--no-cache` ran a reused survivor's job in
  between, which cleaned it. Out of scope for 0.6.0: such a suite's `--no-cache` verdict
  is itself a product of job order (one more mutant, or another worker count, flips it
  the same way), and it predates 0.6.0. A `--no-cache` gate is the way to check such a
  suite.
- Exception (l1, review round 4; predates 0.6.0, a fix is planned): a run that may
  write the cache (every default gate, cold or cached) traces each mutant-on run with
  call counting, which slows call-heavy code, while the job deadline comes from
  untraced baseline durations. A run past its deadline has no footprint, so the HOL-188
  confirmation is skipped (`Juggernaut.Runner`; only a per-test timeout kill with a
  complete footprint is run again, f1). A mutant that only slows code can then be killed
  by its deadline in the gate and survive a `--no-cache` run: gate PASS, `--no-cache`
  FAIL. It is not the cache's: a cold gate does the same. The docs name `--no-cache`,
  the release lane and `timeouts: :survived` as the ways to check.
- The cache is written as before, from the main jobs' results: a held mutant's fresh
  result replaces its entry.
- `summary.reused.verify` counts `remeasured` (every held mutant), and of those
  `verified` (killed again), `failed` (any status but a kill, a harness error or
  `pending`) and `errors` (a harness error); one left `pending` is in `remeasured` only.
  It is `nil` only when no verification is wanted (the inner lane, `--no-cache`,
  `cache: false`, `verify?: false`, the release lane); a gate that held no kill reports
  zeros.
- Cost: a cached gate measures its survivors' mutants never and its kills' as a cold run
  does, with their killer first: a unit-lane kill stops at that test; an
  integration-lane kill runs its unit lane first, as any fresh job must. Its baseline
  is a `--no-cache` run's. On the `stale_cache` fixture with a 3 s killing test: cold
  49.7 s, cached gate 40.3 s, `--no-cache` 46.3 s.

The load-code rules stay: they decide what is reused, and so how fast a run is, no longer
whether its verdict is sound. The inner lane trusts cached kills (best effort, as
Stryker's incremental mode and PIT's history do; gates take full runs). A reused warm
pool verifies too, but its workers can hold old test code no reload reaches, which is why
a warm run is still no verdict (§10.9). The decisive e2e
(`juggernaut_verify_cached_kills_run_test.exs`) takes the STALE cases of the round 2 to
7d reviews with the load-code rules switched off, and those of the reviews of the
verification (a timeout, `timeouts: :survived`, state a cut-off test left behind, an
integration-lane killer, a leftover across mutants; round 4: a reused survivor's own
tests failing, or masking another kill through a file, under an unseen change) with them
on: with cached kills reused and the baseline cut to the jobs (`verify?: false`), each
gate is STALE; without, each equals the `--no-cache` truth, whose history names the same
killers.

## 11. Views

All views read the structs of §14 (from the store or a live run); none reads engine
internals.

- **CLI** (V1/V2): §5 formats; `explain`, `survivors`, `history`, `profile`, `compare`.
- **HTML dashboard** (V3), one file, inline CSS and JS, data embedded as a JSON
  `<script type="application/json">`, no external requests (a Content Security Policy
  with `default-src 'none'` forbids them), light and dark themes, usable at 360 px wide.
  Five pages, each a `<section>` by id:
  1. `overview`: the recorded verdict against each gate rule (a rule shows failed exactly
     when the summary lists a failure for it; the page never re-judges; a failed rule shows
     the score and threshold its failure recorded, and since a run records thresholds only
     with failures, a threshold or per-file/per-run split taken from today's configuration
     is labelled "configured now"), counts, scores,
     survivors with the new ones (not survivors of the run recorded before, paired by key)
     first, kill kinds, new ignores, triage claims, reuse, wall time, and trends of score,
     mutants, wall and reuse over the history, labelled with commit and lane.
  2. `codemap`: files → functions, coloured by the share of scored mutants that survived
     (a one-hue ramp; nothing scored is hatched); core marked; a function opens the
     inspector filtered to it.
  3. `inspector`: filter by status/operator/file/function/text; the source as the file
     reads now with a margin marker per mutant; the selected mutant's diff, status, kill
     kind, selection, tests with outcomes and times, killer, nearest miss and re-check
     command. `#inspector/<hash>` opens one mutant.
  4. `tests`: from this run's jobs (reused results apart): tests that ran but never
     killed (passed or failed in a job; excluded and skipped tests did not run), slow killers
     (mean recorded time where they killed), every test.
  5. `performance`: phase clocks, per-mutant percentiles by selection
     (`View.Profile`), fallbacks, worker busy share, recycles, selection misses, phase
     clocks over the history (small multiples, one per phase), reuse over runs.

  V3 decisions: trends are not a page of their own; they sit where they are read (run
  trends on the overview, phase and reuse trends under performance), so five pages, not
  six. A worker timeline needs per-job start times, which `Result` does not record; the
  page shows busy time and share instead. Every figure is recorded or counted from
  recorded statuses (`Juggernaut.Report.Data` computes them; the script only lays them
  out) and each section names its basis: measured, recorded or counted.

  F0 decisions (B9, from the notbot trial's screenshots): the inspector's source shows
  at most five markers a line (the open mutant always among them) and a `+N` for the
  rest, since a line with twenty mutants made the marker column twenty dots wide and
  pushed every line of the file to the right; the overview's Mutants tile breaks down
  the mutants no other tile counts (ignored, equivalent, not compiling, harness errors,
  not run).

  F1 decisions (from the notbot trial's round 3): the inspector's Selection line takes
  its words from the document's `selections` (`View.selection_text/1`, the words
  `explain` prints), not a copy in the script, because the script's own copy kept
  calling a `file` selection "a whole test file" after the CLI learned that it also runs
  the tests of other files that hit the site (B8b). The document writes each test once,
  in `test_refs` (id, name, file, line; sorted by id, then name), and a mutant's `tests`
  and `killed_by` are `[index, duration_ms, outcome]` into it: suite selections list
  every test, so writing tests in full per mutant made notbot's 2067-mutant page 39.5 MB,
  and the shared table brings the same page to 6.6 MB (both measured without sources).
  A test is keyed by its id and name, not its id alone: the tests a `for` loop defines
  on one line share a `file:line` id, and keying by id merged them and gave the killer's
  kill to each. The dashboard, `mix juggernaut.profile` (`View.Profile`) and the
  mutation-testing-elements export (`View.MTE`) all key tests this way. The export lists
  each such test in `testFiles` under the shared id with its own name, and `killedBy` and
  `coveredBy` keep the shared id (unique within `coveredBy`), which then names every test
  on that line: the schema does not require test ids to be unique, and a separate id per
  name would no longer be the `file:line` id the other formats print.

  E1 decisions (test lanes, §10.6): the overview's Killed tile adds how many kills only
  an integration test made, and a `Killed only by integration tests (N)` card after the
  survivors lists them (`Report.Overview.integration_only/2`: mutant, where, killing test;
  a row opens the inspector), shown only when there are some; the inspector has a `Test
  lane` line for a kill (each mutant carries `test_lane`).

## 12. Server and watch (S1)

- `mix juggernaut.server` holds the checkout lock and one pool. It listens on
  `127.0.0.1:<random port>`; `server/server.json` names the port; clients authenticate
  with the token in `server/token` (0600). Frames: `{:packet, 4}` JSON documents (never
  `binary_to_term` from the socket).
- Requests: `run` (argv of `mix juggernaut`), `check` (ids), `status`, `stop`. Requests
  are queued FIFO; one job set runs at a time on the pool; clients receive the NDJSON
  events of their request and the final document, then exit with its code.
- Every request re-runs the `refuse_env` check on the client's environment names
  (I23), the config load, and the sync/compile/hot-load step.
- Idle timeout stops the server (releases DB connections; plan Q9). Never two pools.
- `--watch`: polls mtimes under `paths`, `test_paths` and `config/` every 500 ms
  (no new dependency), debounces 300 ms, and queues a run of the changed clauses, in the
  inner lane when no `--lane` is given (the command line's lane otherwise).
- A run on the pool booted for its request writes the cache as a cold run does; a run on a
  pool reused from an earlier request never writes it (§10.9; in the gate or inner lane it
  reads it, the release lane and `--no-cache` read nothing). A warm verdict
  is for the edit loop; a gate decision comes from a cold run (stop the server, or CI).
  Known warm-only gaps include a module moved to another file with its code unchanged, an
  edit to a persisted attribute, project code that `config/runtime.exs` calls, and a
  document a `doctest_file` wildcard newly matches. Every run on a reused pool, in any
  lane, says `a warm run does not write the cache` (round 7d).

S1 status (built in slice I1; [M] measured in `juggernaut-dev`, one run each):

- Modules: `Juggernaut.Server` (GenServer: lock, listener, queue, pool), `.Server.Protocol`
  (frames, token check with `:crypto.hash_equals/2`), `.Server.Queue` (pure FIFO),
  `.Server.Shell` (the Mix shell while a server runs: output of the job running in the
  calling process goes to its client), `.Server.Client`, `Juggernaut.Watch` and
  `Juggernaut.Peer.Reload` (hot loading, §10.9).
- A job runs the task itself (`CLI.run/3` of `mix juggernaut` or `juggernaut.check`) with
  the client's argv, so an attached run is the standalone run with a warm pool: the test
  asserts equal counts, scores, verdict, exit code and survivors on `plain_lib`.
- Decided while building: the pool boots with the first job, not when the server starts,
  because the workers boot in the sandbox that a run's compile builds. The pool is kept
  while the config fingerprint (it covers `mix.lock`), `mix.exs`, every file under
  `config/` (the application config a worker loads once, at boot) and the test files
  (path and content) stay the same (`Server.pool_key/1`), else stopped and booted again,
  so an attached run after a config edit still equals a standalone one; `status` counts
  the pools booted (`pools`); its size is the server's
  `--workers` or the config's, never a run's `--workers`. Before a warm run's jobs each
  worker loads the beams whose MD5 changed (`:code.soft_purge/1` then
  `:code.atomic_load/1`; old code still running, a changed module whose file ran as the
  worker started, a changed module loaded from memory, or one a loaded test file was
  compiled against, docs included, a change to the modules an application lists (one
  added or deleted, as counting reads the spec loaded at start), or a change to a file a
  loaded test file read as it compiled (a document it doctests), recycles the worker, and
  the reason says `renumbered` when only the mutant numbers moved, §10.9) and disarms call
  counting,
  which arms again on the next measured job. The pool key also holds the sandbox build key
  (`_build/juggernaut.key`: files under `priv/`, git-ignored ones included, the data
  files and named documents, in-repo path dependencies and `cache_env` values), so a change
  to what the start may
  read outside the code starts a new pool. Worker recycles of earlier runs
  are not reported by a later one.
- The client sends the values of its `JUGGERNAUT_*` variables and only the names of the
  others; `refuse_env` runs on those names before a job is queued (exit 2, the name
  printed, never a value). The server holds the checkout lock, so `--no-server` while it
  runs is exit 3 naming the lock: never two pools.
- The acceptor (a process linked to the server) skips a client that gave up
  (`:econnaborted`, `:econnreset`) and drops a connection it cannot hand over; on any
  other accept error it exits, and the server stops with it (`{:shutdown, {:acceptor, _}}`,
  lock and address files released) rather than holding the lock deaf. A `--watch`
  loads and checks `.juggernaut.exs` before the server starts: a bad config is exit 2.
- A server serving a `--watch` (either task) has no idle timeout: it lives as long as the
  watch, which may wait longer than any timeout for the next save. A change that finds no
  server (stopped from another shell) is reported on stderr, never skipped silently, and
  `Server.stop/1` on a server already gone is `:ok`, so the watch still exits 0.
- The token file is created 0600 before the token is written to it
  (`Store.write_atomic/3` with `mode:`), in a `server/` directory set to 0700, so the
  token is never on disk with wider permissions.
- Each client hears `{"queued": n}` when it waits behind others and whenever the queue
  moves, and `{"queued": 0}` exactly once, when its job starts.
- `plain_lib` core file, 2 workers [M]: `pool_boot` 1,814 ms standalone, 1,736 ms for the
  first attached run (it boots the pool), 2 ms for the next attached run (hot load
  only); `compile` 4,101 ms cold, then 1,188 and 1,229 ms; `mutants` 4,580 to 4,836 ms
  in all three (core reconfirmations recycle workers, which a warm pool does not avoid).
- Not done: `server/server.json` is not re-checked against a running pid beyond a
  connection attempt (a stale file is treated as no server); the client does not
  reconnect if the server stops mid-job (exit 3: since 0.5.0 `Client.attach/3` returns
  the error, category `server`, and the task reports it as any other, with the error
  document on stdout in `agent` and `json` and in `--output`; since 0.6.0 also when the
  server's own last frame says so, when the job crashed and when the token is refused, and
  a run the server refuses before it is queued is written to `--output` by the server; a watch prints it and keeps
  watching); `--watch` queues runs of the inner
  lane's default scope when no `--lane` is given (`--since base`), not of the exact changed files; a running job
  is not cancelled when its client disconnects (it may be mid-way through the pool; a
  waiting one is dropped and those behind it are told their new positions);
  `events.ndjson` is not written.

## 13. notbot mapping

| notbot today | Juggernaut |
| --- | --- |
| `.mutare.exs` `call_routes: [{Ecto.Query, :from, :raw}, {Ecto.Schema, :schema, :raw}, {Ecto.Schema, :embedded_schema, :raw}]` | `raw_calls: [{Ecto.Query, :from}, {Ecto.Schema, :schema}, {Ecto.Schema, :embedded_schema}]`, which differ from Mutare's on a pipe: Mutare keeps the value piped in as written, a whole entry mutates it (0.5.2, HOL-172). These three are rarely piped into; `--from-mutare` notes each such route |
| 35 `# mutare:ignore[...]` comments in `lib/` (the plan counts 36) | unchanged: `mutare:ignore` is in `ignore_prefixes` by default; families and labels identical |
| `.gates.exs` `mutation.core` (10 files) | `core:` the same file paths |
| `.gates.exs` `mutation.min_score: 80` | `thresholds: [changed: 80, per: :file]` |
| `.gates.exs` `mutation.excluded` | `exclude:` the same paths |
| `.gates.exs` `mutation.paths: ["lib", "credo", "gates"]` | `paths:` the same |
| gate: NoCoverage fails, timeouts count as survivors | `no_coverage: :fail`, `timeouts: :survived` |
| gate: kill in doubt is a survivor | control replays the job's ordered tests (and the boot lane's suite once) with every mutant off; a doubtful kill becomes `harness_error` (exit 3), never killed |
| `GATES_BASE` (default main, then origin/main) | `JUGGERNAUT_BASE`, or `base:`; notbot's wrapper may pass `GATES_BASE` through |
| secret-name refusal (`mutation_scope.ex`) | `refuse_env: :secrets` (same pattern) |
| `MIX_TEST_PARTITION` per checkout (`bin/dev`) | worker env `${MIX_TEST_PARTITION}_jg{worker}`, DB `notbot_test_<checkout>_jg<i>` |
| test alias `&test/1` running `ecto.create --quiet`, `ecto.migrate --quiet` | `worker_setup: ["ecto.create --quiet", "ecto.migrate --quiet"]` (a function alias cannot be read, so `:test_alias` gives no steps; E4) |
| pool `schedulers_online * 2` | `worker_schedulers: 2` → pool 4 per worker; 8 workers ≈ 32 connections [E]; `connections: [budget: N]` caps the pool once `max_connections` on nbdev-db is read (not read in E4) |
| `cover/mutation-cache.json` (per file) | per-mutant cache in `_build/juggernaut/cache` (the file cache stays notbot's until cutover) |
| reports in `cover/mutation.json` | `runs/<id>/mutation.json`; `--output cover/mutation.json` keeps the old path |
| state tests leave that lasts (Req's Finch pools, sessions, computer watchers) | `lasting_supervisors: [Req.FinchSupervisor, Notbot.Sessions.Supervisor, Notbot.Computers.WatcherSupervisor]` (F0, B1; the drift message names them) |

The resulting notbot `.juggernaut.exs`:

```elixir
[
  paths: ["lib", "credo", "gates"],
  exclude: [...same as .gates.exs mutation.excluded...],
  core: [...same 10 files...],
  thresholds: [core: 100, changed: 80, per: :file],
  no_coverage: :fail,
  timeouts: :survived,
  worker_setup: ["ecto.create --quiet", "ecto.migrate --quiet"],
  lasting_supervisors: [Req.FinchSupervisor, Notbot.Sessions.Supervisor,
                        Notbot.Computers.WatcherSupervisor],
  raw_calls: [{Ecto.Query, :from}, {Ecto.Schema, :schema}, {Ecto.Schema, :embedded_schema}]
]
```

The cutover in notbot (mix.exs, mix.lock, gates/, CONTRACTS, CHANGELOG) is separate work
needing the operator's yes on its frozen files (plan Q13); this repo only proves parity
(§17, slice N1).

## 14. Module map

Namespaces (one module per file, no nesting):

| Namespace | Responsibility | Slice |
| --- | --- | --- |
| `Juggernaut` | Public API: `version/0` (E1); `run/1` and `check/2`, returning `{:ok, Run.t()} \| {:error, Juggernaut.Error.t()}`, arrive with the runner (before it they have nothing to do). | E1, E6 |
| `Juggernaut.Error` | Exception struct `{type: :usage \| :config \| :infrastructure, message, details}`; maps to exit 2/2/3. | E1 |
| `Juggernaut.Config`, `.Config.Schema`, `.Config.Loader`, `.Config.Mutare` | Load, validate, fingerprint; `.mutare.exs` import. | E1 |
| `Juggernaut.CLI`, `.CLI.Task` (behaviour: `cli/0`, `execute/3`), `.CLI.Options`, `.CLI.ExitCode`, `.CLI.Stop` | Shared argv parsing, `--help`, format selection, error reporting, exit mapping (`exit({:shutdown, code})`), a stop by signal (143, 131). | E1 |
| `Juggernaut.Install` | The installer's file edits as pure functions (config template, `.gitignore`, `AGENTS.md` section). | E1 |
| `Juggernaut.Operators.Catalog` | The 47 family names and their categories; `operators:` and ignore filters are checked against it; E2's `Operators.Registry` registers exactly these names. | E1 |
| `Mix.Tasks.Juggernaut*` | Thin: parse, call the API or a view, exit. No logic. | E1-V2, S1 |
| `Juggernaut.Store`, `.Store.Codec`, `.Store.Layout`, `.Store.Runs`, `.Store.History`, `.Store.Lock`, `.Store.Unfinished` | Files of §7 (§14.2). `Store.Writer` (the process that serialises `events.ndjson`, history and cache writes) lands with the runner. | E1, E6 |
| `Juggernaut.Telemetry` | Event names, span and event helpers, a forwarding handler (§15). The NDJSON/history handler feeding `Store.Writer` lands with the runner. | E1, E6 |
| `Juggernaut.Run`, `.Mutant`, `.Result`, `.TestRef`, `.Summary`, `.Phase` | Data structs (§14.1). | E1 |
| `Juggernaut.Plan`, `.Plan.Git`, `.Plan.Hunks`, `.Plan.Glob` | Scope resolution and the run's inventory; git via `System.cmd` through a runner function (tests pass their own, `Plan.resolve/3` `git:`); globs matched without the file system. | E2 |
| `Juggernaut.Mutator`, `.Mutator.Context`, `.Mutator.Walk`, `.Mutator.ModuleScan`, `.Mutator.Tails`, `.Mutator.Calls`, `.Mutator.AST`, `.Operator`, `.Operators.<Family>` (47), `.Operators.Registry`, `.Operators.Helpers` | Sites and mutants: modules and clauses of a file, the walk with positions and flags, return paths, call resolution (aliases, imports, pipes), Sourceror literal helpers. | E2 |
| `Juggernaut.MutantId`, `.Ignore`, `.Ignore.Directive`, `.Routing`, `.Diff`, `.View.DryRun` | Keys and short ids, ignore grammar, raw/skip/arid routing, corrected ranges and a one-hunk unified diff patched over the original lines, the `--dry-run` inventory. | E2 |
| `Juggernaut.Sandbox`, `.Sandbox.Sync`, `.Sandbox.MixExs` | Mirror, and the sandbox `mix.exs` with path dependencies made absolute. | E3 |
| `Juggernaut.Schemata`, `.Schemata.Unit`, `.Schemata.Site`, `.Schemata.Lift`, `.Schemata.Text`, `.Schemata.Compile`, `.Schemata.Poison`, `.Schemata.Bisect` | Metamutants (one unit per file: classification inline or lifted, switch blocks, text splice with a span map), compile, poison (traced rounds, then bisection). | E3 |
| `Juggernaut.Pool` (Supervisor), `.Pool.Worker` (GenServer, owns one `:peer`), `.Pool.Env`, `.Pool.Output` (IO device for the peer's output), `.Pool.Baseline` | Warm pool, partition check, sharded baseline. | E4 |
| `Juggernaut.Peer.Switch` (E3), `.Peer.Boot`, `.Peer.Runner`, `.Peer.Formatter`, `.Peer.Snapshot`, `.Peer.Health`, `.Peer.Recorder` (E5) | Code that runs inside workers (and, for the switch, in the sandbox compile). Never mutated (excluded by default even when Juggernaut tests itself). | E3-E5 |
| `Juggernaut.Coverage`, `.Coverage.Probe`, `.Coverage.Index`, `.Coverage.Selection` | The probe pass, index and selection rules. | E5 |
| `Juggernaut.Runner`, `.Runner.Schedule`, `.Runner.Classify`, `.Runner.BootLane` (its single-mutant run lands in E5), `.Verdict` | Jobs and verdict. | E6 |
| `Juggernaut.TestLanes` | Which tests are integration tests (`test_lanes`), and each lane's timeout config (§10.6, §10.7). | E1 (lanes) |
| `Juggernaut.Engine`, `.Engine.Checkout` | One run end to end (phases, lock, pool, probe, baseline, jobs, boot lane, record) and `check`; the commit and dirty-tree facts. | E6 |
| `Juggernaut.View.Brief` | Interim human summary and agent document of a run (and of `check`) until the V1 views are merged; then `mix juggernaut` renders through `View.Human`/`View.Agent`. | E6 |
| `Juggernaut.Cache`, `.Cache.Footprint`, `.Cache.Weakening`, `.Triage`, `.Engine.Reuse`, `.Peer.Footprint` | Reuse and triage: the cache file and its rules, function hashes and footprints, weakening, the triage file, their use in a run, the worker-side call counting. | E7 |
| `Juggernaut.WarmSafe` | Warm-safe declarations (§7.5): the file, their states, the functions a run settles warm, and the warm/fresh pairs and evidence they rest on. | E2 |
| `Juggernaut.Advise`, `.Advise.Tags`, `.View.Advise` | `mix juggernaut.advise`: categories of mutants and test files from the run and the coverage index, misclassified tests, seams, advice per boot-set function; tags read from test sources; human and agent output. | E2 |
| `Juggernaut.View` (options, survivor listing, paging, excerpts, shared text), `.View.JSON` (ordered objects, UTF-8 scrub), `.View.Human`, `.View.Live` (the live terminal view, a reducer over run events), `.View.Agent`, `.View.Stream`, `.View.Markdown`, `.View.Github`, `.View.MTE` | Formats. | V1 |
| `Juggernaut.View.Explain`, `.View.Survivors`, `.View.History`, `.View.Profile`, `.View.Compare`, `.Compare`, `.Import.MTE`, `.CLI.Inputs` | Analysis views; `Compare` pairs and scores two sides; `Import.MTE` reads a report as a side; `CLI.Inputs` loads a run and the view options (config, sources, test files) for the tasks. | V2 |
| `Juggernaut.Report` (reads the store, writes the page), `.Report.Data` (the embedded document), `.Report.Overview`, `.Report.CodeMap`, `.Report.Tests`, `.Report.Trends`, `.Report.Html`, `.Report.Assets` (`assets/report.css`, `report.js`, read at compile time) | Dashboard. | V3 |
| `Juggernaut.Server`, `.Server.Queue`, `.Server.Protocol`, `.Server.Client`, `.Server.Shell`, `.Watch`, `.Peer.Reload` | Daemon, its Mix shell, file watching, hot loading in workers. | S1 |

Processes (all in the controller VM unless noted):

```
mix juggernaut (task process: Juggernaut.Engine runs here, and Runner's dispatch loop)
├── lock refresher               (linked process; touches the lock every minute)
├── Juggernaut.Pool              (Supervisor, one_for_one; linked, stopped after the jobs)
│   └── Juggernaut.Pool.Worker × N  (GenServer; links its :peer; restarts are recycles)
├── one process per running job  (spawn_monitor; its crash is that mutant's harness_error)
└── boot-lane worker             (Pool.Worker index :boot, one at a time, after the pool)
peer node: Juggernaut.Peer.* modules, the project's app, ExUnit server
```

E6 decision: the runner is a dispatch loop in the calling process (`Juggernaut.Runner.run/3`
keeps the queue, the idle workers and the running jobs, and receives each job's
result), not a GenServer under a `Run.Supervisor`: a run has one caller, and the loop
needs no state outliving it. `Store.Writer` is not built: the controller writes the run
files and the history line once, at the end. S1 may wrap the loop in a server process.
`Runner.Job` and `Runner.Control` are not separate modules: a job and its control are
`Juggernaut.Runner.execute/3`.

Telemetry handlers attached by Juggernaut are remote captures to `Juggernaut.Telemetry`
functions that only send a message (to `Store.Writer`, or any pid through
`attach_forwarder/2`); they never write inline (deps:telemetry).
`:telemetry.persist/0` is never called.

### 14.1 Structs (E1; the views track codes against these)

```elixir
%Juggernaut.Mutant{
  id: String.t(), key: String.t(), switch: pos_integer() | nil,
  file: String.t(), module: module(), function: {atom(), arity()}, clause: non_neg_integer(),
  path: [non_neg_integer()], operator: atom(), variant: String.t() | nil,
  category: atom(), position: :runtime | :pattern | :guard,
  location: %{start: {pos_integer(), pos_integer()}, end: {pos_integer(), pos_integer()}},
  original: String.t(), replacement: String.t(), diff: String.t(),
  core?: boolean(), ignore: nil | %{prefix: String.t(), scope: :line | :region | :file,
                                    filter: [String.t()], reason: String.t(), line: pos_integer()}
}

%Juggernaut.Result{
  mutant_id: String.t(),
  status: :killed | :survived | :no_coverage | :ignored | :equivalent | :compile_error | :unproven | :harness_error | :pending,
  kill_kind: :assertion | :exception | :timeout | :crash | :boot | nil,
  test_lane: :unit | :integration | nil,
  selection: :tests | :file | :suite | :warm_first | :boot | :reconfirm | :none,
  tests: [Juggernaut.TestRef.t()], killed_by: Juggernaut.TestRef.t() | nil,
  nearest_miss: %{test: String.t(), site_hits: pos_integer()} | nil,
  duration_ms: non_neg_integer(), worker: non_neg_integer() | :boot | nil,
  reused_from: String.t() | nil, control: :passed | :recovered | :failed | :skipped | nil,
  reason: String.t() | nil
}

%Juggernaut.TestRef{id: String.t(), module: module(), name: atom(), file: String.t(),
                    line: pos_integer(), duration_ms: non_neg_integer() | nil,
                    outcome: :passed | :failed | :excluded | :skipped | nil}

%Juggernaut.Phase{name: atom(), started_ms: non_neg_integer(), duration_ms: non_neg_integer()}

%Juggernaut.Summary{
  counts: %{atom() => non_neg_integer()}, kill_kinds: %{atom() => non_neg_integer()},
  score: %{run: float() | nil, core: float() | nil, files: %{String.t() => float()}},
  verdict: :pass | :fail | :incomplete | :error, exit_code: 0..3, advisory?: boolean(),
  failures: [%{rule: :core | :changed | :no_coverage | :unproven | :incomplete, file: String.t() | nil,
               mutant_id: String.t() | nil, score: float() | nil, threshold: number() | nil}],
  new_ignores: [map()], new_ignores_since: map() | nil, triage_claims: [map()],
  reused: %{results: non_neg_integer(), recorded_ms: non_neg_integer()},
  wall_ms: non_neg_integer(), timeouts: :killed | :survived | nil
}

%Juggernaut.Run{
  id: String.t(), format: 1, version: String.t(), elixir: String.t(), otp: String.t(),
  lane: :inner | :gate | :release,
  scope: %{kind: :changed | :since | :files | :full, ref: String.t() | nil, files: [String.t()]},
  started_at: DateTime.t(), finished_at: DateTime.t() | nil, actor: String.t() | nil,
  commit: String.t() | nil, dirty?: boolean(), dirty_hash: String.t() | nil,
  config_fingerprint: String.t() | nil, seed: non_neg_integer() | nil, workers: pos_integer() | nil,
  argv: [String.t()], phases: [Juggernaut.Phase.t()],
  mutants: [Juggernaut.Mutant.t()], results: %{String.t() => Juggernaut.Result.t()},
  summary: Juggernaut.Summary.t() | nil, recycles: [%{worker: non_neg_integer() | :boot, reason: String.t()}],
  boot_lane: %{boot_set:, warm_tried:, warm_killed:, warm_ms:, boot_lane:, strike_killed:,
               concurrency:, reason: String.t(),
               warm: %{mutant_id => %{status: :killed | :survived, hash: String.t()}}}
             | nil   # B1: the boot set's record (§10.8); nil without one; E2: `warm`, the pairs' warm side
}
```

Frozen in E1 (each module's `@type t` is the reference). Notes for builders:

- `Run.new/1` takes `:lane` and `:scope` (required) and any other field; it sets `id`,
  `started_at` (UTC, millisecond precision), `actor` (from `JUGGERNAUT_ACTOR` in `:env`),
  `version`, `elixir` and `otp`. `elixir` and `otp` were added in E1 because the history
  record (§7.2) needs the versions the run used, not the reader's. `config_fingerprint`,
  `seed` and `workers` are `nil` until the run knows them.
- `Phase.name` is one of `Phase.names/0` (the §15 phase list). `Mutant.positions/0`,
  `Result.statuses/0`, `kill_kinds/0`, `selections/0`, `controls/0`, `Summary.verdicts/0`,
  `rules/0`, `count_keys/0`, `Run.lanes/0` and `scope_kinds/0` list the enumerations.
- `Summary.counts` keys are `Summary.count_keys/0` (statuses plus `:mutants`, `:timeout`,
  `:reused`, `:integration_only`). `Summary.new_ignores`, `new_ignores_since` and `triage_claims` hold string-keyed maps, exactly
  as the agent JSON shows them (§5.2).
- `Result.scored?/1` is true for `killed`, `survived`, `no_coverage`.
- `Result.test_lane` (E1) is the test lane of the run that killed (§10.6): `:integration`
  when only an integration test did, so every unit test of the job passed first
  (`Result.integration_only?/1`); `nil` for anything but a kill, for a `boot` kill, and in
  a run recorded before test lanes.
- `test/support/fixtures.ex`: `Juggernaut.Fixtures.run/1` returns a finished gate run (6
  mutants: killed by assertion on core, killed by timeout and reused, survived with a
  nearest miss, no coverage, ignored, pending; 7 phases; 2 recycles; a summary with
  failures and a new ignore). Any `Run` field can be overridden. `test_ref/3` builds a
  `TestRef`.

### 14.2 Store API (E1; frozen for the views)

All functions take the store root, `Juggernaut.Store.root(project_root)`
(`<project>/_build/juggernaut`). Errors are `Juggernaut.Error`s.

`Layout.ensure/1` runs first, once per run (or server), before anything touches the store.
The writers (`Lock.acquire/3`, `History.append/2`, `Runs.write/2`) return an
infrastructure error for a root without the current `LAYOUT` (`Layout.check/1`), since a
later `ensure/1` would move such a store aside with whatever was just written into it.

| Function | Returns |
| --- | --- |
| `Store.root(project_root \\ File.cwd!())` | the store root |
| `Store.write_atomic(path, iodata)` | `:ok \| {:error, posix}`; temp file, then rename |
| `Store.read_json(path)` | `{:ok, term} \| {:error, message}`; string keys |
| `Store.Layout.ensure(root)` | `{:ok, :created \| :current \| :adopted \| {:moved, old_path}} \| {:error, infrastructure}` (a store moved aside in the same second as an earlier one gets `-2`, ...); and one path function per entry of §7 (`run_file/2`, `history_file/1`, `report_file/1`, ...) |
| `Store.Layout.check(root)` | `:ok \| {:error, infrastructure}`; whether `root` has the current `LAYOUT` |
| `Store.Layout.adoptable?(root, stat)`, `moved_index(outcome)` | whether a store without `LAYOUT` is adopted (HOL-320); the coverage index a store moved aside held, or `nil` |
| `Store.Runs.write(root, run)` | `:ok \| {:error, infrastructure}`; `mutants.ndjson`, then `run.json` (the commit marker), each atomic |
| `Store.Runs.list(root)` | run ids, newest first |
| `Store.Runs.resolve(root, ref)` | `{:ok, run_id} \| {:error, usage}`; `ref` is `{:latest, n}`, `{:id, id}` or an id |
| `Store.Runs.load(root, ref)` | `{:ok, Run.t()}` with mutants and results, or `{:error, usage}` (unknown run, other format, missing `mutants.ndjson`, unreadable line named by number) |
| `Store.History.record(run)` | the §7.2 map |
| `Store.History.append(root, run)` | `:ok \| {:error, infrastructure}` |
| `Store.History.read(root)` | `%{records: [map], skipped: [%{line, reason}]}`, records oldest first |
| `Store.Lock.acquire(root, run_id, opts \\ [])` | `{:ok, lock} \| {:error, infrastructure}`; `lock.replaced` is the stale holder or `nil` |
| `Store.Lock.refresh(lock)`, `Store.Lock.release(lock)` | `:ok` |
| `Store.Codec.encode(struct)`, `Store.Codec.decode(kind, map)` | JSON-ready map; `{:ok, struct} \| {:error, message}` |

`Store.Codec` decodes enumerations against their known lists (an unknown value fails the
decode rather than creating an atom). Module and function names become atoms: they come
only from our own run files. Summary count keys written by a newer version stay strings.
The `run_ref` CLI type (`--run`) casts to the `ref` above.

`Juggernaut.Store.Runs.load/1` returns a `Run` from disk; views take `Run` (and a list of
history maps for trends). E1 ships a fixture builder `Juggernaut.Fixtures.run/1` in
`test/support/` so V1-V3 can test without the engine.

## 15. Telemetry events (public API; renames are breaking)

| Event | Measurements | Metadata |
| --- | --- | --- |
| `[:juggernaut, :run, :start \| :stop \| :exception]` (span) | `duration` on stop (native) | `run_id`, `lane`, `scope`; stop adds `verdict`, `exit_code`, `counts` |
| `[:juggernaut, :phase, :start \| :stop \| :exception]` (span) | `duration` | `run_id`, `phase` (`:config`, `:plan`, `:mutate`, `:sync`, `:compile`, `:pool_boot`, `:probe`, `:mutants`, `:boot_lane`, `:cache`, `:report`; the recorded `:prepare` phase has no span) |
| `[:juggernaut, :mutant, :stop]` (execute, from the controller) | `duration` (native), `tests` | `run_id`, `mutant_id`, `operator`, `status`, `kill_kind`, `selection`, `worker`, `reused?` |
| `[:juggernaut, :worker, :up \| :recycle \| :down]` | `duration` (boot) | `run_id`, `worker`, `reason` |
| `[:juggernaut, :cache, :lookup]` | `hits`, `misses`, `recorded_ms` | `run_id` |

Mutant events come from the controller, never the peer (a dying peer emits nothing).

Helpers (`Juggernaut.Telemetry`, E1): `span_run(meta, fun)` (`meta` needs `run_id`,
`lane`, `scope`; `fun` returns `{result, stop_meta}`; stop metadata includes the start
metadata), `span_phase(run_id, phase, fun)` (returns `{result, duration_ms}`, the source of
`Phase.duration_ms`), `mutant_stop(run_id, info)` (`info.duration_ms` is converted to
native `duration`), `worker(event, run_id, worker, reason, duration_ms)`,
`cache_lookup(run_id, counts)`, `events/0`, and `attach_forwarder(handler_id, pid)`,
which sends `{:juggernaut_telemetry, event, measurements, metadata}` to `pid`.

## 16. Test strategy

- Unit tests per module, `async: true` where pure. Effects (git, filesystem, `:peer`,
  clock) sit behind small behaviours or function arguments so decisions are tested
  without them, as notbot's gates do.
- Property tests are written with plain ExUnit generators over seeds (no new dependency):
  id stability under unrelated edits, cache invalidation rules, ignore precedence.
- Golden tests: operator inventories per family against Mutare-derived fixtures; status
  and kill-kind mapping table; MTE export keys/enums against a copy of the schema in
  `test/fixtures/mte/schema.json`; agent JSON key order.
- Fixture projects under `test/fixtures/`, each a Mix project depending on Juggernaut by
  `path: "../../.."`, with its own `_build`/`deps` (git-ignored, excluded from
  `.formatter.exs`):
  - `plain_lib`: pure modules with a known mutant inventory, one deliberately weak test
    (known survivors), ignore comments of every form, a raw call, a core module.
  - `genserver_app`: a supervised singleton GenServer (call, cast, `send_after` timer),
    a Registry/PubSub-style broadcast, a value read at boot and cached in
    `persistent_term`, `setup_all` and `on_exit` coverage, a module that writes files
    under cwd, a test that leaks a named process. Built in E5: the singleton (call, delayed
    cast, timer), the boot-cached value, `setup_all` and `on_exit` coverage, a function
    no test reaches, and a `Registry` broadcast (`Listener`, E5 review fix). Not built
    yet: the cwd writer; the leaked
    named process lives in `pool_extras` (E4).
  - `ecto_app`: Ecto SQL + Postgrex on `nbdev-db`, database
    `jg_fixture_ecto_test${MIX_TEST_PARTITION}`, `Sandbox` manual mode, async DataCase,
    `Ecto.Query.from` routed raw, a schema, a migration, a test that leaves a sandbox
    owner alive, the `^(case ...)` pin form (not yet). Built in E4: its deps (ecto_sql,
    postgrex, pinned as in notbot) follow the same age rule and have a note in
    `docs/dependencies/fixtures.md`; they are fetched once, offline from the Hex cache,
    into `_build/test/fixture_deps/ecto_app`. Tagged `:db`; `test_helper.exs` excludes
    `:db` unless `DB_HOST` is set.
  - `pool_extras` (E4): files laid over a copy of `plain_lib` for the pool tests: tests
    that change shared state, leak a named process, or fail, halt, hang or flake as the
    worker's `JG_POOL_MODE` says, and a setup task that always fails.
- Test categories (B1). Every test module is a unit module (`use Juggernaut.UnitCase`)
  or an integration module (`use Juggernaut.IntegrationCase`, which tags it `:fixture`):
  - a unit test runs in the test VM only: no fixture project, no pool of peers, no `mix`
    in another OS process, no database;
  - an integration test builds or runs a fixture project, a pool of peers or a sandbox
    compile, and an `:e2e` one (also tagged) runs `mix juggernaut` or its server end to
    end, through `Juggernaut.CLI.run/3` in the test VM as `mix` would, and asserts on
    agent JSON, history and exit codes (`test/acceptance/`, `server_test`, the
    `mix/tasks/*_run_test`s).
  - Lanes: `mix test.unit` (`--exclude fixture`), `mix test.integration`
    (`--only fixture`) and `mix test.all` (everything). `mix precommit` runs the unit lane
    without coverage; `mix gates`, before a merge, runs the whole suite with coverage and
    the CRAP gate on it (from the unit lane alone, code only the `:fixture` tests run
    reads as uncovered and scores as untested: 26 functions above 12 when it was tried).
  - Partitions (F). The integration modules run one at a time in a VM, so
    `mix test.integration` and the gates' suite run through `mix gates.test`: the unit
    lane in one `mix test` process and the integration modules spread over four more,
    longest first onto the least loaded by a weight table in the task (seconds per module,
    refreshed from the module times each partition records with
    `Juggernaut.Gates.ModuleTimes`, which unlike `--slowest-modules` count `setup_all`).
    The `:db` modules share one partition, so they never compete for nbdev-db's
    connections (a loaded host once ran it out: `too_many_connections`). The split
    depends only on the files and weights, so a module finds the copies it kept. Each
    process has its own `MIX_TEST_PARTITION` (`<base>_u`, `<base>_p<k>`), and every
    fixture path a module writes under the build path is per partition
    (`FixtureProject.path/1`). With `--cover` the exports are merged into
    `cover/default.coverdata` for the CRAP gate.
  - Fixture copies keep their sandbox (F): `FixtureProject.copy!/3` empties the copy but
    for its sandbox mirror, dependency mirror, manifest and store `LAYOUT`, so a run on a
    fresh copy compiles only what changed rather than every dependency again, as a
    user's second run does. Runs, history, caches and the lock start empty.
  - Whole runs counted once (F): `Acceptance.scenario/3` takes `second: false`. The
    `genserver_app` acceptance runs the counter only and no second run; the comparison
    and the second run are covered by the `plain_lib` acceptance, and the greeter (its
    mutants all run in the boot lane) by the boot-lane run test, which pins the outcomes
    the acceptance pinned.
  - The tag registry (`Juggernaut.TestTags`) lists every tag a test may carry. Each
    template checks its module as it compiles: a tag outside the registry, ExUnit's
    `:tmp_dir` or an integration tag (`:fixture`, `:e2e`, `:db`) on a unit module stops
    the compile, so the run fails. `test_helper.exs` checks the CLI filters the same way.
  - The fixture helpers (`FixtureProject.copy!/3`, `SchemataHelpers.copy_fixture/2`,
    `PoolHelpers.cover_root!/1`) refuse a unit test at run time with
    `Juggernaut.MisclassifiedError` (`Juggernaut.TestCategory`, which a process a test
    starts finds through `$callers`). `test/juggernaut/test_tags_test.exs` puts tests in
    the wrong category on purpose and asserts that they fail.
- Test files stay off the checkout (A2). From a Windows host `bin/dev`'s bind mount of
  the checkout is 9p, so every file operation there crosses to the host, and a directory
  under it is inside this repository, so `git` there reads this repository. A test tagged
  `:tmp` gets a fresh directory under the container's `System.tmp_dir!/0` as `tmp_dir`
  (`TestPaths.tmp_context/1`, per partition, module and test); fixture copies live under
  the build path, a volume; and `test_helper.exs` sets `GIT_CEILING_DIRECTORIES` to the
  checkout, so `git` in a directory below it that is not a repository of its own fails
  rather than reading this one.
- Every test asserts behaviour; no assertion-free tests. `start_supervised!/1` for
  processes; no `Process.sleep/1` (monitor or `:sys.get_state/1`). A test module
  that starts a `Juggernaut.Server` uses `setup {Juggernaut.TestProcesses, :reap_on_exit}`,
  which kills what a test left without the help of the code under test: under a mutant
  that breaks the server's stop, each leftover cost a worker's restart (HOL-607).
- Quality bar per commit: `mix precommit` (format, compile `--warnings-as-errors`, credo
  `--strict`, the unit lane); before a merge, `mix gates` (the same with the whole suite
  under coverage, then CRAP ≤ 12, ideal 4). The compile also passes with
  Igniter removed, and the installer then exits 2: `bin/dev bin/check-without-igniter`
  (release check).
- Mutation of Juggernaut itself: core modules (`Config.Schema`, `MutantId`, `Ignore`,
  `Verdict`, `Runner.Classify`, `Cache`, `Cache.Weakening`, `Plan.Hunks`) held to 100%,
  others 80%, first under Mutare, later under Juggernaut. One mutation job at a time
  across notbot and Juggernaut (shared `nbdev-db`).
  Self-run setup (`.juggernaut.exs`): workers get `JUGGERNAUT_SELF_RUN`, and the test
  helper then leaves out `:fixture` tests (they build fixture projects and pools of their
  own under shared build paths), `:source_corpus` tests (they read `lib/`, which in the
  sandbox holds metamutants, §10.3), the `:compile_corpus` test (it compiles hundreds of
  mutants, seconds for each mutant it would run for), `:child_vm` tests (they start a VM each
  and end it with a signal) and `:harness` tests (the `Peer.*` and
  schemata tests that set the switch, recorder and environment the worker runs on: a self-run probe
  failed on `recorder_test`'s "nothing is recorded" because the probe job itself was
  recording, and `schemata_test` sets and erases the switch, which turns the job's own
  mutant off, or another on, under the tests that follow it). Workers share the sandbox directory, so, as
  notbot does for Mutare, tests keep their files apart per partition: `@tag :tmp` and
  `TestPaths.unique_tmp/1` both put the partition in the path (ExUnit's `@tag :tmp_dir`
  is one path for every worker, emptied when the test starts; the first self-run had 20
  harness errors from two workers sharing `plan_test`'s git repo).
  `exclude` holds `lib/juggernaut/peer/**` (0.5.0, HOL-143): a worker loads `Peer.*` from
  Juggernaut's own beams before the project (`Peer.Boot.park/1`) and `Peer.Reload` reloads only
  what it loaded from the sandbox, so their metamutants never run in a job (a run on two of
  them left 267 of 271 mutants without coverage); before, only a comment said so.
  `Juggernaut.SelfRunConfigTest` keeps every worker-side module excluded.

## 17. Slice plan

Each slice is one or more commits (Conventional Commits, CHANGELOG `[Unreleased]` for
user-facing changes). A slice is done when its acceptance tests pass in `mix precommit`.

| Slice | Builds | Acceptance tests |
| --- | --- | --- |
| **E1** config, CLI skeleton, store, telemetry, exit codes, installer | §3 task modules with parsing and `--help`; §4 schema; §7 layout, lock, history; §14.1 structs; §15 events; `mix juggernaut.install` | Each config error class gives exit 2 with the documented message (non-keyword, duplicate, unknown keys together, nested path); defaults fill nested groups; fingerprint changes with config and `mix.lock` only; unknown flag exit 2 for every task; lock held → exit 3, stale lock replaced; history append and versioned read skip; struct round trip through store; telemetry span emits start/stop with metadata; installer creates config, is idempotent (`apply_igniter!` twice, no diff), `--agents` section replaced in place, `--from-mutare` converts notbot's three routes, ecto detection; build without Igniter compiles and the fallback exits 2. |
| **E2** mutator, operators, ids, ignores, routing, planner, `--dry-run` | §6, §8, plan step | Per-family golden inventories (all 47) incl. pattern/guard positions; ids unchanged by edits outside the clause, changed by an edit in it; collision widening; every ignore form, precedence and error/warning (strict → exit 2); raw and skip calls (notbot's three Ecto routes); hunks → clauses (`--since`), changed files (`--changed`), untracked files; no git → exit 2; `--dry-run` on `plain_lib` prints the exact expected inventory; the three Sourceror range defects corrected. |
| **E3** sandbox, schemata, compile, switch, poison | §10.2-§10.4 | Sync copies only changed content, deletes removed files, leaves the tree untouched (HEAD clean before/after; a mutant writing under cwd stays in the sandbox); switch 0 passes the fixture suites; each switch value turns exactly its mutant on (direct module calls in a VM); lifted pattern/guard/clause mutants; exports unchanged; a second compile after one-function edit recompiles only it and its compile-time dependents; an injected poison mutant is isolated in ≤ 5 rounds; binding-drop and `^(case ...)` fixtures compile; formatter-workaround regressions. |
| **E4** pool, ExUnit re-entry, partitions, restore, health, baseline | §10.5 workers and job protocol | Peers boot with per-worker env (partition asserted); 2 workers × 500 alternating fail/pass jobs on `plain_lib`, including after `max_failures`, give identical outcomes to a cold run; `only_test_ids` list (not MapSet) is rejected as harness error; selected-count mismatch → harness error; app env, OS env and app-owned `persistent_term` restored (telemetry key untouched); leaked named process triggers a recycle; `ecto_app` creates and migrates once per worker and runs repeated jobs with no leftover sandbox owner; DB down at boot → exit 3 after 4 retries; flaky baseline → exit 3; recycle false-positive rate on pristine suites recorded. |
| **E5** probe, label attribution, fallbacks, boot lane | §10.5 probe and selection, §10.8 boot lane | `genserver_app`: a call into the singleton selects the calling test only; cast, timer and broadcast hits fall back to file or suite per the rule; `setup_all`/`on_exit` → whole file; boot-cached value → boot set, mutant killed with kind `boot`; probe twice gives identical site→test maps; index refresh re-probes only affected tests; no-hit sites are `no_coverage` with no job. |
| **E6** runner, ordering, statuses, kill kinds, control, timeouts, fail-fast, budget, check | §10.6-§10.8, §3 `check` | Kill-kind table (assertion, exception, throw, timeout, linked exit, `System.halt` crash); previous killer runs first; LPT order; per-test and job deadlines produce `timeout` and recycle; control failure recovers on a fresh worker, double failure → harness_error and exit 3; core survivor reconfirmed; `--fail-fast`, `--max-mutants`, `--budget` → `pending` and exit 1 with "N not run"; `check ID` on a killed and a surviving mutant; gate rules incl. `no_coverage: :fail`, `timeouts: :survived`, `per: :run`; exit precedence. |
| **E7** cache, triage, weakening | §7.3, §7.4 | Property tests of plan S7: edit outside a function keeps entries; edit in a footprint function invalidates that kill only; killer test change invalidates; weakening patch, `priv/`, config, `mix.lock` or fingerprint invalidates all; deleted test removes its kills; inner lane never writes; dirty tree never writes; triage entry lapses on function change; unacked core claim does not change status and is surfaced; reuse counts and recorded time reported. |
| **V1** human live view, agent JSON, NDJSON, markdown, github, MTE | §5 | Agent JSON key order and paging (`more`/`next`, never a silent cap); invalid UTF-8 replaced; NDJSON one compact object per line, `v`/`event`/`run_id`/`t_ms` on every line; github annotation lines; MTE export passes the schema checks; non-TTY output has no control sequences. All against `Juggernaut.Fixtures.run/1`. |
| **V2** explain, survivors, history, profile, compare (+ Mutare import) | §3 analysis tasks | Explain shows killing test file:line or nearest miss; survivors grouping and paging; history from a fixture `runs.ndjson` incl. an unknown-version line skipped; profile percentiles by selection; compare pairs by key and flags the blocking class; `--mutare` on a copy of notbot's `cover/mutation.json` pairs by location, family and replacement, shows both score formulas, refuses `Pending`. |
| **V3** HTML dashboard | §11 | One file, no `http(s)://` references in output (asserted), embedded JSON parses, five pages present by id (six first written; see §11), the script draws them in headless chromium (`:chromium` tests), works with one run and with 50; screenshot at 360 px and 1280 px in light and dark (chromium in the image) attached to the slice. |
| **S1** server and watch | §12 | One pool only (a second server exits 2); an attached run equals a standalone run on `plain_lib`; token required; `refuse_env` re-checked per request; FIFO queue; idle timeout releases the pool; a `config/` edit gets a fresh pool; watch runs the inner lane on a saved change. |
| **I1** integration: views on engine runs, server, acceptance | §3, §5, §12 | Every task and flag wired (no "not yet available"); `test/acceptance/` on `plain_lib`, `genserver_app` and `ecto_app` (nbdev-db) pins known outcomes by id ([M] two consecutive runs gave the same pins, 286.2 and 288.4 s for the three), exit codes, history records, explain, survivors, history, profile, the report and compare; `test/juggernaut/server_test.exs` covers the S1 row. |
| **N1** notbot parity (verification, no notbot commits) | run in notbot's `bin/dev` with Juggernaut as a path dependency in a scratch copy | `--dry-run --full` inventory per family against Mutare on notbot's 10 core files (differences explained); all 35 ignores resolve; a gate run on the core at a recorded commit: no "Mutare killed, Juggernaut survived" on core; `compare --mutare` against a same-commit Mutare report; phase clocks recorded in history. One mutation job at a time. |

E3 notes (slice status and measurements; [M] measured in `juggernaut-dev`, one run each):

- Done, each with a test: sync writes only changed content, deletes removed inputs and
  never writes the project tree (snapshot before and after); switch 0 passes the
  `plain_lib` suite (`mix test` in the sandbox, real Mix compile); every switch value of
  the 69 switched `plain_lib` mutants gives exactly the outcomes of that mutant applied
  alone (compiled in the VM, 18 calls per switch); exports unchanged; lifted pattern,
  guard, clause and pipe-stage mutants; default arguments; a second build writes and
  compiles nothing, and a one-file edit writes and compiles only that file (`Compiling 1
  file`); an injected poisoned mutant (inline and lifted) is isolated, the rest compile.
- E3 review fixes, each with a test: a lifted function at switch 0 runs under its own
  name (`__ENV__.function`, `FunctionClauseError`); a lifted copy reads a module
  attribute as its clause does; a lifted body with `rescue`/`else` runs the copy outside
  the original's `try`; a sandbox file changed under an unchanged input is restored; a
  sandbox file with no input is deleted with or without the manifest; links to files
  are mirrored, links to directories are not; dependencies are mirrored and the
  project's `deps/` is only read; a project that aliases `compile` compiles and returns
  its diagnostics (the compile runs `Mix.Tasks.Compile.run/1`, not the alias); a changed
  macro recompiles its compile-time dependents (`Compiling 2 files`); unknown options of
  `Schemata.build/3`, `Sandbox.sync/2` and `Compile.run/2` raise.
- notbot after the E3 review fixes [M] (notbot and its deps volume mounted read-only, a
  write into `/notbot/deps` refused first): `Schemata.build` succeeded with 30,916 live
  mutants, 30,883 switched and 33 compile errors (the same counts as before the fixes);
  51 dependencies mirrored into `notbot_sandbox_deps`; 22 Mix compiles (21 failing
  rounds of 0.7 to 4.6 s, last 10.1 s); build 263.2 s on the run that first mirrored and
  compiled the dependencies (a cold-deps figure, not comparable with the warm 43.0 s
  above). Not measured: a warm rebuild after the fixes, and why the rounds went from 9
  or 10 to 22.
- E3 follow-up (binding drop and `^(case ...)` on `ecto_app`, with the test that found
  the defect): `EctoApp.Items.stocked/1` has three binding lists (`[i]`) in mutated
  `where/3`, `order_by/3` and `select/3` calls and a value pinned with `^(case ...)`.
  Before bisection, all 35 live mutants of `items.ex` became `compile_error`
  ("poison isolation stopped after 5 rounds": six failing compiles, one raised Ecto
  error each). With bisection [M]: 32 switched, the three binding drops
  `compile_error` ("unbound variable `i` in query"), 21 Mix compiles (6 failing traced
  rounds, then 15 bisection compiles, 0.95 to 1.23 s each, one run); the fixture's 6
  tests pass with every mutant off, and two pinned mutants (`n + 1` to `n - 1`, `:any`
  to `:juggernaut`) each fail the `stocked` test on a worker. Not re-measured:
  notbot's build with bisection (its 33 compile errors may now be fewer; one mutation
  job at a time on nbdev-db).
- E3 follow-up: every mutant off passes the `genserver_app` and `kill_kinds` suites
  too (`mix test` in their sandboxes; `plain_lib` and `ecto_app` above), and a job on a
  worker that writes a relative path writes into the sandbox, never the project
  (`pool_extras` `PoolWriteTest`; the sync side, restoring and deleting what was
  written, was already tested). The writer is a test, not a mutant: a mutant's code
  runs in the same job process with the same working directory.
- Not done in E3: `schemata/<Module>.etf` (S1); mutants in macro bodies (compile
  errors).
- Juggernaut's own `lib` (113 files, `lib/juggernaut/peer` excluded) [M]: 12,226 live
  mutants, 12,208 switched, 18 compile errors (7 in macro bodies, 11 that do not compile
  on their own); build 16.1 s including 10 Mix compiles (about 0.43 s per failing round,
  2.0 s for the last); rendering every unit 1.7 s; a sync with no change about 120 ms.
  Juggernaut's suite in that sandbox, every mutant off: 416 of 418 pass; the 2 failures
  are corpus tests whose corpus is the sandbox's own (metamutant) `lib`.
- notbot (298 files of `lib`, `credo`, `gates`, notbot mounted read-only) [M]: 30,916
  live mutants, 30,883 switched (99.89%), 33 compile errors (3 in macro bodies, 30 that
  do not compile on their own); 9 or 10 Mix compiles; build 43.0 s with a warm sandbox
  (102.3 s on the run that first mirrored the git-listed files). notbot's suite in that
  sandbox, every mutant off, on its own test partition: 1,857 of 1,943 tests and 27 of 27
  properties pass; the 86 failures are all in 7 files that drive external processes
  (Claude bridge, launcher, account checks), and the same 7 files fail the same count
  (86 of 120) on a plain sandbox in the same container. E3 review: both sandboxes were
  built by a sync that dropped permission bits (since fixed), and those files run
  mirrored executables, so the failures are not shown to be environmental; to be
  measured again with the fixed sync.
- Mutants that never compile on their own, found by these builds, are mutator (E2)
  gaps to fix there: `conditional` turning `&(not f(&1))` into `&(true)`;
  `relational`/`conditional` on a `rescue` spec (`e not in [A]`, `true`); `map`/`tuple`
  dropping a binding a guard or later code uses; `atom` on a `for` option key
  (`uniq:` → `juggernaut:`); `operand_swap` on a `<>` pattern; `list` on an Ecto
  binding list.

E4 notes (slice status and measurements; [M] measured in `juggernaut-dev` on a 20-scheduler
host, one run each):

- Done, each with a test: workers boot with their own env (`MIX_TEST_PARTITION` rendered
  per worker and reported back by the boot; the partition check refuses a worker that
  did not see its env, or two workers on one database); the boot's compile is a no-op
  (beam mtimes unchanged); 2 workers × 500 alternating jobs on `plain_lib` (a killing
  switch with `max_failures: 1`, then switch 0) give, on every switch-0 job, the per-test
  states of the first switch-0 job on a fresh worker, and on every killing job exactly
  one failure; no drift, no recycle; atoms constant and memory within 20 MB after the
  first 20 jobs; `only_test_ids` as a list and unknown tests are harness errors; the
  selected-count check (unit); app env (the project's and another app's), OS env and an
  owned `persistent_term` key are put back and a library's key is left alone; a leaked
  named process recycles the worker; a peer that halts (`:down`) or hangs past its
  deadline (`:timeout`) is recycled and the next job runs; a failing and a flaky
  baseline are exit 3; a setup step that keeps failing runs 5 times (1 + 4 retries)
  and fails the boot (exit 3); a failing canary recycles, a passing one does not; with
  one test, every worker still runs a shard.
- `ecto_app` (Ecto SQL 3.14.0, Postgrex 0.22.4 on nbdev-db, tagged `:db`): each worker
  creates and migrates its own database once
  (`jg_fixture_ecto_test${MIX_TEST_PARTITION}_jg<i>`); a baseline and 2 × 100
  alternating jobs over async and shared-mode DataCase tests leave no drift and no
  recycle; a sandbox owner left alive is drift and recycles; an unreachable database
  (`DB_PORT=1`) fails the boot at `setup` after its retries (exit 3).
- Measured [M] (a script outside the suite, 2 workers, 500 jobs on worker 1, one run):
  `plain_lib` pool boot 1,179 ms wall for both workers booting at once (stages per worker in an
  earlier run: project 1,129-1,130 ms, which is Mix start, project load, config and
  `app.config`, not split; setup 0-1 ms; tests 16-17 ms; ready 7 ms); a job of 5
  trivial tests 2,110 µs mean in the peer (p50 2,099, p95 2,367), 2,350 µs per call
  from the controller; peer memory 66 MB. `ecto_app`: pool boot 1,227 ms (setup 68-69
  ms for `ecto.create` and `ecto.migrate` on an existing database; project 1,031-1,036
  ms; tests 24-26 ms); a job of 4 DB tests 4,615 µs mean (p50 4,642, p95 5,167); memory 69 MB. ExUnit's own overhead is about
  97 µs per run (deps:exunit), so most of a trivial job is the restore and the health
  check; not split further.
- Recycle false positives on pristine jobs [M]: 0 in 1,000 `plain_lib` jobs and 0 in
  200 `ecto_app` jobs (the soak tests above), plus 0 in 500 jobs of each in the
  measurement run.
- Not done in E4: the coverage probe and recorder (E5); canary scheduling from the
  baseline (the runner sets it, E6); the boot lane's fresh worker per mutant (E6; a
  worker can boot with a switch set); hot loading (S1); a notbot boot in the pool
  (not run: notbot needs its `worker_setup` listed and its sandbox built, and a notbot
  peer opens database connections on the shared nbdev-db; to measure in N1, one
  mutation job at a time); `max_connections` on nbdev-db not read, so no budget is set
  by default; the `^(case ...)` pin form in `ecto_app` (E3 gap, since covered: E3
  follow-up).

E5 notes (slice status and measurements; [M] measured in `juggernaut-dev` on a 20-scheduler
host, one run each):

- Done, each with a test. Recorder (unit, in the test VM): a test's own hits and a
  `Task` it starts → the test; a process the job's root started, and its children →
  the job; a GenServer serving a test's call → the caller, but a `Task` it starts, or a
  helper it spawned earlier, → unattributed, never the server's last caller (review
  fix); a singleton's cast and message → unattributed with the kind; a call from a process whose
  spawner has exited → unattributed `:call`; a server without the debug function →
  unattributed `:process`; a process whose labelled owner died is resolved again; only an
  ExUnit test module's label names a test (an Ecto sandbox owner's does not); `watch/1`
  installs only on idle GenServers (not a `Task`) and `finish_job/0` removes it; boot
  hits; no table, no raise. Selection, index (`stale/2` for every rule, update, record,
  labels, read/write round trip, unreadable and other-format files, write failure,
  hashes) and probe planning and job results (unit).
- `genserver_app` fixture (new: a singleton `Counter` reached by calls, a delayed cast
  and a timer; a `Listener` subscribed on a duplicate-key `Registry`; a `Greeter` that
  builds its greeting at boot into `persistent_term`; `Format` reached from a test,
  from `setup_all` only, from `on_exit` only, and from nothing), pool of 2: a call into
  the singleton selects the calling test only; the delayed cast, the timer and the
  broadcast (`Registry.dispatch/3`) select the suite with their reason; `setup_all` and
  `on_exit` code select the whole file; a test's own hit selects that test; the
  greeting's code is in the boot set; an unreached function has no coverage; two probes
  give the same hits; with the index, an unchanged project probes nothing and the same
  selections come back, and a changed test file probes only that file; the boot lane
  kills `{:ok, nil}` → `{:error, nil}` in `Greeter.init/1` with kind `boot` (the app
  does not start) and runs the suite with `"hello, "` → `""`, which the greeting test
  kills.
- Measured [M] (`genserver_app` before the `Listener` was added, 140 mutants on 70
  sites, 16 in the boot set, 2 workers):
  the first `Coverage.run` (probe of 3 files, index built, 140 selections) 24.8 ms;
  probe jobs 17.7 ms (`counter_test.exs`, 3 tests, 2 of them waiting on a timer), 7.2 ms
  (`format_test.exs`, 2 tests) and 2.6 ms (`greeter_test.exs`, 1 test); a second run
  with the index and nothing changed 0.3 ms. Not measured: the probe's cost on notbot
  (needs the N1 notbot pool; one mutation job at a time on nbdev-db), the fallback
  counts against Mutare's (plan S5 checkpoint), the hit cost of a label walk in a hot
  loop.
- Not done in E5: a Phoenix.PubSub broadcast (the `Registry` one is tested; PubSub
  dispatches through a `Registry` the same way); the runner's use of the probe and boot lane (scheduling, kill kinds,
  `Result.selection`, the `--lane` rules, history `selection` counts: E6); folding the
  baseline into the probe (E6); writing the index from a run (E6 runner; the index
  functions exist); nearest miss from hit counts (per test, from the
  recorder; the per-site counter was never armed and is gone, HOL-600; V2); index refresh from a real file edit end to end (tested with an edited
  hash); test-file hashes of a project with several `test_paths` other than `test`
  (supported, untested); a GenServer started during a probe job is unattributed until
  the next job (above).

E6 notes (slice status and measurements; [M] measured in `juggernaut-dev` on a 20-scheduler
host, one run each; captures in `docs/captures/e6-*.txt`):

- Done, each with a test: the status table (golden, `test/golden/status_table.md`); every
  kill kind produced by a real worker (`kill_kinds` fixture: assertion, exception, throw,
  test timeout, linked exit, `System.halt`, a passed job deadline), each kill controlled
  with the mutant off; ordering (previous killer first, then the cheapest), strikes, LPT
  queue, calibrated timeouts (unit); dispatch with control passed, control failed then
  recovered on a fresh worker, control failed twice → `harness_error`, harness errors
  retried twice, a worker that cannot boot again, a crashed job process, `--max-mutants`,
  `--budget`, `--fail-fast` (scripted workers); the gate rules incl. `no_coverage: :fail`,
  `timeouts: :survived`, `per: :run`, exit precedence (unit); `mix juggernaut` end to end
  on `plain_lib` (counts, failures, controls, history, paging, progress, `--max-mutants`,
  `--budget 0`, `--fail-fast`, inner lane advisory) and on `genserver_app`'s greeter (boot
  kill, boot-lane suite kill); `mix juggernaut.check` on a killed (exit 0) and a surviving
  (exit 1) mutant and an unknown id (exit 2).
- `plain_lib --full`, default workers (8) [M]: 72 mutants, killed 27, survived 9,
  no_coverage 33, ignored 3. Cold checkout: compile 3,721 ms, pool_boot 4,798 ms, probe
  27 ms, mutants 3,104 ms, wall 11,702 ms. Warm (nothing changed): compile 966 ms,
  pool_boot 4,611 ms, mutants 3,213 ms, wall 8,875 ms. With 2 workers pool_boot was
  2,933-3,587 ms in earlier runs; two earlier 8-worker runs took 12,399 and 12,652 ms, but
  other container work may have overlapped them, so they are not compared. A `check` of
  two mutants: compile 1,003 ms, pool_boot 1,420 ms, jobs 5 ms.
- `genserver_app --full --workers 2` [M]: 189 mutants, killed 159 (assertion 42,
  exception 72, timeout 13, boot 32), survived 24, no_coverage 6; wall 113,647 ms cold
  and 110,106 ms warm, of which mutants 51,612 / 49,513 ms and boot_lane 56,789 / 58,020
  ms. Recorded job time by selection (cold run): boot 57 mutants 58,000 ms (each a fresh
  worker boot), tests 81 mutants 68,630 ms, suite 24 mutants 29,192 ms, file 21 mutants
  98 ms. Kills of kind exception took 93,985 ms of job time for 72 mutants; a hypothesis
  [E], not checked: mutants that crash the supervised singletons change the supervision
  tree, which is drift, so the worker is recycled after the job. To be split in `profile`
  (V2) from the recycle reasons the run records.
- Reconfirmation of core survivors costs one worker boot each (5 recycles on `plain_lib`'s
  core); the boot lane costs one worker boot (with its `worker_setup`) per boot-set
  mutant, run one at a time.
- Not done in E6: the result cache and triage (E7: `--no-cache` is accepted and does
  nothing); the V1 views (`View.Brief` is interim; `--format json|markdown|github` and
  `--stream` are exit 2); the server and `--watch` (S1; `check` boots its own pool);
  `mutation.json` and `events.ndjson` are not written; telemetry `worker` events
  are not emitted by runs (`cache` lookups are, since E7); canary jobs are not scheduled from the
  baseline (`Worker.set_canary/2` is never called by a run); a control failure on a
  real peer is covered only by scripted-worker tests; `ecto_app` is not run end to end
  through `mix juggernaut` (its pool and probe are tested in E4/E5); no run on notbot
  (N1; one mutation job at a time on nbdev-db); the `--since` and `--changed` scopes are
  exercised by the plan tests, not by an end-to-end run; an infrastructure error mid-run
  records nothing in the history.

E7 notes (slice status and measurements; [M] measured in `juggernaut-dev` on a 20-scheduler
host, one run each; capture in `docs/captures/e7-cache-plain_lib.txt`):

- Done, each with a test: function hashes (comments and layout keep them, an edit in the
  function or its module context changes them); the cache's record and lookup rules and
  seeded property tests of plan S7 (`test/juggernaut/cache_property_test.exs`, 40 seeds of
  one to three edits each: an edit outside any function keeps every entry, an edit in a
  footprint function brings down that kill only, in the survivor's function the survivor
  only, in a module attribute both; a killing test file changed or deleted brings down
  the kill; a covering test file changed, the survivor; `priv/`, `config/`, `mix.lock`,
  the test helper, the config fingerprint or a weakening finding bring down all);
  weakening findings over real git diffs; the worker-side call counting (private
  functions, other processes, reset per job, incomplete on reload); the runner joining a
  job's footprints and never measuring controls; the clean-HEAD rule (dirty, untracked
  project, no commit, tree changed during the run: nothing written); the inner lane
  reading only, release and `--no-cache` not reading; triage file, claims, lapse, unacked
  core claims (no status change, surfaced), acked claims, agent acks refused; and end to
  end on `plain_lib` in a git repository (`test/mix/tasks/juggernaut_cache_run_test.exs`):
  the second `--full` gate run reused all 36 recorded results (27 kills, 9 survivors), an
  uncommitted edit of `sign/1` reused exactly the core results whose footprint misses
  `sign/1` (10 of 25), an added `@tag :skip` reused nothing and was surfaced, a triage
  claim made its survivor `equivalent`.
- `plain_lib --full --workers 2` [M]: cold run (writing the cache, footprints measured)
  wall 9,532 ms (compile 3,775, pool_boot 1,509, mutants 4,168); the next run reused 36
  results, wall 2,563 ms (compile 1,063, pool_boot 1,482, mutants 0). The reused results'
  recorded job time is 218 ms: that, not the wall difference, is the time reuse is
  reported to save. The rest of the drop is the warm sandbox compile and the controls and
  core reconfirmations that reused results do not repeat, which no recorded duration
  covers (a hypothesis [E] from the phase clocks, not separated).
- Call counting [M, deps:trace-call-count]: about 0.9 ms per module to arm, once per
  worker; 1.8 ms to reset per job; 1.4 ms to read 9,919 functions; counted code about 20%
  slower on a string workload. Not measured: the arm and read cost on notbot's ~300
  modules, the slowdown of notbot's suite while counting.
- Not done in E7: the cache is looked up after the probe, so a fully reused run still
  boots the pool (pool_boot ~1.5 s here) and compiles; skipping the pool when every
  result is reusable needs the coverage index to decide survivors before boot (a later
  optimisation); entries of mutants that no longer exist are never pruned; boot-lane
  results are not cached; footprints miss code outside `paths` (compile-time inputs
  are keyed since 0.6.0, HOL-183); `juggernaut.triage` does not check that the named mutant's key still
  exists in the source (a claim on a mutant whose code moved lapses at the next run);
  no run on notbot (N1).

Order: E1 first; V1-V3 in parallel on a separate worktree once E1's structs land; E2-E7
in order; S1 after E6; N1 last.

## 18. Rules for builders

- Follow this file; change it in the same commit when a decision changes, with the reason.
- Read the relevant `docs/dependencies/` note before using a dependency or OTP feature; add
  findings there.
- No new dependency without a note and the two-week age rule.
- Code adapted from Mutare 0.5.1 (MIT) keeps its copyright notice in `NOTICE` (created
  with the first adaptation) and names the source file in a comment.
- Never estimate in time; report measured numbers, mark estimates [E].
- Never touch the user's working tree from the engine; never print env values.
