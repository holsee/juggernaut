# Configuration

Juggernaut reads `.juggernaut.exs` at the project root. The file is optional and every
key has a default, so a project with no file runs with the values below.

The file is evaluated as Elixir and must return a keyword list. It is checked in this
order, and any failure is a configuration error (exit 2) naming the file:

1. the file evaluates (a syntax error, raise, throw or exit is reported, never a crash);
2. the result is a keyword list;
3. no key is given twice, at the top level or inside a nested group;
4. every key and value is valid: unknown keys are reported together, and a nested error
   names its path.

For example:

```text
.juggernaut.exs: invalid value for :core option: expected one of 0..100, got: 200 (in options [:thresholds])
```

Nested groups (`thresholds`, `timeout`, `test_lanes`, `connections`) fill in their own
defaults, so you only write the keys you change.

## Every key, with its default

```elixir
# .juggernaut.exs: these are the defaults
[
  paths: ["lib"],
  exclude: [],
  plan_limit: 5_000,
  test_paths: :project,
  core: [],
  unmatched_core: :error,
  thresholds: [core: 100, changed: 80, per: :file],
  no_coverage: :count,
  timeouts: :killed,
  base: "main",
  require_index: false,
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
  bisect_file: 128,
  timeout: [multiplier: 3.0, min_ms: 1_000],
  test_lanes: [
    integration: [tags: [:integration], paths: ["test/integration/**"], timeout: []]
  ],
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

## What to mutate

| Key | Default | Meaning |
| --- | --- | --- |
| `paths` | `["lib"]` | Source roots to mutate (`.ex` files only). Each must be an existing directory, and the list may not be empty. |
| `exclude` | `[]` | File globs that are never mutated. Every run warns (code `unused_exclude`) of a glob that excludes no `.ex` file under `paths`. |
| `plan_limit` | `5_000` | The size guard: a run whose plan holds more mutants than this (ignored ones left out) stops before anything compiles, with exit 2, the count, the largest files and an estimate of the run's time from the run history; `--size-ok` runs it anyway, and so does `--max-mutants N` with N within the limit. `:none` sets no limit. `mix juggernaut --dry-run` prints the same estimate. It is a lower bound: drawn from recent runs of any lane, it leaves out the boot lane when those runs had none, and the time outside the measured phases. The dry run counts every planned file, one with no mutant included (`files planned`), where a run's `summary.scope.files` counts only the files with mutants. The default sits above the largest gate runs measured (1,665 to 3,193 mutants, the decision cores of three Phoenix projects and of Juggernaut) and well under a whole tree (19,901 to 31,877 in the same projects, one of which ran for an hour unbounded). Editing it in `.juggernaut.exs` drops every cached result, as any edit of that file does: the key is not in the config fingerprint, but a tracked `.juggernaut.exs` is itself a cache input (see `cache_inputs`). |
| `test_paths` | `:project` | Where the tests are. `:project` uses the `:test_paths` that `mix.exs` sets (`test` when it sets none); otherwise a list of directories (`./test` is `test`). |
| `operators` | `:default` | Which operator families run: `:default` and `:all` are every family; otherwise a non-empty list of family names (such as `:relational`) and categories (`:operator`, `:literal`, `:call`, `:condition`, `:function`, `:pattern`, `:clause`, `:otp`). An unknown name is an error listing the valid ones. The families are the modules under `Juggernaut.Operators`. |
| `raw_calls` | `[]` | Calls whose arguments are never mutated: `{Mod, :fun}`, `{Mod, :fun, arity}` or `{Mod, :fun, arity, [positions]}` (zero-based argument positions; all of them when none are listed). The value piped into a call is position 0: it is mutated unless 0 is listed, so an entry without positions keeps only the arguments in the call's brackets, and `x |> Ecto.Query.limit(10)` still mutates `x` and every stage before it. `Mod` or `:fun` may be `:*`. A local call matches when the module is imported or `use`d. Use it for macros such as `Ecto.Query.from/2`, whose arguments are a query language rather than Elixir; for Ecto, list what the installer writes ([an example](#an-example)). A full-scope run warns of an entry that matched no call. |
| `skip_calls` | `[]` | `{Mod, :fun}` or `{Mod, :fun, arity}`: the call itself, its arguments and whatever is piped into it are never mutated. |
| `arid_calls` | `[]` | Extra calls that the fast `inner` lane skips, outside core code. It already skips `Logger`, `IO` and `:telemetry` calls and treats the message of `raise/1,2` as raw. |
| `bisect` | `32` | The compile budget of poison isolation, in compiles per function. All of a file's mutants are compiled at once; when that fails and the errors cannot be pinned on mutants, the file's mutants are compiled in groups, first split between functions, to find the ones that do not compile. Each function takes part in at most `bisect` of these compiles, so a function whose mutants do not compile (a mutated query) leaves the other functions in its file proven. A mutant proven not to compile is `compile_error`: an invalid mutant, not scored, which every format names (`invalid_mutants`, cause `rejected`). One inside a macro's own language, such as an Ecto query, means the macro belongs in `raw_calls`: list it there, rather than raising the budget. Only a rejected mutant in plain Elixir is a mutator bug to report. A mutant the build cannot include by design, such as one in a macro body, is `compile_error` too, named as a known limit (cause `limit`), not as a bug. Those not yet proven either way when the budget runs out are `unproven`: they are not scored, the summary counts them per file and the run warns about them on stderr, core files first, and in a core file they fail the gate (see `unproven`), so untested code does not pass unseen. Each of these compiles costs about as much as compiling the file's dependents, so a larger budget, or many such functions in one file, makes the file slower to build. Editing it in `.juggernaut.exs` drops every cached result, as any edit of that file does: the key is not in the config fingerprint, but a tracked `.juggernaut.exs` is itself a cache input (see `cache_inputs`). |
| `bisect_file` | `128` | The cap on those compiles for a whole file, across all its functions: a file of many functions whose mutants do not compile would otherwise spend `bisect` compiles on each of them. Past it, the mutants of the file not yet proven either way are `unproven` (never dropped), with a reason naming the file's `bisect_file` budget, and fail the gate in a core file as any unproven mutant does. The default allows four functions' whole budgets. Editing it in `.juggernaut.exs` drops every cached result, as any edit of that file does: the key is not in the config fingerprint, but a tracked `.juggernaut.exs` is itself a cache input (see `cache_inputs`). |
| `ignore_prefixes` | `["juggernaut:ignore", "mutare:ignore"]` | Comment prefixes read as ignore directives (see the README). `mutare:ignore` in the default is deprecated: 1.0 drops it, and until then a run that honours a `mutare:ignore` comment through the default warns once (code `deprecated_ignore_prefix`), naming the first five. Rename such comments to `juggernaut:ignore` with a reason, or set `ignore_prefixes` to a list that names `"mutare:ignore"`, which keeps it and the warning away. |
| `strict_ignores` | `false` | When `true`, an ignore warning (an ignore comment that cannot apply, such as an empty filter) is a usage error (exit 2). |

## The gate

| Key | Default | Meaning |
| --- | --- | --- |
| `core` | `[]` | What is held to `thresholds.core`: file globs (`"lib/my_app/auth/**"`) and module patterns, either a module (`MyApp.Billing`) or a string ending in `.*` (`"MyApp.Billing.*"`, its submodules). `mix juggernaut --core` adds these files to any scope, and the default `--changed` scope adds them when test support, the config, `mix.exs`, `mix.lock`, `.juggernaut.exs` or `.gates.exs` changed. A pattern that names no `.ex` file under `paths` (less `exclude`) stops every run with exit 2 (category `config`, the patterns in the error's `patterns`), whatever the scope: it is checked against the project's files, not the files the scope selects, so a scope that selects nothing still passes. See `unmatched_core` to only warn. |
| `unmatched_core` | `:error` | What a `core` pattern that names no source file does. `:error` stops the run with exit 2. `:warn` (as before 0.6.0) lets it go on with a warning on stderr, and the agent summary lists the pattern in `scope.unmatched_core`, the `--format json` report in its top-level `juggernaut` object, and the human, markdown and GitHub summaries in a `Warning` line; the code it means is held to `changed`, not `core`. With `--core` such a pattern is a usage error either way. Editing it in `.juggernaut.exs` drops every cached result, as any edit of that file does: the key is not in the config fingerprint, but a tracked `.juggernaut.exs` is itself a cache input (see `cache_inputs`). |
| `thresholds` | `[core: 100, changed: 80, per: :file]` | `core` (0..100) is the minimum score of core mutants; `changed` (0..100) the minimum elsewhere; `per` applies `changed` to each non-core file on its own (`:file`) or to the whole run (`:run`). |
| `no_coverage` | `:count` | A mutant no test reaches: `:count` scores it as not killed; `:fail` also fails the gate. |
| `timeouts` | `:killed` | How a kill only by timeout is scored: `:killed`, or `:survived` to count it as a survivor. A kill only by timeout can differ between runs: a mutant that slows its tests to near their deadline (see `timeout`) lands on either side of it with the host's load, so the same commit can pass once and fail the next time. `:survived` keeps such a mutant from flipping the verdict, at the price of counting every timeout as a survivor. Code that sets itself up on first use makes a test's first run on a worker slower than later ones, so every kill only by timeout runs again where its tests have just passed with no mutant: its tests run with no mutant on the same worker (in the gate and release lanes, its control), then the mutant with the same limits, and that result stands. A timeout again kills only on a test that passed with no mutant on that worker first; when the run with no mutant times out too, it is made once more (a set-up that outlasts the limit on a fresh worker is done by then), and when that one times out as well, the mutant is `unproven`, not killed, even if it really loops. Any mutant of code that runs once per VM, not only a loop, whose first run timed out can be scored survived, since the run with no mutant has already done that work: an error toward the safe side. A boot-lane mutant whose boot itself hangs has no such run in the `inner` lane, and is killed. A kill by the per-test timeout is also confirmed in a run that writes the cache: its killing tests run again, mutant on, with twice the limits. One that times out again is cached; one that passes is `unproven`, not killed, and makes the run `incomplete` when the gate would fail with it counted as survived. |
| `unproven` | `:fail` | What a mutant left `unproven` by the build does to the gate: one whose compile budget ran out (see `bisect`), whose function cannot be lifted, or left when the file does not compile with every mutant off. Such a mutant never ran, so no test was shown to catch the code it changes. `:fail` fails the gate for each core file with one (the rule `unproven`); `:warn` only counts them and warns, as 0.5.2 did. Either way they are not scored, and mutants left unproven by a worker's deaths by signal, or by a timeout kill that did not repeat or could not be checked, are judged by the rule `incomplete` instead. Prefer fixing the cause, usually a macro's language to list in `raw_calls`, to `:warn`. Editing it in `.juggernaut.exs` drops every cached result, as any edit of that file does: the key is not in the config fingerprint, but a tracked `.juggernaut.exs` is itself a cache input (see `cache_inputs`). |
| `base` | `"main"` | The git ref that the default "changed" scope is measured against. The `JUGGERNAUT_BASE` environment variable overrides it. A ref that does not resolve is an error, never a silent fallback. |
| `require_index` | `false` | How the default "changed" scope follows a changed test file the [coverage index](#the-coverage-index) does not know: one whose content at the base no `--full` run probed (as in a fresh clone, or a test file added since). With `false`, it is followed by what the index has seen it cover and by name: its conventional source file, whole (`test/a/b_test.exs` gives `lib/a/b.ex` under each of `paths`), or nothing when no source file has its name; each such test, but one added since the base, is a `test_followed_by_name` warning (on stderr and in the stream; the agent summary lists it in `scope.followed_by_name`, the `--format json` report in its top-level `juggernaut` object, the `--dry-run` plan in its `warnings`, and the human, markdown and GitHub summaries in a `Warning` line). A renamed test whose old path the index has seen is followed by that path instead, with no warning. With `true`, such a test that existed at the base is a usage error (exit 2) naming the files when no `--full` run probed any content of it but the current one: what it covered is lost, and the run never falls back to the name. The rule only says that a `--full` run probed some other content, not that it was the one at the base or an older one, so a test weakened twice with a `--full` run between is warned of, not refused. When one probed an older content, or left out tests ExUnit excludes, the test is followed as with `false`. A test added since the base had no coverage to lose, so it is followed by name, never refused and not warned of: a pull request that adds tests passes under the recipe below. `mix juggernaut --require-index` turns the option on for one run and `--no-require-index` turns it off, whatever the config says. In CI, build a whole index at each release tag with `mix juggernaut --full --max-mutants 1` (a `--core` or `--since` release run does not build one), save it (`_build/juggernaut/coverage`) in a cache keyed by the tag, and have every other run restore the newest one and never save it: an index saved from another build, such as one on `main`, is newer than the tag it is measured against. The one exception: after a source file moves on `main`, or the config or the Juggernaut version changes there, run the index job again on `main` and save its result as the newest. `--since` follows no tests, so neither applies to it. The flag leaves the result cache alone; setting the key edits `.juggernaut.exs`, which drops every cached result, as any edit of that file does (see `cache_inputs`). |

## The coverage index

`_build/juggernaut/coverage` holds what each test file covers, so that a run probes only
the tests that changed. The default "changed" scope also reads it to follow a changed test
to the code it guarded:

- **It only grows.** For each test file it keeps every function the test was ever seen to
  run, whatever becomes of the test, the code or the base, and whichever run saw it. So
  a weakened test fails the gate each time it runs, not only the first. The cost is that
  a changed test can be followed to code it covered long ago: more mutants than needed. It
  can still miss code, as the limits below say.
- **Only a `--full` run knows a test whole.** A run over some files learns what a test
  covers in those files only. That includes the default scope, `--files`, `--since` and
  a release run on the core. Build a whole index on the base with
  `mix juggernaut --full --max-mutants 1`: it probes every test, then runs one mutant, so
  it takes about as long as compiling the project, running its tests once or twice and
  probing them. It exits 1, as an incomplete run does. It must not be the inner lane,
  which leaves some code without mutants. A changed test whose content at the base no
  `--full` run probed is warned of (`test_followed_by_name`), on every run, and
  `require_index` can refuse it. A test added since the base is not warned of: it had no
  coverage to lose.
- **Moving code on the base, or changing what is mutated, needs a new whole index.** A
  changed test is warned of again, or refused, when a source file it ran as the index was
  built is gone from the base (moved, renamed or deleted); the message names the file. So
  is every changed test once `paths`, `exclude`, `operators`, `raw_calls`, `skip_calls`,
  `ignore_prefixes` or Juggernaut's version is not what the index was built with; the
  message says so. Build it again on the base: the tests are then known as before. Work on
  a branch stays quiet: code the branch itself moved is in its changed files, and a test is
  only warned of, never refused, on a branch that changes `.juggernaut.exs`, `mix.exs` or
  `mix.lock`, when the index knew its content at the base.
- **An unproven mutant hides its tests.** When the build leaves a mutant `unproven`, no
  probe sees which tests run its code, so that `--full` run marks no test whole. It warns
  (`index_not_whole`) and names the function. Fix the cause, which `not_scored` gives
  (usually a macro to list in `raw_calls`), or ignore the mutant, and run it again.
- **Excluded tests are not probed.** When ExUnit excludes some tests of a file, what only
  they cover is not known, so a change to the file is warned of and it is followed by name
  too. `require_index` does not refuse it.
- **To reset it, delete it:** `rm -r _build/juggernaut/coverage`. Nothing is known then,
  and every changed test counts as unknown until a `--full` run on the base.

Some things it does not know, so a test weakened there can pass the changed scope:

- **Code an unchanged test came to reach later.** When the source changes so that a test
  runs more code, and no run in this checkout probed it since (the change was pulled, or
  the index was restored from a tag), the index does not have that code, whole or not.
  Build the whole index again regularly, for example for each release. A function moved
  from one file to another that both remain counts too: only a file that is gone is seen.
- **Code that runs only while the application starts.** No test file is seen to run it, so
  no changed test is followed to it. A `--core` run that holds it, or a `--full` run, does
  test it.
- **A whole index built on a branch.** A `--full` run marks each test by what it runs then,
  so if the source or test support of the branch makes a test cover less, what it covered
  at the base is not known, and nothing says so: build the whole index on the base.
- **A base that is behind.** Whether a test was added since the base is judged against the
  `base` ref of this checkout, so fetch the base first: a test that reached it later counts
  as added, and weakening it gives no warning.

### Restoring the coverage index in CI

CI that builds the index at a release tag and has every other run restore it can cache and
restore the `_build/juggernaut/coverage` directory alone, into an empty `_build`: the
store's `LAYOUT` file need not be carried. A store with no `LAYOUT` is adopted (its
`LAYOUT` is written and it is kept) when it holds only directories a run writes or
rebuilds alone (`coverage`, `advise`, `cache`, `history`, `report`, `runs`), each a real
directory, not a link, that the run can write, `coverage/` holds only regular files (none
of them a link), and its `coverage/index.etf` reads under this Juggernaut's index format.

Any other store with no `LAYOUT`, or one of another layout, is moved aside to a sibling
`juggernaut-old-<UTC timestamp>` and a fresh store is started, as before. One moved aside
with a coverage index loses that index for the run, so the run says so: an
`index_moved_aside` warning naming the index's new path, on stderr and in the stream,
`scope.index_moved_aside` in the agent document and `juggernaut.index_moved_aside` in the
`--format json` report, and a `Warning` line in the human, markdown and GitHub summaries.
`mix juggernaut.server`, and a `mix juggernaut --watch` that starts its own server, warn of
it as they start; the server's runs then say it too, until one has (a run that ends before
it starts, such as one refused for its options, leaves it to the next). To make a run that lost its index
fail rather than pass, set `require_index`: every changed test that existed at the base is
then unknown, so the run refuses it (exit 2).

## Workers and the test environment

| Key | Default | Meaning |
| --- | --- | --- |
| `workers` | `:auto` | The pool size. `:auto` is `min(8, max(1, div(schedulers, worker_schedulers)))`; otherwise a positive integer. |
| `worker_schedulers` | `2` | Schedulers (`+S`) each worker VM runs with. |
| `spares` | `true` | Keep spare worker VMs parked with the project loaded (no application started, no database connection held), so a worker recycle or a boot-lane job skips starting a VM. `false` starts a VM for every boot. |
| `env` | `[{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}]` | OS environment for each worker, as `{name, template}`. `${NAME}` is the value in the shell that started the run (empty when unset); `{worker}` is the worker index, or `bootN` for slot N of the boot lane. With `MIX_TEST_PARTITION=_myapp`, worker 3 gets `_myapp_jg3`, so each worker has its own test database. A list replaces the default, so keep that entry when you add one, or the workers share a database. Worker VM flags go here too: `env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}, {"ERL_FLAGS", "+hmax 33554432 +hmaxk true"}]` kills a process whose heap grows past 33,554,432 words (256 MB on a 64-bit VM) inside its worker, as a crash, rather than letting a runaway mutant take the host's memory. |
| `worker_setup` | `:test_alias` | Mix tasks each worker runs once before its application starts. `:test_alias` takes the string steps of the project's `test` alias other than `test` itself (in a Phoenix project, `ecto.create --quiet` and `ecto.migrate --quiet`); a function step gives none, so list the tasks yourself in that case. Each task is retried 4 times before the boot fails. |
| `lasting_supervisors` | `[]` | Registered supervisors under which tests may leave state that is meant to last (a pool started on first use such as `Req.FinchSupervisor`, sessions the app keeps). Changes in their subtrees between jobs are not treated as drift. A survivor found on a worker whose lasting subtrees changed is still run again on a fresh worker, by design: state kept there can spare a mutant as a memo can. That costs one worker reboot per such survivor, and the recycle reason names the supervisor (`processes under lasting supervisor ...`). A supervisor that is not running is ignored. |
| `lasting_servers` | `[]` | Project server modules whose state tests change but no later test reads: state keyed by each test's own fresh ids, a debug event ring. Their state is left out of the check after each job, so a probe job that changed it does not restart its worker, and a survivor found after it is not run again on a fresh worker. Never list a memo or cache, or a server a later test can read (a fake whose scripted answers are keyed by something tests reuse): a value it kept can let a mutant survive. |
| `connections` | `[budget: :none, per_worker: :auto]` | The database connection budget. `budget` is the number of connections all workers may hold together (`:none` sets no limit); `per_worker` is what one worker holds (`:auto` is twice `worker_schedulers`). The pool is cut to `div(budget, per_worker)` workers; a budget below one worker is an error. |
| `timeout` | `[multiplier: 3.0, min_ms: 1_000]` | Per-test and per-job deadlines: `multiplier` (a number greater than 1.0) times the test's recorded duration, and never below `min_ms` milliseconds. |
| `test_lanes` | see below | Which tests are integration tests. |

### Worker databases outlast the run

With the default `env` and `worker_setup`, each worker has a test partition of its own,
`${MIX_TEST_PARTITION}_jg<N>` (and `_jgboot<K>` for slot K of the boot lane), and the
project's setup steps (`ecto.create`, `ecto.migrate`) create a test database for each the
first time that worker boots. Juggernaut does not drop them when a run ends: the next run
on the same checkout reuses them, so it skips creating and migrating a database per
worker, as the per-partition databases of `mix test --partitions` are kept. Juggernaut
does not know how a project's databases are made or removed; it only names the partition.

That is right for a checkout you keep working in. A throwaway one, such as a CI job that
clones the code and runs with a partition of its own, leaves those databases behind in a
shared database server; the job should drop them when it ends, along with the suite's
own. With PostgreSQL, from where the run's `MIX_TEST_PARTITION` is set:

```sh
# An empty partition would match every checkout's databases: refuse to run without one.
: "${MIX_TEST_PARTITION:?set MIX_TEST_PARTITION to the partition of this job}"
db="my_app_test${MIX_TEST_PARTITION}"
psql -h "$DB_HOST" -U postgres -Atc \
  "select datname from pg_database
   where datname = '$db' or starts_with(datname, '${db}_jg')" |
  while read -r name; do dropdb -h "$DB_HOST" -U postgres --if-exists --force "$name"; done
```

It drops the suite's own database (`my_app_test` and the partition) and the workers'
(`_jg<N>` and `_jgboot<K>` after it), and nothing else: not another job's partition that
starts with the same characters (`_ci1` and `_ci12`), and, because the partition must be
set, not the databases of every checkout on the server. A run with fewer workers than an
earlier one leaves the extra databases in place too, unused; the same command clears them.

### Tests that write files

Every worker runs in the same working directory, the sandbox copy of the project. A
test that writes a file at a fixed path relative to it can therefore break the same
test running on another worker at the same moment. ExUnit's `@tag :tmp_dir` is such a
path: it is always `tmp/<module>/<test>` under the working directory, and ExUnit
empties it when the test starts. Two workers running one `:tmp_dir` test at once
destroy each other's files, so a mutant is killed by a test that passes without it (a
false kill), or the baseline fails and then passes (`flaky baseline`, exit 3). A run
with more than one worker warns when the jobs will run a `:tmp_dir` test, and a flaky
baseline or a failed control with more than one worker ends with a hint.

Until each worker has a directory of its own, either run such a project with
`--workers 1` (or `workers: 1`), or give each worker its own directory in the tests.
Each worker has its own `MIX_TEST_PARTITION` (the default `env`), so a directory named
with it is the worker's own:

```elixir
setup context do
  partition = System.get_env("MIX_TEST_PARTITION", "")
  dir = Path.join([System.tmp_dir!(), "my_app#{partition}", "#{context.module}", "#{context.test}"])
  File.rm_rf!(dir)
  File.mkdir_p!(dir)
  %{dir: dir}
end
```

The same holds for any file a test writes at a fixed path, and for
`System.unique_integer/1` in a path, which each worker counts on its own and so repeats.

### `test_lanes`

```elixir
test_lanes: [
  integration: [
    tags: [:integration],              # a test with any of these tags set
    paths: ["test/integration/**"],    # or a test in a file matching these globs
    timeout: []                        # its own multiplier/min_ms; missing keys take `timeout`'s
  ]
]
```

A tag counts when it is set by `@tag`, `@describetag` or `@moduletag` to anything other
than `false` or `nil`. Every other test is a unit test. A mutant runs its unit tests
first and its integration tests only when those all pass, so a mutant that only an
integration test kills is reported apart (it still counts as killed). `tags: [], paths:
[]` turns the lane off.

## Reuse and safety

| Key | Default | Meaning |
| --- | --- | --- |
| `cache` | `true` | The per-mutant result cache: a mutant whose function, tests and inputs are unchanged reuses its earlier result. Some changes are in no key: see [What the cache does not see](#what-the-cache-does-not-see). In the gate lane no cached kill is reused: its mutant is measured again by its normal job, its recorded killing test first, after a baseline that runs the reused survivors' tests too. |
| `cache_inputs` | `:tracked` | The files besides the code and the tests that cached results rest on: a change to one drops every cached result, and a modified one keeps a gate run from writing the cache. `:tracked` is every git-tracked file except the compiled Elixir sources under `paths` (the `.ex` files, whose functions are hashed one by one), the files under the test paths, the triage file and the documentation: the Markdown files at the root (`*.md`, such as `CHANGELOG.md`, `README.md` and `AGENTS.md`), `docs/**` and `.github/**`. Any other file under `paths` counts: a data file a function reads, an `.exs` file read with `Code.eval_file`, or an EEx or HEEx template compiled in with `@external_resource`, which no function hash covers. The cost: a commit that changes such a file (in a Phoenix project, any template under `lib/`) drops the whole cache, as a change under `priv/` does. A document a file under `paths` or the test paths names as a string (`File.read!("STANDARDS.md")`, `Path.join(root, "docs/rules.md")`) is an input of the cached results whose jobs ran tests of a test file (`*_test.exs`) that names it: a commit that changes `STANDARDS.md` drops the results of the tests that read it, not the whole cache. A document any other file names is an input of every result: the code (which may read it where no result sees it, as an application's `start/2` does at boot), a test helper, a file under test support or a data file under `paths`. A mention in a comment or a doc (`see README.md`) does not count, nor a path built from parts (`Path.join(["docs", "rules.md"])`): name such a file in a glob list. `:all_tracked` keeps all the documentation in (the default before 0.5.0). To check from a test that a file your tests read is an input, assert on `Juggernaut.cache_inputs/1`: `assert "STANDARDS.md" in Juggernaut.cache_inputs(%{root: root, config: config}).files`, with `config` from `Juggernaut.Config.load/2`; called from the project's own tests, it lists the project's path dependencies too (`unkeyed` names those outside the repository). A list of globs narrows it further, for a project whose tests read only known data files. A glob is read from the project root and may name files outside it but inside its git repository (`"../shared/data/**"`); one that leaves the repository, or uses `..` after a wildcard (`"{../x,lib}/*"`), stops a run that reads or writes the cache with exit 2 (category `config`), since git cannot tell whether those files are committed. A run that does not use the cache (`--no-cache`, the release lane, `cache: false`), or a run without git, which never writes it, only warns of such a glob (code `cache_inputs_outside_repository`) and goes on. Markdown elsewhere (`personas/*.md`) stays an input under `:tracked`. Whatever this key says, every file git tracks in a path dependency inside the repository counts too, except its documentation (root `*.md`, `docs/`, `.github/`) and its `test/` (the dependency is found through a symlink) (`{:shared, path: "../shared"}` in a monorepo): its code is in no function hash, so a change to it drops the whole cache, and an uncommitted one keeps a gate run from writing it. A path dependency outside the repository is in no input: a run that uses the cache warns of each one and names it in `summary.reused.miss.unkeyed`; after changing one, run with `--lane release` and delete `_build/juggernaut/cache` (`--no-cache` neither reads nor refreshes the cache, so the next run that uses it would reuse the old results). Juggernaut itself, as a path dependency on a checkout (`{:juggernaut, path: ...}`), is not one of them: its code is in the config fingerprint, so a change to it drops the cache anyway. |
| `cache_env` | `[]` | Environment variables whose values the cached results rest on, by name (`["FEATURE_LIMIT"]`): a change to one's value, or setting or unsetting it, drops every cached result, and the run names it in `summary.reused.miss.globals` (`environment variables changed: FEATURE_LIMIT`). List the variables your tests or config read that change what code does, such as feature flags. A change to one also makes the sandbox compile the project again, in any lane, so code that reads it while compiling (`@limit System.get_env("FEATURE_LIMIT")`) is never tested as it was compiled before. Values are never printed or stored: the cache keeps a 16-hex SHA-256 of each beside its results (`_build/juggernaut/cache/results/inputs.json`), which reveals a value that can be guessed, so leave secrets out. In a run attached to `mix juggernaut.server`, the values are the server's, which its workers run with. |
| `refuse_env` | `:secrets` | Environment variable name patterns that make a run refuse to start (exit 2). Only the names are printed, never the values. `:secrets` matches, case-insensitively, names containing `API_KEY`, `API-KEY`, `TOKEN`, `SECRET`, `PASSWORD`, `PASSWD`, `CREDENTIAL`, `PRIVATE_KEY`, `ANTHROPIC`, `OPENAI`, `XAI_` or `AWS_`. A list of regex strings replaces it; `[]` refuses nothing. Only set, non-empty variables count. |

### What the cache does not see

In the gate lane, a gate never counts a cached kill: every cached kill's mutant is
measured again by its normal job, in this run's build and in the normal queue, with its
recorded killing test run first. Its result is a fresh result of this run, like any
other; killed again, it is marked `verified` (`summary.reused.verify`: `verified`,
`remeasured`, `failed`, `errors`), and written to the cache again. The gate's baseline is
a `--no-cache` run's: it runs the tests of the survivors the gate reuses too, so a test
that fails under a change the cache does not see stops the gate with exit 3, as it stops
a run with no cache. A held kill's job strikes its cached killing test first, over the
killing test the last scored run names, which any job strikes first. So every kill a
gate counts was measured in this build, after the same baseline, by the job a
`--no-cache` run would run whose history named the same killers (a `--no-cache` verdict
that depends on that order can differ from one history to another), with one exception,
below. The release lane reads no cache.

Survivors are reused as they are, and their jobs do not run (`no_coverage` results are
never cached). A reused survivor can only lower the score, on one condition: the tests
share no state outside the VM between jobs (files, a shared tmp dir; Juggernaut warns of
the shared tmp dirs it can see, `@tag :tmp_dir` with more than one worker). In a suite
whose tests do share such state, the jobs around a reused survivor's can resolve
otherwise than in a `--no-cache` run, which runs that job: a mutant can be "killed" on a
file another job left behind. No residue check sees such state, with or without the
cache, and the `--no-cache` verdict of such a suite also depends on the order of the
jobs. This predates 0.6.0. Check such a suite with a `--no-cache` gate.

The exception: a gate that may write the cache (every default gate, cold or cached;
`--no-cache` writes none) traces the calls of each run with the mutant on, to record the
footprint its cached result rests on. That slows call-heavy code, by about 7 ns a call
and up to 13 times on a tight loop, while the job's deadline comes from the baseline's
untraced durations. A kill by ExUnit's per-test timeout with a complete footprint is run
again with twice the limits in such a run, but a run past the job's deadline has no
footprint and is never run again. So a mutant that only slows code can be killed by its
deadline in such a gate and survive a `--no-cache` run: the gate passes where the run
without the cache fails. This predates 0.6.0, and a fix is planned. To check such a
mutant, use `--no-cache`, the release lane, or `timeouts: :survived`.

So what the cache does not see (this section) decides what is reused, and so how fast a
run is. It can make a run slower, or keep a survivor a fresh run would kill, but a gate
counts no kill the cache gave, with one exception: a stale sandbox build (the first item
of the list below), which `--no-cache` measures too. The deadline exception above is not
the cache's own: it holds for a cold gate too. The inner lane (`--watch`, the edit
loop) takes cached kills as they are, best-effort, as it always has. A run on a reused
warm server pool verifies too, but its workers may still hold old test code a reload does
not reach, so it can verify a kill on that code: stop the server before a verdict run.

A cached result is keyed by the hash of the mutated function and of each function its
tests ran, with the config fingerprint and the `cache_inputs`. Since 0.6.0 it also rests
on the files compiled into that code and into its tests: a struct's defaults (`defstruct
limit: 10`), a macro's body, a module attribute computed by a call to another module
(`@limit B.limit()`), what a `use` injects, and a file read while compiling and declared
with `@external_resource`. Juggernaut reads these from Mix (`mix xref graph`) and from the
test files as they load, so a change to any of them drops the results that rest on it. A
file reached only by an export dependency (a struct a test builds, a module it imports)
counts by its exports, as Mix recompiles for them: its modules' attributes and struct, and
its functions' names, and by the code around its functions (below). An edit inside one of
its function bodies keeps the results, unless the file counts whole. A change to the implementations of a protocol (a `defimpl` added, removed or moved) drops
every result, since dispatch is linked when protocols are consolidated, in no file a
result rests on.

Within one file, a result rests on the functions its tests ran and on the code around the
file's functions, in source order: the attributes, the structs, `@derive`, and the name and
arity of every function, though not its body. So adding or removing a function drops the
results of the tests that ran code of that file (code can find a function by its name, as
`function_exported?/3` and a LiveView's `handle_params/3` do), and so does moving a function
past an attribute or a decorator. A doc or a typespec counts only in a module that can read
it (`def help, do: @moduledoc`, a `use`, `Module.get_attribute`). So in a schema, a
LiveView or a GenServer an edit to a doc, a spec or a type drops those results too, and
every result when the module is also part of what ran as the workers started (below: a
GenServer the app starts, a schema a test builds as it loads). A file
counts whole, so that any edit to its code drops them, when one of its functions can run
while it compiles or loads: it defines more than one module (nested ones, `defimpl` and
`defprotocol` count) or any macro; it has code outside its module other than `alias`,
`import` and `require`; or its module has a compile hook (`@on_load`, `@before_compile`,
`@after_compile`, `@after_verify`, `@on_definition`, also set by `Module.put_attribute/3`,
piped or not, or by it with a name that is not written out), inlines functions
(`@compile` with `:inline`, or with a value worked out as it compiles, such as `@compile
@opts` or `@compile Opts.fast()`), or reads its own functions
(`Module.get_definition/2`, `Module.definitions_in/1`, `Module.defines?/2`). Comments and
layout never count.

Every result also rests on the code that ran as the workers started: what a
`worker_setup` step runs (the test alias's `run priv/seeds.exs`), the application's
`start/2`, a GenServer's `init/1`, a closure made then, the test helper, and what the test
files run as they load, with the files compiled into that code, the functions `@on_load`
runs and what they call. Juggernaut keeps a record of it beside the cache
(`_build/juggernaut/cache/results/inputs.json`). Any edit to a file of it drops every
cached result, unless the edit is inside a function of the file that did not run (or adds
or removes a clause of one whose clauses stand together, with no attribute between them)
and the file does not count whole. A file of it that counts whole (see above: a nested
module, a macro, a hook) drops them on any edit to its code; a file compiled into that
code, or one with an `@on_load` function, drops them on any change, a comment included. A
module that the test helper compiles again (`Mimic.copy/1`) counts as run, every function
of it. The modules a test file uses as it loads are part of
it: a struct it builds as `%Cart{}`, a module it imports, a module it doctests. So a new
field of an Ecto schema that a test builds that way drops every result, and so does a new
function in a doctested module. A module that a test starts or stops using as it loads (a
new `doctest`, the first `%Cart{}` of an existing struct, a new import, or a new schema
with its test) changes what ran at start too: the run that adds it keeps the older
results, and the run after it measures every mutant again. The miss is named in
`summary.reused.miss.globals` (`the code that ran as the workers started changed:
lib/my_app/application.ex`, `the last run that wrote the cache started it over, ...`).
What a test file runs as it loads outside its tests (a call in its module body, `@data
Setup.load()`, a constant it reads, also through `Module.get_attribute/2`, a helper module
the file defines when such code runs outside it) counts also when the cache answers every
job and no worker starts (`what the test files run as they load changed:
test/setup_test.exs`). So do the files that load code names as a string or reads
(`File.read!("docs/limit.txt")`, a root `LIMIT.md`, `Path.join(__DIR__, "data/x.json")`),
from the root or from the test file's directory, and the `@external_resource` files of a
test file that runs load code: a change to one drops every result, as the code reading it
runs before any job, and the miss names it. A named directory rests on the names in it,
but not the project root or a directory outside it. A path built at run time is not seen
(below). A test file
counts whole, so that any edit to it, the body of a test included, drops every result,
when any module of it has a compile hook (`@on_load`, `@before_compile`, `@after_compile`,
`@after_verify`, `@on_definition`, also set by `Module.put_attribute/3`), defines a macro,
or defines a hook callback by its default name (`__after_compile__/2`,
`__on_definition__/6`, `__after_verify__/1`, also by `defdelegate`); when it names
`Module` other than in a direct call such as `Module.put_attribute(...)` (`alias Module,
as: M`, `m = Module`); or when its modules `use`, `import` or `require` one another,
however written. Beyond these, its load code is trusted only when it provably stays
outside the file: every call in it, the names of its tests and `describe` blocks and its
`unquote` fragments included, must go to `Kernel`, `ExUnit` or a module the file does not
define (after `alias`, `as:`, a multi-alias, an `Elixir.` prefix or an atom), and every
module a `use`, `import` or `require` names must be one the file does not define. That
module must also be known: one the compiled project has (its code, its test support, a
dependency) or one of Elixir and OTP. Anything else counts the file whole: a call to a
module or a function of the file, a module no alias resolves or no build has, a call on a
value (`mod.limit()`, `f.()`, `apply/3`), a module or an atom made at run time
(`String.to_atom/1`, `Module.concat/2`), code run from a string (`Code.eval_string/1`), or
a module the file names by an atom or by code. So does any mention of a module or a
function of the file, whatever runs it: as data (`{MyTest, :key}`, `Task.async(MyTest.A,
:f, [])`), captured (`&__MODULE__.f/2`, `&f/1`), or through an alias bound to two modules
or to `__MODULE__`. A field of a variable or an attribute (`c.n`, `@cfg.t`) is data. The
digest holds the text of all load code: the names of tests and `describe` blocks, what a
`setup` is given, the options of `use`, `import`, `alias`, `require` and `defdelegate`,
and `unquote` fragments out of a `quote`, but a literal or a variable there (`test
"double #{n}"`), which is no code. Only
`test`, `property`, `describe`, `setup`, `setup_all`, `doctest` and `doctest_file` count
as tests: a library's test macro (Wallaby's `feature`, Mock's `test_with_mock`) counts as
load code, so an edit to the body of such a test measures every mutant again.

When a data file, a named document, a `cache_env` value, `mix.lock`, or a file under
`config/`, under `priv/` or under the test paths (but a test file) changes, the sandbox
compiles the project again whole before any mutant runs, in every lane and with
`--no-cache` too: Mix does not recompile for a file read in a module body, an
environment variable, or a config value read with `Application.compile_env/3`, and a
result decided on code compiled from the old value would be wrong whether cached or not.

Some changes are still in no key, so after one a cached run can reuse results the new
code would not give. In the gate lane that costs a survivor at worst (the kills are
verified, above), except for the first item: there the sandbox build itself is stale,
and a run without the cache measures the same stale build, so verification cannot help.
Declare such a file with `@external_resource`, or delete `_build/juggernaut/sandbox`
before a verdict run. In the inner lane, and on a warm server, a cached run can pass
where a run without the cache fails:

- **A file read while compiling without `@external_resource`**, unless it is one of the
  `cache_inputs` or a document named as a string. Mix does not know of it either (it does
  not recompile when the file changes): declare it with `@external_resource`.
- **The docs of a compiled module read at run time** (`Code.fetch_docs/1` in a test): an
  edit to a `@doc` keeps the results. A doctest is seen: `doctest MyMod` makes every
  change to `MyMod`'s file, an example included, drop the results of the tests of that
  test file, and a warm server worker boots again. A document a test file doctests with
  `doctest_file` is an input of that test file's results, so an edit to it is seen too. So
  are the names of the files, of any extension, in the directory of each file a test file
  reads while it compiles (each document it doctests and each `@external_resource`),
  untracked, git-ignored and hidden files and subdirectories included, in a directory
  inside the project: a file added there or removed changes its inputs, a crash dump
  included, and the miss is reported as `code`. A document added
  there that a wildcard picks up is seen for the core mutants only: it kills no other
  mutant until the test file is probed again (see the last item of this list for where it
  is not seen at all). A newly failing example is reported only after the test file is
  probed again: delete `_build/juggernaut/coverage`. `--full` probes it again only if no
  earlier whole run probed that content. Until then a run may exit 0 or 1 where a fresh
  run exits 3.
- **A doc, a spec or a type that a macro or a function of another file reads while the module
  compiles** (an imported macro that calls `Module.get_attribute(__MODULE__, :moduledoc)`),
  when the module has no `use` and no compile hook.
- **A file that a module body reaches only through another module of its own file**
  (`@limit Limits.max()`, where `Limits` in the same file calls `Other.max()` of another).
- **The body of a function that another file reads while the module compiles**, through a
  `use` whose `__before_compile__` calls `Module.get_definition/2`: the names of the
  functions count, their bodies do not.
- **A compile hook with a function of its own name, or an inline, that a `use` or an
  imported macro sets** (a `__using__` that puts `@on_definition {__MODULE__, :track}` or
  `@compile {:inline, ...}`): it is not in the file's source, so the file does not count
  whole. In a test file, a hook that calls its callback by the default name is seen: the
  file defines that callback (`def __after_compile__(env, bytecode)`) and counts whole for
  it. An edit to an inlined function keeps
  the results of the tests that ran its callers, and an edit to a function body that such
  an `@on_definition` hook reads keeps the results that rest on what the hook made.
- **Code that newly runs at start because it is found at run time**: a `start/2` that
  calls `boot/0` on every module of the app that exports it, when a module with one is
  added. The record holds only what ran when it was made, and the new module is not in it.
- **Code that reads its own line** (`__ENV__.line`, a stacktrace, a macro that keeps
  `__CALLER__.line` or the line of its argument): a comment or a blank line above it
  moves the line, and the results stand.
- **A sigil's delimiter and a heredoc's indentation** (`~s(a)` against `~s|a|`), which only
  a sigil macro of your own or `Macro.to_string/1` can tell apart.
- **`m.a` against `m.a()`**: the same code to the hash, though for a map without the key,
  or a value that is not a map, they raise different errors.
- **The options of a case template that it applies as the test file loads** (`use
  MyApp.Case, limit: 5`, whose `__using__` puts the limit in the application environment):
  literal options of a `use` count in no digest, as otherwise every new test file with
  `async: true` would drop every cached result. Options with a call in them count. Set such a value in the test helper or a `setup`
  instead.
- **A path that load code builds**: a file is seen only when one plain string names it
  whole: a string literal (`"docs/limit.txt"`, `Path.join(__DIR__, "data/x.json")`), a
  `~s`, `~S` or `~c` sigil without interpolation, a string in a constant attribute the load
  code reads, or a literal `@external_resource`. A path built from parts
  (`Path.join("docs", "limit.txt")`, `"docs/" <> name`) or by interpolation is not seen.
  Name the file whole, or declare it with `@external_resource`.
- **Load code that reaches `Module` through a function outside the file** (a helper under
  `test/support` that calls `Module.get_attribute(module, :limit)` on the module it is
  given): the constants it reads that way are not seen. Call `Module` by name in the test
  file.
- **Load code that calls a function outside the file that reads state the cache
  cannot hash** (an environment variable not in `cache_env`, the clock, a random number):
  the call counts, what it returns does not.
- **A module a test keeps in a module attribute** (`@subject Limit`, then
  `%@subject{}`): the compiler does not report it to the tracer as a module the test
  uses. Name the module where it is used instead.
- **Environment variables not named in `cache_env`.** The fingerprint holds the `env`
  templates (`${NAME}` as written), but not the values they take from the shell, and no
  other variable. A test or config file that reads `System.get_env/1` gives the same key
  whatever the variable holds, unless the variable is listed in `cache_env`.
- **Project code that `config/runtime.exs` calls** (`config :my_app, limit:
  MyApp.Limits.max()`): it runs before Juggernaut starts counting what ran as the workers
  started, so an edit to that function's body keeps the results. A change to
  `config/runtime.exs` itself is seen.
- **A document that a `doctest_file` wildcard newly matches in a directory where the test
  file doctests no document yet** (a new subdirectory under `docs/**/*.md`, or the
  wildcard's first match): only the directories of the documents it read are listed. Only a
  cached survivor can be stale, as the new examples can only add kills.

After such a change, `--lane release` gives a verdict without the result cache: the
release lane neither reads nor writes it. It still reads the coverage index
(`_build/juggernaut/coverage`) to choose which tests run for each mutant. For a verdict
from scratch, stop the server first (`mix juggernaut.server --stop`), as a running one
keeps its workers and its sandbox; delete the coverage index too; and after a change to a
file read while compiling, delete `_build/juggernaut/sandbox` as well. To drop the old
results for later runs too, delete `_build/juggernaut/cache`. `--no-cache` is not enough
for that: like the release lane, it neither reads nor writes the cache, so the next run
that uses the cache reuses the old results again.

## Environment variables

| Variable | Effect |
| --- | --- |
| `JUGGERNAUT_BASE` | Overrides `base`. It is not part of the config fingerprint: the base chooses which mutants run, not how one is judged, so changing it never invalidates cached results. |
| `JUGGERNAUT_FORMAT` | The default `--format` of every task. A known format that a task does not offer is ignored by that task; an unknown one is a usage error. |
| `JUGGERNAUT_ACTOR` | Who ran the command (for example `agent:claude`), recorded with each run. Acknowledgements of triage claims and warm-safe declarations are refused to an actor whose name starts with `agent`. |

## The config fingerprint

Each run records a SHA-256 over the validated options (nested keyword lists sorted, so
formatting and key order do not matter), Juggernaut's code, the Elixir and OTP versions
and `mix.lock`. `plan_limit`, `unmatched_core`, `require_index`, `bisect`, `bisect_file` and `unproven` are left
out: they decide whether a run starts, which mutants are proven to compile, or whether
unproven mutants fail the gate, not how a mutant is judged. A cached result is reused only
under the same fingerprint, so changing the configuration, upgrading a dependency or upgrading
Juggernaut re-runs the mutants. Leaving a key out of the fingerprint does not keep the cache when you edit it:
a tracked `.juggernaut.exs` is a cache input (`cache_inputs`), so any edit of the file
drops every cached result (`nothing reused: data files changed: .juggernaut.exs`).

## An example

A Phoenix and Ecto project with a billing core:

```elixir
[
  core: [MyApp.Billing, "MyApp.Billing.*", "lib/my_app/auth/**"],
  thresholds: [core: 100, changed: 85],
  exclude: ["lib/my_app_web/telemetry.ex"],
  raw_calls: [
    {Ecto.Query, :from},
    {Ecto.Query, :join, 3, [1, 2]},
    {Ecto.Query, :join, 4, [1, 2, 3]},
    {Ecto.Query, :join, 5, [1, 2, 3, 4]},
    {Ecto.Query, :where, 2, [1]},
    {Ecto.Query, :where, 3, [1, 2]},
    {Ecto.Query, :or_where, 2, [1]},
    {Ecto.Query, :or_where, 3, [1, 2]},
    {Ecto.Query, :select, 2, [1]},
    {Ecto.Query, :select, 3, [1, 2]},
    {Ecto.Query, :select_merge, 2, [1]},
    {Ecto.Query, :select_merge, 3, [1, 2]},
    {Ecto.Query, :order_by, 2, [1]},
    {Ecto.Query, :order_by, 3, [1, 2]},
    {Ecto.Query, :group_by, 2, [1]},
    {Ecto.Query, :group_by, 3, [1, 2]},
    {Ecto.Query, :having, 2, [1]},
    {Ecto.Query, :having, 3, [1, 2]},
    {Ecto.Query, :or_having, 2, [1]},
    {Ecto.Query, :or_having, 3, [1, 2]},
    {Ecto.Query, :distinct, 2, [1]},
    {Ecto.Query, :distinct, 3, [1, 2]},
    {Ecto.Query, :preload, 2, [1]},
    {Ecto.Query, :preload, 3, [1, 2]},
    {Ecto.Query, :update, 2, [1]},
    {Ecto.Query, :update, 3, [1, 2]},
    {Ecto.Query, :windows, 2, [1]},
    {Ecto.Query, :windows, 3, [1, 2]},
    {Ecto.Query, :dynamic},
    {Ecto.Schema, :schema},
    {Ecto.Schema, :embedded_schema}
  ],
  lasting_supervisors: [Req.FinchSupervisor],
  connections: [budget: 40],
  test_lanes: [integration: [tags: [:integration, :browser]]]
]
```

Its `raw_calls` are the Ecto entries `mix juggernaut.install` writes for a project that
depends on `ecto_sql`. Each query macro lists every position but 0, the query it is given,
for both of its arities: its bindings, clauses and pinned values are kept as written, and
the code that builds the query is mutated whether it is piped in,
`base(shop) |> where([o], o.paid)`, or written in the brackets, `where(base(shop), [o],
o.paid)`. `from` and `dynamic` take no query and are whole, as are the schema macros.
Juggernaut never mutates a query macro's grammar (its bindings, binding lists and clause
keys), listed or not, so leaving a macro out mutates the expressions in its clauses (its
conditions and pinned values), not its grammar. Add any other macro your queries pipe through, such as
`{Ecto.Query, :limit, 3, [1, 2]}` when you write `limit([p], p.max)`. Before 0.6.0 the
installer wrote each query macro whole, which keeps the query in the brackets as written;
such a file still works.

`mix juggernaut.install` writes a starting file, and `mix juggernaut.install
--from-mutare` converts the call routes of an existing `.mutare.exs`.
