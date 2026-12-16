# Upgrading

- **0.5.2 to 0.6.0:** several changes can stop a run that passed on 0.5.2. Three are
  breaking. Two of those have an opt-out in `.juggernaut.exs`, `unmatched_core: :warn` and
  `unproven: :warn`; the third, a timeout kill that counts only when it repeats, has none.
  The others fix a wrong PASS and have none either. The breaking changes come first, then
  what else can newly fail, then what to do once, then the rest.

  **Breaking:**

  - A `core` pattern that names no `.ex` file under `paths` (less `exclude`) now stops
    every run with exit 2 (category `config`; the error's `patterns` lists them), in every
    lane and scope. In 0.5.2 it was a warning, and the run went on with the code the
    pattern meant held to `changed`, not `core`: a typo such as `"lib/biling/**"` quietly
    lowered the bar. The patterns are checked against the project's files, not the files
    the scope selects, so a `--changed` or `--since` run with nothing to test still passes.
    Fix or remove the pattern. To keep the 0.5.2 behaviour, a warning and a run that goes
    on, set `unmatched_core: :warn` in `.juggernaut.exs`; it is the opt-out, as ESLint's
    `--no-error-on-unmatched-pattern` is. 0.5.2 rejects the key (`unknown options
    [:unmatched_core]`, exit 2), so add it in the same commit as the bump to 0.6.0, not
    before. `--core` refuses such a pattern either way, as it did. An `exclude` glob that
    excludes nothing is only a warning (code `unused_exclude`).
  - A core file with a mutant the build left `unproven` fails the new rule
    `unproven` (exit 1, verdict `fail`). In 0.5.2 such a mutant was only counted and warned
    of, so a core file could pass at 100% with code no test was shown to catch. A mutant
    is left `unproven` when poison isolation runs out of its compile budget, when its
    function cannot be lifted, or when the file does not compile with every mutant off;
    each says why in `not_scored`. The usual cause is a macro's own language being
    mutated: list it in `raw_calls` (see the
    [configuration guide](configuration.md#what-to-mutate)). To keep the 0.5.2 behaviour,
    add `unproven: :warn` to `.juggernaut.exs`. Mutants left `unproven` by a worker's
    deaths by signal are judged as before (rule `incomplete`). The inner lane and
    `--fail-fast` still run every mutant: they stop only on the results of mutants that
    ran, and the rule `unproven` fails the run at the end. A tool reading the agent
    document sees the rule `unproven` in `summary.failures`, and the human and Markdown
    summaries always show the unproven count.
  - A kill that rests only on a timeout (ExUnit's per-test timeout, or the job's
    deadline) counts only when it repeats, in every lane, the release lane included. No
    setting keeps 0.5.2's verdict. The mutant's tests run once with no mutant, on the same
    worker, and then the mutant runs again with the same limits. So a run that passed at
    100% on such a kill can now exit 1, in one of two ways:
    - The mutant passes the second time: it `survived`, and the gate fails on it as on any
      survivor. 0.5.2 took something slow for the mutant, most often code that sets itself
      up the first time a worker calls it. Running again does not help: write a test that
      kills it.
    - The mutant is `unproven` (origin `timeout`), and the run ends `incomplete` when the
      gate would fail with it counted as survived. Its tests timed out twice with no
      mutant, or nothing could show that the mutant was the cause. Or, in a run that
      writes the cache (the gate lane on a clean commit), which then confirms a kill by the
      per-test timeout with twice the limits (but not one of a mutant that needs a fresh
      boot, nor one found when a core survivor runs again on a fresh worker), it passed
      there or that run could not be made. Run again on a quieter host, or raise `timeout`
      if the tests, or the mutant, are only slow.

    A mutant that needs a fresh boot is compared with one run with no mutant on a fresh
    boot of its own: killed if its test passed there, `unproven` if that timed out too.
    A script that reads the agent document finds an `unproven` mutant in `counts.unproven`
    and in `not_scored`, with a reason that starts "the timeout kill". The cost for each
    timeout kill is a run with no mutant, which the gate and release lanes already made as
    its control, and a second run of the mutant, so a mutant that loops takes its timeout
    twice; a run that writes the cache adds the confirmation.

  **What else can newly fail:**

  - A commit that changes only test support, config, `mix.exs`, `mix.lock`,
    `.juggernaut.exs` or `.gates.exs` now adds the core to the default `--changed` scope,
    so a gate can newly fail on such a commit, or stop with exit 2; no configuration
    changes (see "0.5 to 0.6: a change to test support, config or mix.exs widens
    `--changed`" below).
  - A weakened, deleted or renamed test now fails the default `--changed` gate on every
    run, not only the first. In 0.5.2 a run replaced what the coverage index knew of the
    test with what the weakened test covers, so running a failed gate again passed, and an
    `inner` run or a `mix juggernaut.check` first had the same effect. The index now keeps
    all a test was ever seen to cover. A gate that passed that way can fail: kill the
    survivors, or restore the test.
  - `mix juggernaut.check` exits 1, not 0, for a mutant it could not decide (`unproven` or
    `pending`). A script that took exit 0 for a kill was wrong on those; read `reason`,
    and check the mutant again when its worker died by a signal, or when its reason starts
    "the timeout kill".
  - A task stopped by SIGTERM (`docker stop`, a cancelled job, a service manager) exits 143,
    and by SIGQUIT 131; both were 0. Whatever stops `mix juggernaut.server` that way and
    reads its status now sees a failure: a systemd unit needs `SuccessExitStatus=143`.
  - `--output PATH` is emptied before the run, unless git tracks the file, so a script that
    reads it after a run that was killed finds an empty file and no longer the last result.
    Take that for a failure, never for a pass.
  - A gate run that reads the cache no longer counts a cached kill: it measures each one
    again by its normal job, its recorded killing test first, and its baseline runs every
    test a `--no-cache` run's would, the tests of the survivors it reuses included. So a
    change the cache cannot see (an environment variable, a file on disk) can now fail a
    cached gate, or stop it with exit 3, as it fails a run with no cache. It also costs
    more: only survivors are reused, so a cached gate whose results are mostly kills costs
    close to a `--no-cache` one. On the `stale_cache` fixture with a 3 s killing test: cold
    49.7 s, cached gate 40.3 s, `--no-cache` 46.3 s. A gate the cache answers whole now
    boots a pool. The edit loop (`--watch`, the inner lane) still reuses every cached
    result. A gate still assumes the tests share no state outside the VM between jobs (a
    file, a shared tmp dir): reused survivors' jobs do not run, so in a suite that shares
    such state the jobs around them can resolve otherwise than in a `--no-cache` run.
    Check such a suite with a `--no-cache` gate.

  **Do once, after the upgrade:**

  - Build a whole coverage index on the base: `mix juggernaut --full --max-mutants 1` (it
    exits 1, as incomplete). The index knows a test only when a `--full` run probed it,
    and the index 0.5.2 wrote does not say which did. Until you build one, each changed
    test is warned of (`test_followed_by_name`; not one added since the base) and followed
    by name too. If 0.5.2 already probed a weakened test, delete
    `_build/juggernaut/coverage` first. Build it again:
    - after a source file moved on the base, after a change to `paths`, `exclude`,
      `operators`, `raw_calls`, `skip_calls` or `ignore_prefixes`, and after an upgrade of
      Juggernaut: until then the changed tests it affects are warned of, or refused under
      `--require-index`;
    - regularly, for example for each release: an index does not know code that an
      unchanged test came to reach later, through source changes this checkout never
      probed, and a test weakened there is not followed to it.

    Nor is any test followed to code that runs only while the application starts, as in
    0.5.2; a `--core` run that holds that code, or a `--full` run, does catch it. See
    [the coverage index](configuration.md#the-coverage-index).
  - Run `mix juggernaut.install --agents` again: the `AGENTS.md` section and the agent
    skill both changed. They say what `invalid_mutants` lists and what the exit codes of
    `mix juggernaut.check` mean.
  - Deprecated, not breaking: a `mutare:ignore` comment honoured only because the default
    `ignore_prefixes` lists it now makes the run warn once (code
    `deprecated_ignore_prefix`), never an error, under `strict_ignores` either. 1.0 drops
    `mutare:ignore` from the default. Rename such comments to `juggernaut:ignore` with a
    reason, or set `ignore_prefixes: ["juggernaut:ignore", "mutare:ignore"]` to keep them
    and silence the warning.
  - `mix juggernaut.install` now writes the Ecto query macros by position (every
    position but 0), so the query passed to `where(base(shop), [o], ...)` is mutated as
    a piped one is. An existing `.juggernaut.exs` is kept; to take the new entries, copy
    the `raw_calls` of the configuration guide's [example](configuration.md#an-example).
    The whole entries an earlier installer wrote still work.

  **The rest:**

  - New, and off by default: `--require-index` (`require_index: true` in `.juggernaut.exs`)
    refuses a run with exit 2, instead of the warning, when no `--full` run probed any
    content of a changed test but the current one. Use it in CI once the whole index is
    restored there. 0.5.2 rejects the key, so add it in the same commit as the bump. The
    agent document lists the tests warned of in the new `scope.followed_by_name`, each with
    the file it was followed by, as does the `--format json` report.
  - A mutant whose function cannot be lifted, or one left when the file does not compile
    with every mutant off ("compile error outside its mutants"), is `unproven`, not
    `compile_error`: nothing showed that it does not compile.
  - `bisect` is now each function's budget, and the new optional `bisect_file` (default
    128) caps those compiles for a whole file. 0.5.2's budget was 32 for the whole file,
    so a file gets at least as many compiles as before. Past the cap, the file's mutants
    not yet proven are `unproven`, never dropped.
  - Each unproven mutant in `not_scored` and in a recorded run says why in `origin`:
    `build`, `signal` or `timeout`. Only `build` fails the rule `unproven`.
  - A commit that changes a data file, a document the code or the tests name, `mix.lock`,
    a file under `config/` or `priv/`, or a file under the test paths other than a test
    file, or a run under another `cache_env` value, compiles the project in the sandbox
    again from scratch before any mutant runs, in every lane. Expect that run's compile to
    take as long as the first one. It is what makes such a run right: before, code that
    read the value while compiling was tested as compiled from the old one.
  - A change to a protocol's implementations (a `defimpl` added, removed or moved) drops
    every cached result, and `summary.reused.miss.globals` says `protocol implementations
    changed`.
  - A document a test file names as a string (`"STANDARDS.md"`) now drops only the results
    of the tests of that file. One the code names still drops every result, since the code
    may read it where no result sees it (an application's `start/2` at boot), as does one a
    test helper or a file under test support names: name it in the tests that read it
    instead to keep the rest.

- **0.5.1 to 0.5.2:** no configuration changes, but a `raw_calls` entry without positions
  mutates more, and the result cache rests on more files, so expect fewer reused results,
  and one key can now stop a run. In detail:
  - A `raw_calls` entry without positions no longer hides what is piped into the call: list
    every Ecto macro in a piped chain, or upstream grammar is mutated. In 0.5.1
    `{Ecto.Query, :limit}` also kept every stage piped into `limit` as written, so
    `query |> where(...) |> limit(10)` mutated neither the `where` nor any ordinary code
    piped in before it. Now that code is mutated, so a gate can go from PASS to FAIL on
    survivors it never saw. When an earlier stage is an Ecto macro too (`where`,
    `order_by`, `select`), list it as well, or its query language is mutated, fails to
    compile and shows up as `unproven` or `compile_error` mutants (see the
    [configuration guide](configuration.md#what-to-mutate)). The guide's
    [example](configuration.md#an-example) lists the Ecto entries the installer now
    writes; copy them into an existing `.juggernaut.exs`. To keep the 0.5.1 behaviour for
    one call, list position 0: `{Ecto.Query, :limit, 2, [0, 1]}`.
  - If your `raw_calls` came from `mix juggernaut.install --from-mutare`, a route written
    `{M, :f, :raw}` became the whole entry `{M, :f}`, which now mutates what is piped into
    the call where Mutare did not. Run the conversion again, which notes each such route,
    and list positions from 0 where the call is piped into.
  - `bisect` is new and optional: the compile budget per file, 32 as before.
  - Every git-tracked file under `paths` that is not an `.ex` file is a cache input under
    the default `cache_inputs: :tracked`: data files a function reads, `.exs` files read
    with `Code.eval_file`, and EEx or HEEx templates compiled in with
    `@external_resource`. The cost: a commit that touches one drops the whole cache, so in
    a Phoenix project any commit that edits a `.heex` template under `lib/` reuses no
    cached result, as a change under `priv/` already did. Markdown under `lib/` counts too.
    A list of globs in `cache_inputs` narrows the inputs to the files your tests really
    read.
  - A path dependency inside the project's git repository (`{:shared, path: "../shared"}`
    in a monorepo) is a cache input: a change to any file git tracks in it but its
    documentation (root `*.md`, `docs/`, `.github/`) and its `test/` drops the cache, and
    an uncommitted change there keeps a gate run from writing it. A path dependency
    outside the repository is still in no key; a run that uses the cache now warns of
    each one (`path_dep_outside_repository`) and names it in `summary.reused.miss.unkeyed`.
    After changing one, run with `--lane release` and delete `_build/juggernaut/cache`
    (`--no-cache` does not refresh the cache). Juggernaut itself, as a path dependency on
    a read-only checkout, is not warned of: its code is in the config fingerprint, so a
    change to it drops the cache anyway.
  - A `cache_inputs` glob that leaves the git repository, or uses `..` after a wildcard,
    now stops a gate or inner-lane run in a git repository with exit 2 (category
    `config`). It was ignored before: its matches hashed the same whatever they held. Name
    files inside the repository instead. With `--no-cache`, in the release lane, or in a
    project without git (which never writes the cache) such a glob only warns
    (`cache_inputs_outside_repository`) and the run goes on.
  - Run `mix juggernaut.install --agents` again: the `AGENTS.md` section has a new comment
    under its start marker saying to keep your own text outside the markers. The installer
    now refuses, with exit 2 and the file left as it was, a section holding text it did not
    write (it used to delete that text), an edited copy of its own section, or a start
    marker with no end marker; it names the lines to move out or the lines the copy lacks.
    The agent skill is still written. A script that runs the installer should expect the 2.
  - With no coverage index (a fresh CI clone), a changed test under `test/<root>/` for a
    source root other than `lib` (`test/gates/config_test.exs` for
    `paths: ["lib", "gates"]`) now plans that root's file (`gates/config.ex`). It planned
    nothing before, so a gate that passed after a commit that only weakened such a test
    can now fail on the survivors it never saw.
  - A `core` pattern that names no source file (a typo such as `"lib/biling/**"`, or a
    module that was renamed) is now a warning in every run, on stderr and in every
    document (`summary.scope.unmatched_core` in the agent document). It was silent except
    under `--core`, so the code it meant was held to `changed`, not `core`. Fix or remove
    the pattern; the warning never stops a run, under `strict_ignores` either.
  - A run with more than one worker warns (code `tmp_dir`) when its jobs run a
    `@tag :tmp_dir` test: the workers share `tmp/`, so such tests can break each other and
    read as false kills or a flaky baseline. Run with `--workers 1`, or give each partition
    its own directory (see
    [Tests that write files](configuration.md#tests-that-write-files)).
  - A run that exits 3 on harness errors now says their kind in every document: the
    agent document's `summary.error` (`category`, `retry`), the `--format json` report's
    top-level `juggernaut` object, the stream's `run_finished.error`, and an `Error` line
    in the human, markdown and GitHub summaries. Nothing to change; a script can read the
    category instead of parsing stderr.
  - Juggernaut needs sourceror 1.12.3 or a later 1.x. A project locked to sourceror
    1.12.0 to 1.12.2 runs `mix deps.update juggernaut sourceror` once.
- **0.5.0 to 0.5.1:** no configuration changes.
- **0.4 to 0.5:** two defaults changed. `cache_inputs: :tracked` now leaves the
  documentation out of the cache inputs (the Markdown files at the root, `docs/**` and
  `.github/**`), so a docs-only commit keeps cached results: if a test reads one of those
  files, set `cache_inputs: :all_tracked`, the 0.4 default. `plan_limit` (default 5,000)
  is new: a plan of more mutants, such as most `--full` runs, stops with exit 2 before
  anything compiles, so a job that runs one on purpose needs `--size-ok` or a higher
  `plan_limit` (see the [configuration guide](configuration.md)). Run
  `mix juggernaut.install --agents` again to refresh the agent skill. The first run after
  the upgrade reuses no cached result; over a 0.4 cache, its `summary.reused.miss.globals`
  says the cache was written before 0.5.0. The gate's scope grew too: see below.
- **0.4.0 to 0.4.1:** no configuration changes.
- **0.3 to 0.4:** no configuration changes. `lasting_servers` is new and optional: list
  project servers whose state no later test reads, to stop the probe restarting workers
  for them (see the [configuration guide](configuration.md)).
- **0.2 to 0.3:** no configuration changes. Run `mix juggernaut.install --agents` again
  to refresh the agent skill (it works without Igniter now).
- **0.1 to 0.2:** no configuration changes. New keys (`spares`, `test_lanes`) have
  defaults. Run `mix juggernaut.install --agents` again to refresh the agent skill.
- **0.2 to 0.2.1:** no configuration changes. The first run rebuilds the sandbox once (its
  dependencies and the project), so it takes longer than the runs after it: sandboxes built
  before 0.2.1 compiled without the project config.

## 0.4 to 0.5: the gate's `--changed` scope now follows changed tests

In 0.4, `--changed` (the gate's default scope) mutated only the source files changed
since the base, so a commit that changed only tests planned no mutant and passed. In 0.5
it also mutates the functions each changed or deleted test file covered when it was last
probed (from the coverage index). With no index, as in a fresh CI clone, a changed test
file brings in its conventional source file whole (`test/a/b_test.exs` gives
`lib/a/b.ex`, and since 0.5.2 `test/gates/x_test.exs` gives `gates/x.ex` for a `gates`
path). A commit that weakens a test now reruns the code that test guarded.

So a 0.4 CI gate can newly fail, on a commit that touches only tests or on code nobody
edited. That failure is real: the code's tests do not kill those mutants now, and in 0.4
the gate never looked. To read it, in the agent or JSON document:

- `summary.scope` shows the scope (`kind: "changed"`, the `base`, the number of
  `files`); `summary.failures` names each rule that failed (`rule`, `file`, `score`,
  `threshold`), and `survivors` lists the mutants behind it, with file, line and the
  mutation.
- A file under `summary.score.files` that the commit did not edit came in through a
  changed test. Its survivors were already there, or the test change let them through.
- `mix juggernaut --dry-run` lists what the scope plans before anything runs.

To handle it, kill the survivors with tests (the right fix when the commit weakened a
test), or, for a survivor that cannot be killed, add an ignore comment with its reason.
To leave changed tests out for a while, run the gate with `--since <base>` instead: it
mutates only the clauses changed since the base (narrower than 0.4, which took changed
files whole) and nothing a changed test covers. Say so where the gate is defined: such a
gate misses a weakened test, which is what 0.5 catches.

In 0.5, a commit that changed only test support, `config/`, `.juggernaut.exs`,
`.gates.exs` or `mix.exs` still planned no mutants under `--changed`. Since 0.6 it adds
the core: see below.

## 0.5 to 0.6: a change to test support, config or mix.exs widens `--changed`

A change to a fake many tests rely on, to the config, `mix.exs`, `mix.lock` (a test
library bumped), `.juggernaut.exs` or `.gates.exs` can weaken any test, yet changes no
source or test file, so in 0.5 the default `--changed` scope planned no mutants for such
a commit and the gate passed on nothing. Since 0.6, when one of these files changed since
the base (committed or not), `--changed` also mutates the core (`core` in
`.juggernaut.exs`, as `--core` adds it). A warning on stderr names the files that widened
it, before anything else can stop the run, and the agent and JSON documents carry them in
`widened` (`{"by": [files], "core": true}`). The files are:

- `mix.exs`, `mix.lock`, `.juggernaut.exs` and `.gates.exs`;
- the config Mix loads: every file in the directory of the project's `config_path`
  (`config/` by default), and every file it imports with `import_config` a literal path,
  wherever it is;
- every file under the test paths that is not a `*_test.exs` file: test support,
  `test_helper.exs`, fixtures. With `test_paths: :project` (the default) these are the
  test paths `mix.exs` sets, `test` when it sets none.

No configuration changes. So a 0.5 gate can newly fail on such a commit, on core
survivors it never ran; that failure is real, as for a weakened test. It also takes
longer, by the core's mutants. A core pattern that names nothing stops the run with the
config error (exit 2) before anything widens, as in every scope since 0.6.0; under
`unmatched_core: :warn` it is left out here and warned of, where `--core` refuses it either
way. With an empty `core` (or, under `:warn`, one that names no file) nothing is added:
the run passes as before, but the warning (`not_widened`, and `"core": false` in
`widened`, a `Warning` row in the human summary) says to run `--full` to test such a
change. `--since` is never widened. The `--core` workaround documented with 0.5.2 is no
longer needed.

The widened plan meets the checks a `--core` run always met, so such a commit can now
stop with exit 2 where 0.5 passed on zero mutants:

- **`plan_limit`.** When the core has more mutants than `plan_limit`, the size guard
  refuses the plan. Pass `--size-ok` on such commits, or raise `plan_limit` in
  `.juggernaut.exs`.
- **Ignore comments in core files.** An ignore comment in a core file that is an error
  (an unclosed `# juggernaut:ignore-start[...]`, say), or under `strict_ignores` a
  warning (an unknown directive such as `# juggernaut:skip`), stops the run with
  `invalid ignore comments`. Such a comment already failed every `--core` run; fix it. To
  find them all at once, run `mix juggernaut --dry-run --core`.

Both errors come after the warning that names the files that widened the plan.

Some changes that can weaken every test still do not widen the plan; run `--core` on such
commits:

- test support outside the test paths, such as a `support/` directory that
  `elixirc_paths(:test)` compiles;
- config files read from outside the config directory other than through
  `import_config` of a literal path;
- fakes in a path dependency inside the repository (`{:fakes, path: "fakes", only:
  :test}`);
- data under `priv/` that tests read;
- config reached through a symlink: a config directory or imported config file
  that git names by its real path, not the configured one (`cfg -> config` with
  `config_path: "cfg/config.exs"`, or `config -> shared/cfg`).

## A path dependency on a read-only checkout

With a path dependency on a checkout mounted read-only (for example `path: "../juggernaut"`
mounted read-only into a container), the first compile after an upgrade can fail with
`could not touch "lib/juggernaut/...": read-only file system`. On an incremental build
Mix touches the dependency's changed source files, and it cannot do that on a read-only
mount. Rebuild the dependency whole, once per environment that has a build:

```sh
MIX_ENV=dev  mix deps.compile juggernaut --force
MIX_ENV=test mix deps.compile juggernaut --force
```

A Hex dependency, or a writable checkout, is not affected.

## Switching between a Hex, git and path dependency

Switching Juggernaut from a Hex dependency to a git one (or back) resolves its own
dependencies again, so `mix deps.get` can move them to their newest allowed versions
(`Upgraded: sourceror 1.12.4 => 1.13.0`): Hex unlocks the children of a dependency whose
lock entry changed. A path dependency is never in the lock, so its children move on every
`mix deps.get`. This is how Hex works, not a change Juggernaut asks for. To hold a version,
restore its lines in `mix.lock` after the switch, or pin it in your own `mix.exs`, and
use `mix deps.update` only for what you mean to move. Juggernaut needs sourceror 1.12.3 or a
later 1.x (since 0.5.2).
