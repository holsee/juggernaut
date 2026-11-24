# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0/).

## [Unreleased]

### Added

- `mix juggernaut.survivors` lists a recorded run's survivors (and NoCoverage), core
  first, grouped by file, module or operator, paged (`--page`, `--per-page`), optionally
  core only, in `human` or `agent` format. The agent document's `page.next` from a run
  points at it, so an agent can read every survivor without running the mutants again.
- A per-mutant result cache (`_build/juggernaut/cache/results.json`): a gate run on a
  clean, committed tree records each kill and survivor, and later runs reuse them instead
  of running their jobs while nothing they rest on changed. A kill stands while its
  killing test's file and every function the job ran with the mutant on (measured in the
  workers with call counting) hash the same; a survivor while the test files that covered
  it and every function its job ran with the mutant on (its own, its callers and
  collaborators) do and no other test covers it now, so a caller that starts to use the
  mutated value runs it again. Function hashes ignore
  comments and layout but include what the module gives the function (attributes,
  aliases, `use`). A change to the config, `mix.lock`, `config/`, `priv/`, the test
  helper or test support drops the whole cache. The inner lane only reads it; the
  release lane and `--no-cache` (or `cache: false`) neither read nor write it. The
  summary says `Reused N results (recorded run time X s)`, counting only the recorded
  durations of the reused results, and the agent document carries `reused`.
- Weakened tests stop reuse and are reported: since a cached result's commit, an added
  `skip` or excluded tag, `ExUnit` configured in a test module, a deleted test module, a
  changed support file or config, or a test module that lost assertions invalidates
  every result of that commit, and each finding is listed in the summary (`weakening`).
- Runs honour triage claims: a mutant whose claim applies is `equivalent` (not compiled,
  run or scored); a claim on core code without a human's acknowledgement changes
  nothing; a claim whose function changed has lapsed. Every claim on a mutant of the run
  is listed in the summary with its state (`triage_claims`).
- `mix juggernaut.triage` manages the committed triage file, `.juggernaut.triage.json`:
  `ID --equivalent --reason TEXT` claims that a mutant of the latest run is equivalent,
  recording the reason, who claimed it (`JUGGERNAUT_ACTOR`) and the hash of the mutated
  function, so the claim lapses when that function changes; `--revoke ID` removes a
  claim; `--ack ID --as NAME` is a human's acknowledgement of a claim on core code (a
  name or `JUGGERNAUT_ACTOR` starting with `agent` is refused); `--list` shows every
  claim as `applies`, `unacked` or `lapsed`. The file is sorted and laid out the same
  way every time, so a claim reads well in review; a malformed file is exit 2.
- `mix juggernaut` runs mutation testing end to end: it plans and mutates the scope,
  compiles every mutant once in the sandbox, boots the warm pool, probes coverage (only
  what changed since the last probe), runs a baseline of exactly the tests the mutants
  need, then runs each mutant's tests with it switched on, and records the run and a
  history line under `_build/juggernaut/`. It prints each phase's clock and each
  survivor as they happen (a core survivor once its reconfirmation has settled it, so it
  is never reported twice), then a summary (or, with `--format agent`, one JSON
  document with the summary, the paged survivors with their diffs and the tests that
  ran, and a `verify` command for each), and exits 0 when the gate passes, 1 when it
  fails or is incomplete, 2 on a usage or configuration error, 3 on an infrastructure
  error.
- Every killed mutant says how it died: `assertion`, `exception` (also a throw, an
  exit or a failing `setup_all`), `timeout` (a test past its timeout, or a job past its
  deadline), `crash` (a linked process's exit, or the worker dying, as with
  `System.halt/1`) or `boot` (the app does not start with the mutant on).
- The gate: core files held to `thresholds.core` (100 by default), every other file (or
  the run, with `per: :run`) to `thresholds.changed`, `no_coverage: :fail` and
  `timeouts: :survived` honoured; a run with mutants left unrun is `incomplete`, and a
  harness error is exit 3 whatever else happened. Scores are shown rounded down, so a
  score never looks better than it is. The inner lane is advisory and stops at the first
  failure by default.
- Faster kills: a mutant first runs alone the test that killed it last time (or, when
  many tests cover it, the cheapest of them), and the rest only when that test does not
  kill it; jobs go out longest first to the first idle worker; test timeouts and job
  deadlines are calibrated from the baseline's measured durations
  (`timeout: [multiplier:, min_ms:]`).
- Trustworthy kills: in the gate and release lanes every kill is checked by running the
  killing test again with the mutant off; a test that fails then gets a fresh worker,
  whose verdict stands, and a test that fails there too is reported as a harness error
  (control `failed`) rather than a kill. A surviving core mutant is run again on a fresh
  worker with every test of the files that cover it. A harness error is retried twice on
  a fresh worker.
- `--fail-fast` (stop once the gate cannot pass), `--max-mutants N` and `--budget
  DURATION` stop dispatching early and leave the rest `pending`, with the reason; the
  boot lane gets what is left of N, and its mutants left unrun name the N given.
- `mix juggernaut.check ID...` runs named mutants of the latest run again (usually after
  adding a test) and exits 0 when each is killed, 1 when one survives: the verdict
  after a fix, without a full run. `--format agent` gives the same mutant objects as a
  run.
- `Juggernaut.run/1` and `Juggernaut.check/2`: the same runs as functions. The request is
  validated: a missing, unknown or mistyped key, or a request that is not a map, returns
  a usage error (exit 2) naming it, instead of raising or being ignored.

- Coverage that knows which test ran each mutant's code (`Juggernaut.Coverage`): every
  test file runs once on the warm pool with recording on, and each hit is owed to the
  test whose process made it, to a test whose GenServer call it served, or to the test
  file when it came from `setup_all`, an `on_exit` callback or a process they started,
  all found from which process started which, never from timing. A mutant then runs
  only those tests, or the whole file; a hit no test owns, such as a singleton's cast or
  timer, or a helper process a server spawned, runs the whole suite and says
  why ("a cast to MyApp.Counter"); code that runs while the app starts or the tests
  load goes to the boot lane; code no test reaches has no coverage and runs nothing.
  The coverage index (`_build/juggernaut/coverage/index.etf`) keeps each test file's
  coverage between runs, so only new or changed test files, files covering changed
  source, or everything after a change to test helpers, test support, `config/` or
  `mix.lock`, are probed again. It also remembers which mutants it was probed for, so a
  run with mutants it has not seen (another operator set, a Juggernaut upgrade) probes
  again instead of reporting them as having no coverage. Every run uses it.
- The boot lane (`Juggernaut.Runner.BootLane`): a mutant in code that runs at boot is
  tested on a fresh worker with the mutant on before the app starts; an app that then
  fails to start is a kill of kind `boot`, a worker that dies or hangs while starting
  with the mutant on is a kill of kind `crash` or `timeout` (not an infrastructure
  error), otherwise the whole suite runs.
- A warm pool of test workers (`Juggernaut.Pool`): each worker is a `:peer` node booted
  once in the sandbox with its own environment (by default its own
  `MIX_TEST_PARTITION`, so its own test database), its `worker_setup` steps (such as
  `ecto.create` and `ecto.migrate`, retried before the boot fails with exit 3), the app
  started and the test files loaded once; then it runs job after job, each re-entering
  ExUnit with only the selected tests and one mutant switched on. After every job the
  application and OS environment and the project's `persistent_term` keys are put back
  (never Juggernaut's own worker keys, so a run on Juggernaut itself keeps its workers),
  and a health check (registered names, ETS tables, Logger, supervision tree, leftover
  Ecto sandbox owners, processes, ports, modules defined in memory) recycles a worker
  that drifted. A job past its deadline or a worker that dies is reported and the
  worker replaced. Workers' output never reaches Juggernaut's own output. Before any
  mutant runs, the pool proves that every worker got its own environment and database,
  and a sharded baseline runs tests on every worker; a test that fails or flakes with
  every mutant off, a re-run of failed tests that cannot complete, or a baseline that
  drifts again on a freshly recycled worker stops the run (exit 3). A worker setup step
  that keeps failing names how many attempts it made. Waiting for a boot that outlasts
  its timeout, or for a worker that is not running, is an infrastructure error rather
  than a crash of the caller. A canary job proves a worker only
  when it passes and leaves no drift, within its own per-test deadline. A pool size
  that is not a positive integer, or a malformed `env` template, is reported as a
  clear option error.
- `connections` in `.juggernaut.exs` (`budget`, `per_worker`): the number of database
  connections all workers may hold together, validated (a budget below one worker is a
  configuration error, exit 2). `Juggernaut.Pool.options/2` turns the configuration
  into the pool's options, sized to fit the budget, with each worker's `env` templates
  and schedulers. Every run starts its pool from these options.
- The sandbox is compiled by Mix in a subprocess, with type inference and verification
  off, and a mutant whose code does not compile is isolated: it first gets its own copy
  of its function, then, if it still fails, it is reported as a compile error naming
  the diagnostic, so one bad mutant never blocks a run. When a file's errors cannot be
  traced to its mutants within five rounds (an Ecto query macro raises one error per
  compile, so a file with a few mutants that drop a query binding, `[i]` to `[]`, ran
  out of rounds), its mutants are compiled in groups until each bad one is found, and
  the rest stay switched instead of the whole file falling back to its code as written
  (at most 32 such compiles per file, however often it is searched; mutants not proven
  by then are compile errors). A group counts as compiling only when the whole compile
  passed, so a file Mix skipped because another file failed is never taken as proof. A
  compile that fails outside the mutants is an infrastructure error (exit 3). A project
  that aliases `compile` is compiled too: the compile task itself runs, not the alias.
- A persistent sandbox, `_build/juggernaut/sandbox`, that mirrors the project (the
  files git lists for it, plus `lib`, `test`, `config` and `priv`) and is synced
  incrementally: only files whose content changed are written, so Mix recompiles only
  them, and every file keeps its permission bits, so scripts tests run stay
  executable; a sandbox file a test or a mutant changed is restored, and any sandbox
  file with no input in the project is deleted, even after the manifest is lost; relative path
  dependencies in `mix.exs` are made absolute; dependencies are mirrored next to the
  sandbox (`_build/juggernaut/sandbox_deps`) and compiled from there, so the project's
  `deps/` is only read and may be read-only or shared; and nothing is ever written to
  the working tree. A sandbox placed inside the project outside a skipped directory
  such as `_build` is refused, since it would be mirrored into itself.
- Metamutant schemata (`Juggernaut.Schemata`): every mutant of a file is compiled
  once, into one metamutant, and turned on at run time by its switch
  (`Juggernaut.Peer.Switch`, one `:persistent_term` integer: `0` runs the code as
  written, `-1` records which sites run). An expression site becomes a `case` on the
  switch where it stands; a pattern, guard, dropped clause or pipe stage gets a private
  copy of its function, reached from the function's own clauses, so with every switch
  off the function runs as written under its own name (`__ENV__.function`, stack
  frames, `FunctionClauseError`, Logger metadata), each copy reads module attributes as
  its clause does, and a module's exports never change. A
  mutant in a macro body, which runs at compile time, is reported as a compile error
  with the reason.
- Mutant generation from source (`Juggernaut.Mutator`): every function clause of a file
  is walked once, and all 47 of Mutare 0.5.1's operator families make their mutants under
  Mutare's family names and variant labels, in runtime, guard and pattern positions as
  Mutare does (the few differences are listed in
  `docs/research/mutare-operators.md`). Each mutant has a stable key that an edit
  outside its function does not change, a short id (`Cart.total/1:integer:4be1c09`), its
  place in the file, and a diff patched over the file's own text. Every patched file
  parses, including a multi-line string, charlist or sigil ending an operator inside a
  list or tuple, a number under a unary minus (`-0.05` becomes `-(-0.95)`) and an atom
  key written with `=>`. Under a unary minus the `succ` and `pred` labels name the change
  to the written value (`-3` to `-4` is `pred`). Code in a module body runs at compile
  time and is counted, never mutated.
- Ignore comments: `# juggernaut:ignore` and `# mutare:ignore` (both configurable in
  `ignore_prefixes`) with Mutare's line, `-start`/`-end` region and `-file` forms and
  `[family, family:label]` filters, so existing `mutare:ignore` comments keep working. A
  `juggernaut:ignore` directive needs a reason. Unpaired or nested regions, a region end of
  another prefix than its start, and unknown labels are errors; a directive that ignores nothing, an unknown family, a malformed
  filter or a misspelt verb is a warning.
- `raw_calls` and `skip_calls` take effect: the arguments of a raw call (such as the Ecto
  `from`, `schema` and `embedded_schema` macros) are never mutated, and a skipped call is
  left alone with what is piped into it.
- `mix juggernaut --dry-run` lists the mutants a run would make, without compiling or
  running anything: counts by file and by operator, ignored mutants, module-body sites
  that are never mutated, and every ignore or routing warning; `--format agent` (or
  `json`) prints them as one JSON document. It takes every scope: `--full`, `--files`
  (globs allowed, read as `Path.wildcard/1` reads them, `[ab]` and `[a-z]` classes, a
  reversed range such as `[z-a]` listing its three characters,
  included; `exclude`, `core` and `paths` read globs the same way), the default `--changed` (files changed since the merge base of `base`
  and `HEAD`, committed or not, plus untracked files) and `--since REF` (only the function
  clauses whose lines changed). Both read git the same whatever the user's diff settings
  (`diff.noprefix`, `diff.mnemonicPrefix`, `core.quotePath`), whatever warnings git prints
  (such as `core.autocrlf`'s) and whatever characters the
  file names hold. `--lane inner` keeps one mutant per line outside core
  code, skips `Logger`, `IO`, `:telemetry` and `arid_calls` calls there (core given as
  files or as modules is left whole), and defaults to the changed clauses since `base`;
  an ignore comment on a skipped call still counts as used. A scope that needs git fails with exit 2 when git cannot
  answer; so does a file that does not parse, an invalid ignore comment, or (with
  `--strict-ignores` or `strict_ignores`) an ignore warning; a raw or skip route that
  matched no call stays a warning.
- The `juggernaut` Mix project: an Elixir 1.20 library with package metadata, HexDocs
  configuration and `Juggernaut.version/0`. Runtime dependencies are sourceror,
  nimble_options, telemetry and jason, with igniter optional for the installer; the
  behaviour relied on from each is recorded in `docs/dependencies/`.
- `.juggernaut.exs`, an optional configuration file with small defaults, validated on
  load: a file that does not evaluate (a syntax error, raise, throw or exit), a file that
  is not a keyword list, a key given twice, unknown keys (reported together), invalid
  values (with their nested path) and source paths that do not exist are configuration
  errors (exit 2) naming the file. `JUGGERNAUT_BASE` overrides `base`.
  `refuse_env` (default: credential-like names) refuses to run when matching variables are
  set, naming them without their values.
- A versioned store under `_build/juggernaut/`: whole runs (`runs/<id>/run.json` and
  `mutants.ndjson`, written atomically so that an interrupted write never shows as a run,
  and a run missing its mutants, or holding a field of the wrong type, is reported rather
  than shown), an append-only
  `history/runs.ndjson` whose reader skips lines of unknown formats with a reason instead
  of failing (a record appended after an interrupted append still gets its own line), a
  layout version that moves an incompatible store aside rather than
  misreading it (writers refuse a store whose layout was not prepared, so nothing they
  write is moved aside with it), and a checkout lock (a lock held by a live run is exit 3 naming the
  holder; a stale one is replaced; of several runs starting at once, exactly one takes
  it). Each run records who started it from `JUGGERNAUT_ACTOR`.
- `:telemetry` events for runs and phases (spans), each mutant's outcome, worker
  lifecycle and result-cache lookups, under the `[:juggernaut, ...]` prefix, with
  `Juggernaut.Telemetry.attach_forwarder/2` to receive them as messages.
- The `mix juggernaut`, `juggernaut.check`, `juggernaut.explain`, `juggernaut.survivors`,
  `juggernaut.history`, `juggernaut.profile`, `juggernaut.compare`, `juggernaut.report`,
  `juggernaut.triage` and `juggernaut.server` tasks, with documented flags (`--help`),
  strict argument checking and shared exit codes: 0 pass, 1 gate failed, 2 usage or
  configuration error, 3 infrastructure error. Errors are printed to stderr, or as one
  JSON document on stdout with `--format agent|json`; `JUGGERNAUT_FORMAT` sets the
  default format of every task that offers it. A task whose slice has not landed checks
  its arguments and then reports that it is not yet available.
- `mix juggernaut.install` (run by `mix igniter.install juggernaut`): adds Juggernaut as a
  dev and test dependency, creates `.juggernaut.exs` (keeping an existing one and showing
  the recommended contents instead; Ecto projects get the Ecto compile-time macros as
  `raw_calls`), ignores `/_build/juggernaut/` unless `_build` is already ignored, and
  with `--agents` writes a marked `AGENTS.md` section for coding agents. `--from-mutare`
  converts `.mutare.exs` call routes. A second run changes nothing. Without Igniter the
  task says how to add it and exits 2; Juggernaut itself compiles and runs without it.

### Fixed

- `mix help`, the task docs and the README no longer present unbuilt surface as working:
  the tasks still to come (`explain`, `history`, `profile`, `compare`, `report`, `server`)
  say "Not yet available" in `mix help`, and `mix juggernaut` no longer offers
  `--stream`, `--watch` or `--format markdown|github`. A `JUGGERNAUT_FORMAT=json` no
  longer stops every run and check with exit 2: a run prints its human output (its
  `json` document is still to come; `--dry-run` has one). The README says which tasks
  work.
- `mix juggernaut.check` scores a mutant killed only by a timeout as a survivor under
  `timeouts: :survived`, as the gate does, so a survivor's `verify` command no longer
  reports it killed while the gate still fails on it. Its output says so too: the human
  line adds "which counts as a survivor", and each agent mutant carries `survivor`
  (`true` for such a kill), so a `killed` status no longer stands beside exit 1
  unexplained.
- A run records the `timeouts` setting it was scored with (`summary.timeouts`), and
  `mix juggernaut.survivors` scores timeout kills with it, so the listing matches the
  run's own survivors after `.juggernaut.exs` changes. Runs recorded before this use the
  current config, as before.
- The agent document lists every mutant that could not be scored (`not_scored`: harness
  errors, compile errors, pending mutants) with its reason, so a run that exits 3 says
  which mutants failed and why; `summary.scope.files` counts the files with mutants for
  every scope (it was 0 except for `--files`); `page.next` names the page size.
- Warm workers no longer let a memo hide a mutant. After each job a worker puts the
  project's public ETS tables back as they were at boot, and a survivor found on a worker
  that still holds state from earlier jobs (a protected table's contents, a project
  server's state) runs again on a fresh worker, whose verdict stands. Mutants of a
  memoised function were reported as survivors before.
- The coverage probe no longer loses a test file's hits to a memo that an earlier test
  file filled in a project server's state. A probe job that starts on a worker holding
  such state runs again on a fresh worker, and its hits stand. Before, that file was
  never selected for the memoised function's mutants, not even to reconfirm a core
  survivor, so a weaker test file probed first left them reported as survivors.
- A kill whose control fails on its warm worker runs the control first on a fresh
  worker, then the mutant again on another: a mutant that leaves a wrong value in shared
  state is now killed, where before it failed its control twice and was reported as a
  harness error (exit 3). A reconfirmation that ends in a harness error now replaces the
  core survivor it was checking instead of being dropped.
- A suite whose tests define modules or compile code at run time (`Code.compile_string/2`,
  a fixture compiled into the VM) no longer fails the baseline with exit 3: after each
  job a worker deletes the modules the job loaded from memory, as it puts back the
  application and OS environment, instead of reading them as drift.
- A parenthesised capture body (`&(not ok?(&1))`) no longer gets mutants that drop its
  placeholders (`&(true)`), which never compiled and were reported as compile errors.
- Weakened-test detection reads the test helper's `exclude:` lists as code, so the keyword
  form (`exclude: [slow: true]`) counts as well as atoms.
