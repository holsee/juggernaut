---
description: Mutation testing with Juggernaut in this Elixir project. Use after changing code under the mutated paths, before handing work over, merging or tagging a release, when a mutation run fails, exits 3 or is slow, or when asked about survivors or test strength. Picks the cheapest run that still proves the tests, sizes it before it starts, reads the result and exit code, and kills survivors with tests.
license: MIT
name: juggernaut
---
<!-- From Juggernaut (skills/juggernaut/SKILL.md). `mix juggernaut.install --agents` or `gh skill update juggernaut` replaces local edits. -->

# Mutation testing with Juggernaut

Mutation testing proves the tests are good. Juggernaut makes small changes (mutants) to
the code and checks that a test fails. A survivor is behaviour no test pins down. Mutate
the decision core (`core` in `.juggernaut.exs`) and what changed; never mutate untouched
code again, and never weaken a gate to go green.

Run every command with `JUGGERNAUT_FORMAT=agent` and `JUGGERNAUT_ACTOR=agent:<your name>`.
When the project wraps Juggernaut in its own gate (such as `mix gates.mutation`), its
`AGENTS.md` names the command whose verdict counts: use it for handovers and releases,
and plain `mix juggernaut` in the edit loop.

## Choose the run

| When | Command | What it proves |
| --- | --- | --- |
| after each edit | `mix juggernaut --lane inner` (`--since HEAD`: uncommitted work only) | advisory, not a verdict: the changed clauses, one mutant per line outside core, stops at the first failure, no kill controlled but one that rests only on a timeout |
| before handing over or merging | `mix juggernaut` | the gate: every mutant of each file changed against `base`, and of the functions the changed test files were ever seen to cover, so running it again leaves none of them out (and the core when test support, the config, `mix.exs`, `mix.lock`, `.juggernaut.exs` or `.gates.exs` changed), kills controlled, core survivors re-run on a fresh worker. A changed test the coverage index does not know (no `--full` run probed its content at the base, or the code it ran moved there since, or the config or version that decides what is mutated changed) is followed by name too (its conventional source file, whole: `test/a_test.exs` gives `lib/a.ex`; or nothing), a guess the run warns of unless the test was added since the base (`test_followed_by_name`, `scope.followed_by_name`); `mix juggernaut --full --max-mutants 1` on the base builds a whole index (it exits 1, incomplete; a `--core` or `--since` run does not); `--require-index` refuses such a test with exit 2 when it existed at the base and its coverage is lost, never a test added since (`--no-require-index` turns the config off) |
| before a tag | `mix juggernaut --lane release --core --since <last tag>` | the decision core plus the clauses changed since the tag: nothing reused, every boot-set mutant on a fresh boot, warm-safe declarations ignored. It misses a weakened test; the wider `JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core` takes the changed files whole and the code changed tests cover, at more mutants |
| only when a person asks | `mix juggernaut --lane release --full` | every file under `paths`: a whole-tree baseline, larger than `plan_limit` in most projects |

Before any verdict run (the gate before handing over or merging, the release lane before a
tag, or `--no-cache`), stop the server with `mix juggernaut.server --stop`, or take the
verdict from CI. Do this every time: a run on a reused server pool says so
(`cache_written.reason` is `a warm run does not write the cache`) only once it has run.

- `--core` adds the decision core (`core` in `.juggernaut.exs`) to any scope: the files
  a core glob names, whole, and the functions of the core modules. An empty `core` is
  exit 2. A `core` pattern that names no file under `paths` stops every run, with or
  without `--core`: exit 2, a `config` error whose `patterns` lists it; fix or remove it
  (`unmatched_core: :warn` lets a run without `--core` go on, with a warning). Without
  `--core`, `--lane release` mutates only the files changed against `base`, never the
  whole tree.
- Add `--fail-on-empty` to a release run that must test something: it fails (exit 1) a
  run that scored no mutant or a core file that scored none (rule `empty`), and a
  `--changed` or `--since` scope that compared HEAD with itself (rule `base`). It is off
  by default in every lane.
- `--since REF --files PATH` mutates only the clauses of those files changed since REF.
  `--files` does not apply `exclude`, so leave excluded files out.
- Hardening one file: `mix juggernaut --lane inner --files lib/x.ex`, then the gate.

## Size it before you run it

`mix juggernaut --dry-run --format agent` with the same scope lists the mutants and
runs nothing. Its `size` gives the mutants that would run, `plan_limit`, whether the
plan is `over` it, and an `estimate` of the wall time (`wall_ms`: `p50`, `min`, `max`)
from the project's run history (`null` before the first recorded run). Read the
estimate as a lower bound: drawn from recent runs of any lane, it leaves out the boot
lane when those runs had none, and a plan with boot-set mutants takes longer.
`counts.files` counts every file planned, one with no mutant included, where a run's
`summary.scope.files` counts only the files with mutants. Every run first
pays 20 s to 2 min (compile, pool boot, coverage probe), except one the cache answers
whole: it boots no pool and takes seconds (a gate run that reuses any result boots one,
runs the baseline a `--no-cache` run would, and measures each cached kill again by its
normal job). Each mutant then costs about 50 ms of job
time when the tests that reach it are known (`selection: tests`), 0.4 to 15 s when a
test file or the whole suite must run (`file`, `suite`), and up to 25 s on a fresh boot
(`boot`), shared across up to 8 workers.
Survivors cost the most: a kill stops at the first failing test, but a survivor runs
every selected test.

- In the edit loop, more than a few hundred mutants means the scope is wrong: narrow it
  with `--since HEAD` or `--files`.
- A plan of more than `plan_limit` mutants (5,000 by default) is refused before
  anything compiles: exit 2, with the count, the largest files (`top_files`) and the
  estimate. Narrow the scope, or ask the person with those numbers. Never pass
  `--size-ok` on your own. A whole tree of 19,901 mutants ran 64 minutes without
  finishing.
- `--budget 10m` and `--max-mutants N` leave the rest `pending`: verdict `incomplete`,
  exit 1, never a pass. Use them to sample, not to finish.
- `mix juggernaut.profile` shows where the last run's time went.

## Keep it fast

- In a long session keep `mix juggernaut --watch` (a run on every save, in the inner lane
  when no lane is given) or `mix juggernaut.server` running; runs attach to its warm pool
  and skip the pool boot. A run on a reused warm pool is for the edit loop, not a verdict:
  its `summary.cache_written` says `a warm run does not write the cache`, in any lane.
  Before any verdict run (the gate, the release lane before a tag, `--no-cache`), stop the
  server (`mix juggernaut.server --stop`), or take the verdict from CI.
- After adding a test, `mix juggernaut.check ID` re-runs that mutant alone: do not run
  the whole file again for each test. Exit 1 is a survivor or a mutant that was not
  decided (`unproven`, `pending`): read its `status` and `reason`. `compile_error` exits
  0 but is not a kill: the mutant does not compile, so no test ran against it.
- One run at a time per checkout (a lock) and per shared database. A second run exits
  3 with `checkout lock held`: wait. `--force-unlock` only when the holder is gone.
- The result cache is written only by a gate run on a clean, committed tree, except one on
  a reused server pool (`a warm run does not write the cache`, which every run on such a
  pool says, in any lane). The inner lane and a gate run on a dirty tree
  read it but never write it; the release lane and `--no-cache` neither read nor write
  it; a fresh clone has none. With the default `cache_inputs: :tracked`, a change to a
  tracked file outside
  the Elixir sources, the tests and the documentation (the Markdown files at the root,
  `docs/`, `.github/`, but those a test or the code names as a string, such as
  `"STANDARDS.md"`) drops
  all of it, a template or data file under `lib/` included; a commit that only touches
  the documentation keeps it. Commit, then run the gate. A change to compile-time code (a
  struct default, a macro, `@attr B.f()`, a `use`, an `@external_resource` file) drops
  the results that rest on it. No key covers a file read while compiling without
  `@external_resource`, or an environment variable that `cache_env` does not name: after
  such a change, stop the server (`mix juggernaut.server --stop`), delete
  `_build/juggernaut/sandbox` and `_build/juggernaut/coverage`, then run the release lane
  (configuration.md, "What the cache does not see"); delete `_build/juggernaut/cache` to
  drop the old results (`--no-cache` does not refresh them).
- A run that reused less than you expected says why: `summary.reused.miss.globals` is
  what dropped the whole cache (such as `data files changed: ...`), `miss.mutants` counts
  the misses by reason (`new`, `code`, `tests`, `coverage`, `weakened`, `boot`), and
  `summary.cache_written` says what the run left for the next one, or why nothing.
- Never raise timeouts, cap schedulers, set `ERL_FLAGS`, or narrow `operators` to make
  a run fast or green.

## Read the result

A run that finished prints the run document (`kind: run`): read `summary.verdict`
(`pass`, `fail`, `incomplete` or `error`) and `summary.exit_code` first. A run that could
not start or stopped prints an error document (`kind: error`) with `exit_code`,
`error.message`, `error.category` and `error.retry` instead. Precedence is 2, 3, 1, 0: a run with a harness error exits 3
(verdict `error`) even when mutants survived, and still lists them.

| Exit | Means | Do |
| --- | --- | --- |
| 0 | passed (the inner lane: an advisory pass only) | still read `new_ignores` (empty says nothing when `new_ignores_since` is `null`: the run had nothing to compare with), `triage_claims`, `integration_only` and `not_scored`, and report them; an `unproven` entry in `not_scored` was never decided, and its `origin` says why. Origin `build`: it never ran, so no test was shown to catch the code it changes; a pass with one in a core file means the project set `unproven: :warn`, and outside the core it fails no rule. Origin `signal` or `timeout`: it ran but was not decided, and the run passed because it would pass with those mutants counted as survived. Each file in `summary.scope.unscored_core` is a core file that scored no mutant, so its code was never tested either, even though the run passed |
| 1 | `fail`: `summary.failures` (rule `core`, `changed`, `no_coverage` or `unproven`: core mutants the build left unproven, never run, so no test was shown to catch the code they change; under `--fail-on-empty` also `empty`, nothing scored or a core file that scored no mutant, and `base`, a changed scope that compared HEAD with itself), or `incomplete` (rule `incomplete`): mutants left `pending`, or a rule that would fail with the mutants left unproven by a signal or a timeout counted as survived | kill the survivors; re-run an incomplete scope whole or narrower |
| 2 | usage or configuration error: nothing was scored | fix the command or `.juggernaut.exs` (flags that cannot combine, a base ref that does not resolve, a `core` pattern that names no file, an ignore warning under `strict_ignores`) |
| 3 | infrastructure or harness error | Exit 3 is never about the tests' strength: read `error.category`, `error.retry` and `error.message` (or `summary.error` and the `harness_error` entries in `not_scored`), act on them below, report it; never change tests or thresholds for it |
| 143, 131 | stopped from outside (SIGTERM, SIGQUIT), never a verdict; stderr says which signal, and for a client of a server whether it still waited for its run to start or the run may still finish there | never read it as a pass or a fail: find out what stopped it (a time limit, a cancelled job, `docker stop`), then run it again |

Stop a run with SIGTERM, never SIGINT: without a terminal, SIGINT ends it with status 0,
which is then not a pass.

Every exit 3 says what kind it is and whether running the same command again, with
nothing changed, can help: `error.category` and `error.retry` in an error document,
`summary.error` (`category`, `retry`, `message`) in the run document of a run that
finished with harness errors, and on stderr a line `category: <category>; a retry can
help` (or `...; a retry will not help until the cause is fixed`). `retry: true`: run it
again once, when the host is quiet. `retry: false`: it fails again until the cause is
fixed, so do not re-run it; act on it below and report it. By `category`:

- `lock`: `checkout lock held by ...`, another run, server or watch. Wait for it, then
  run again. `--force-unlock` only when the holder is gone.
- `probe` (`the coverage probe failed on FILE`) or `baseline` (`tests fail with every
  mutant off`): the suite fails with no mutant. A probe error's `failures` gives the
  failing tests with their messages and what each wrote (`output`), and `hint` where
  they ran; a baseline error names the first in its message. Run
  `mix test FILE` alone; if it fails, the suite is red: fix that first. If it passes
  alone, it is test isolation under Juggernaut: a test that runs `ExUnit.run/0` itself
  (give it its own `ExUnit.configure/1`), loads a file twice with `Code.require_file`,
  makes a named table or process on first use, or runs git (see "Tests that run git").
  A probe `reason` of `timeout` names the test that hung in `running`; it,
  `worker_down` and `worker_error` are retryable, as is a flaky baseline.
- `baseline`, `the baseline drifts on a fresh worker`: a test leaves state behind. "...
  test/x_test.exs (XTest) left it: ..." names the file whose module, run alone with no
  test of it failing that passed in the shard, added a name the shard's drift added
  ("<file>, a test of it failing alone as in the shard": the leak may be on the failing
  path, before its cleanup). It left that name alone, not surely in the shard: compare
  its `started as` with the one in the shard's drift first, and run again after the fix
  to see the drift gone. Otherwise the message lists candidates ("a candidate, run alone
  ...", or "N candidates, each run alone ...: <file>: <drift> -- <file>: <drift>", the
  first 5, then "and N more: <files>"): each left state of the same kind alone, which
  does not prove it left the shard's. Compare each one's drift with the shard's (what it
  started, its `started as`) before you change it. Or it says that no module, run alone
  with no test failing that passed in the shard, did. Make it at test boot, or list a
  supervisor whose state is meant to last in `lasting_supervisors`.
- `database`: the shared database ran out of connections. Wait for other runs, or set
  `connections: [budget: N]`.
- `pool`: with `retry: true` (`a worker did not boot within`, a worker that stopped
  answering), host load: run again once when the host is quiet. With `retry: false`, the
  project did not start in a worker (`worker N failed to boot`, with its `output`) or the
  workers share a database or an environment: fix that.
- `sandbox`, as the run's error: git cannot list the checkout's files (for a worktree,
  its gitdir must be reachable; in a container, run from a clone), or a file operation
  was refused (`<caller> refused to touch <path>: <why>`): report it, it is a bug in
  Juggernaut or its configuration. As a mutant's harness error in `not_scored` (`the
  sandbox lost N files the workers boot from by the end of ID's job`): that job's
  mutant, or one running beside it, removed or changed files a worker boots from
  (`mix.exs`, `mix.lock`, `config/`, the sources, `test_helper.exs`, test `support/`).
  They were put back and the rest of the run was scored; report the mutant, whose code
  deletes files. If the same files went again, the run stopped there: the rest is
  pending. Other files a test removes are put back quietly and are not an error.
- `compile`, `filesystem`: the sandbox compile failed outside the mutants, or a file
  could not be written. `server`: the connection to `mix juggernaut.server` dropped; run
  again. `internal`: a bug in Juggernaut; report it with the message.
- In a finished run, each `not_scored` harness error has its own `category`: `control`
  (a test fails without the mutant on a fresh worker, so it is flaky or depends on
  order), `pool`, `database`, `sandbox` (above) or `harness_error`. Report them with the
  ids.
- The same exit 3 twice: stop and report it; do not loop.

## Kill a survivor

For each survivor (core first) read `diff`, `excerpt` (the function's source),
`tests_ran` (ran with the mutant on and passed) and `suggested_test_file`
(`nearest_miss` is always `null` today). Write the test that tells the original from the mutant (the
exact value, the boundary, the error raised), then run its `verify` command. Its exit 0:
killed, or not scored (its `status` says which); 1: survived, or not decided (read its
`reason`). Follow `page.next` until `page.more` is 0.

- `no_coverage`: no test reaches the code. Write one, or the code is dead.
- `"status": "timeout"` (a survivor under `timeouts: :survived`): often a loop the
  mutant makes unbounded, and load-dependent. Run it once more on a quiet host before
  writing a test for it. Only the survivors list says `timeout`: the stream's `mutant`
  events and the store's `mutants.ndjson` record such a mutant as `"status": "killed"`
  with `"kill_kind": "timeout"`, and the JSON report (`--format json`) as `Timeout`.
- `integration_only` (and `summary.counts.integration_only`): killed only by an
  integration test (`test_lane: "integration"` on the mutant). For pure code, add the
  unit test.
- A mutant no input can tell apart (equivalent): rewrite the code so it cannot arise,
  or give a reason (`# juggernaut:ignore[family] why`, or `mix juggernaut.triage ID
  --equivalent --reason TEXT`), and say so in your handover. A claim on core code needs
  a person's `--ack`.
- Never delete or loosen an assertion, lower a threshold, or add to `exclude` to pass.

## Warm or fresh, unit or integration

- Code that runs while the app starts (selection `boot`: `Application.start`, a
  singleton's `init/1`, config parsing, values kept in `:persistent_term` or ETS at
  boot) is judged on a fresh boot per mutant, which is slow and sound. After changing
  such code, `config/`, `mix.lock` or `test_helper.exs`, run the gate.
- Code reached by casts, timers, messages or `setup_all` (selection `suite` or `file`)
  runs whole files or the whole suite per mutant. `mix juggernaut.advise --format
  agent` lists `seams`, code changes that let specific tests judge the code warm, and
  `misclassified` test files: prefer a seam over a slower run.
- Integration tests run only for the mutants the unit tests miss. They are named by
  `test_lanes: [integration: [tags: [...], paths: [...]]]` in `.juggernaut.exs` (by
  default the `:integration` tag and `test/integration/`).
- Advise's word per boot-set function: `verify` (you may run `mix juggernaut.advise
  --verify --function MOD.FUN/ARITY`), `unsafe` (it stays on a fresh boot; suggest the
  seam), `boot_only`, `declare` (a person may declare it warm-safe), `declared`.

## Tests that run git

Jobs run in the sandbox, `_build/juggernaut/sandbox/`, which has no `.git`. A test that
runs `git` without a repository of its own either fails there (`not a git repository
... Stopping at filesystem boundary` when `_build` is a separate mount, as in a
container), which exits 3 at the coverage probe, or reaches the project's checkout and
answers about it instead of the sandbox. Fix the test, not the run:

- Pass the repository path in: the test makes its own (`git init` in a `@tag :tmp_dir`
  directory) and runs git there with `cd:`.
- Set `GIT_CEILING_DIRECTORIES` above that repository, and unset inherited `GIT_DIR`,
  `GIT_WORK_TREE` and `GIT_INDEX_FILE`, so a stray command fails instead of reaching the
  checkout.
- Only a test meant to read the checkout sets `GIT_DISCOVERY_ACROSS_FILESYSTEM=1` (on its
  command, or in `env` in `.juggernaut.exs`, keeping the default `MIX_TEST_PARTITION`
  entry), and say so in the handover.

## After upgrading Juggernaut

When Juggernaut is a path dependency on a read-only checkout, the first compile after
an upgrade can fail with `could not touch "lib/juggernaut/...": read-only file
system`. Run `mix deps.compile juggernaut --force` once with `MIX_ENV=dev` and once with
`MIX_ENV=test`. Never make the checkout writable or edit the dependency to get past it.
The first run after an upgrade reuses nothing (cached results are keyed on
Juggernaut's version), so it is slower.

## Never

- Run `--full`, or any whole-tree run, or pass `--size-ok`, unless a person asked for it.
- Run two mutation jobs at once on one checkout or one shared database.
- Take exit 3 as a verdict about the tests, or an inner-lane, `--since` or capped run as
  the gate's verdict, or a run whose `cache_written.reason` is `a warm run does not
  write the cache` (a reused server pool) as a handover or merge verdict.
- Start a verdict run (the gate, the release lane before a tag, `--no-cache`) while
  `mix juggernaut.server` runs: stop it first with `mix juggernaut.server --stop`.
- Declare code warm-safe (`--warm-safe`), acknowledge a declaration or a triage claim
  (`--ack`), or edit `.juggernaut.warm_safe.json` or the acks in
  `.juggernaut.triage.json`. These are a person's decisions, and the tools refuse an
  agent's actor.

## Hand over

Report the command, lane and scope, the mutant count, `durations_ms.wall`, the verdict
and exit code, the survivors you killed and any left (with why), every new ignore or
triage claim, and what a person must decide: the commands advise lists under
`for_a_person`, a `declare`, an exit 3 that keeps coming back, a release run that is
due, or a run too large to make without asking.

To hand over the document itself, run `mix juggernaut` with `--output PATH` and name the
file. It holds the result in the requested format: the run document, or, when the run
ended in an error (exit 2 or 3), the error document, replacing whatever an earlier run
left there. The old file is emptied before the run starts: an empty file, or
none, after a run means that the run left no result, which is not a pass. Do not commit
the file: one that git tracks is not emptied. It also stays after a refused command line
(an unknown flag, exit 2), so read the exit code too.
