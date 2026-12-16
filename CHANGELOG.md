# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0/).

## [Unreleased]

## [0.6.1] - 2026-12-16

### Added

- A run of the whole code base (`--full`, outside the inner lane) warns (code
  `unmatched_claim`) of triage claims whose mutant no longer exists or is left out by the
  config, and names them. No report mentioned such a claim before.
- `new_ignores_since` in the agent document's `summary`, and `new_ignores` and
  `new_ignores_since` in the `juggernaut` object of `--format json` (see Fixed). The 0.6.0
  contract allows new keys, and readers ignore keys they do not know; a copy of the 0.6.0
  schema pinned and used as a strict validator rejects them, and must be refreshed. It
  rejects `unfinished_run` and `index_moved_aside` too (see Fixed), new keys in objects
  the schema closes, though they appear only when a run was left unfinished or a coverage
  index was moved aside.

### Changed

- In an umbrella root, a run stopped by a `paths` entry that does not exist (the default
  `lib`) says that umbrella projects are not supported, and which settings let plain apps
  run from there: `paths` in `.juggernaut.exs` and `test_paths` in the root `mix.exs`. It
  stops with exit 2 as before, and a run that worked in an umbrella root still does.
- A `paths` entry that does not exist is named as the default when `.juggernaut.exs` does
  not set `paths` (`the default :paths entry "lib" does not exist`). The message named
  `.juggernaut.exs` also when there was none.
- A change in how many mutants one file has seldom makes the next run compile the files
  after it again: each file's mutants are numbered with room to grow.
- The coverage probe starts the test files that took longest when last probed first,
  and each worker takes the next file as soon as it is free. The files used to be dealt
  to the workers by name, so a slow file could wait behind others on its worker. On a
  project with one 6 s test file among 0.9 s ones and 4 workers, a later probe of every
  file, with the coverage index kept, took 7.83 s and now takes 6.01 s; a first probe,
  with no times recorded, goes by name and takes as long as before. With state the
  residue check cannot see (a private ETS table, a library process's state), which test
  the index credits with a site it reaches only through that state follows the order the
  files run in, which now follows each file's last probe time and, with several workers,
  which worker is free first.
- Each site a test runs during the coverage probe costs about 0.25 µs, where it cost
  7.3 µs: every hit also went to a hit counter that nothing created or read, and raised
  and rescued an error there. The counter is gone.

### Fixed

- A compile that never ends (a macro, or a function a module body calls, that does not
  return) no longer hangs the run. After 2 hours the compile is stopped and the run ends
  with exit 3 (category `compile`, no retry). Only the compile's own Elixir VM is ended: a
  program it started (`make`, `cargo`) goes on and is yours to stop.
- A mutant after an emoji or a combined character in a string on the same line (`"❤️"`,
  `"👨‍👩‍👧"`) is cut out of the right place. It started too early, its diff was wrong, and
  it mostly did not compile and was left out of the score. Such mutants are scored now, so
  a score can change, and one that survives can fail a gate that passed. After a name
  whose letters take several codepoints (Hindi, Thai), where mutants were mostly right,
  they still are, and more of them compile. Two kinds of mutant on such lines are left
  out, with a warning (code `unclear_column`) that names the line: one after both a name
  and an emoji of this kind whose place the text does not settle, and one whose text
  stands twice so close together that it may be the other. Text in parentheses or in
  brackets settles nothing: the `(a + 1)` of `f(a + 1)` is not the `a + 1` there, nor
  `(not a)` the `not a` of `f(not a)`, nor the `1` of `[1]` the list.
- `mix juggernaut.triage --list` shows a claim whose mutant no longer exists as
  `unmatched`, also when the config leaves the mutant out. It showed `applies`. To tell,
  it now reads `.juggernaut.exs`, so a config error ends it with exit 2.
- Planning a run is faster, most of all in long files with many strings: to find where a
  string ends, all the lines after it were read.
- The agent output guide, the README and the skill say that a survivor's `nearest_miss` is
  always `null` today. They told the reader to use it.
- After a run that was killed or crashed, the tasks that read the latest run (`survivors`,
  `explain`, `report`, `check`, `triage`, `profile`, `compare` and `advise`) used the run
  before it without a word, so its pass could be read as the killed run's. Each now says
  so on stderr and names both runs. The report page says it too, and so do the `markdown`
  and `github` output of `survivors`; the agent documents of `survivors`, `explain` and
  `check` and the `juggernaut` object of `check --format json` hold it as
  `unfinished_run`, a key that is there only then. Exit codes are as before. Runs of 0.6.0
  and older leave nothing to tell it by.
- A store restored with only `_build/juggernaut/coverage`, as CI restores the coverage
  index into an empty `_build`, has no `LAYOUT` file, so it was moved aside and the run
  started an empty store. The `changed` scope then followed no changed test through the
  index, only by name, saying of the move nothing but a `test_followed_by_name` warning
  that the index did not know the changed test, and a weakened test whose name maps to no
  source could pass. Such a store is now kept: when it holds only directories a run writes
  or rebuilds alone, each a real directory the run can write, `coverage/` holds only
  regular files (no links), and its index reads, its `LAYOUT` is written. Any other store
  is still moved aside, and when it held a coverage index the run now warns of it
  (`index_moved_aside`, with the index's new path) on stderr, in the stream and in a
  `Warning` line of the human, markdown and GitHub summaries; the agent document's `scope`
  and the `--format json` report's `juggernaut` object hold it as `index_moved_aside`, a
  key that is there only then. `mix juggernaut.server`, and a `--watch` that starts its
  own server, warn of it as they start, `mix juggernaut.server --status` names it, and the
  server's runs say it too until one has.
- Where neither `/proc` nor `kill` can say whether a process is alive (a Windows host), a
  checkout lock left by another run on the same host is now refused with a message that
  names `--force-unlock`, instead of ending in an internal error. The exit code is 3
  either way.
- `new_ignores` names the ignore comments that are new. It was always empty, so an ignore
  comment could raise a score and no report said so. A `--changed` or `--since` run
  compares with its base, any other run with the latest `--full` run (a `--files` run also
  with the last run of the same command). A comment is named when it covers code, or
  operators, that no comment covered then: one written since, one moved or widened, and
  one whose code was edited. The comments are compared, not the mutants, so a new `-file`
  comment is named by a `--since` run too. `new_ignores_since` (see Added) says which
  commit they were compared with, and is `null` when they were not compared, so an empty
  list is not read as "none new". Not compared even then: a comment that a change to
  `ignore_prefixes` turned on, one in a planned file git ignores, and under `--since` one
  widened only by a deletion. The human and markdown summaries and the HTML report show
  them, and `--format github` puts a `::notice` at each new comment. No exit code changes:
  a comparison that fails (git cannot show a file) leaves `new_ignores_since` null with a
  `new_ignores_not_compared` warning, and a compared version that is not valid UTF-8
  counts as having no comments, so each comment of that file is named.
- "the baseline drifts on a fresh worker" now names the test files that may leave the
  state behind: the shard's test modules run again one at a time on a fresh worker. A
  module is said to have left it ("test/x_test.exs (XTest) left it: registered names
  drifted: added [:x], ...") only when no test of it fails alone that passed in the
  shard and it adds a name the shard's drift added. Every other such module that leaves
  state of the same kind (a name of the same kind when the shard added names, else the
  same kind, such as "processes grew") is listed as a candidate: "a candidate, run alone
  with its tests passing, left state of the same kind: ...", or "3 candidates, each ...:
  <file>: <drift> -- <file>: <drift> -- ...", the first 5 with what they left and then
  "and N more: <files>". A named module with a test failing alone as it did in the shard
  says so, also among the N more ("<file>, a test of it failing alone as in the shard"),
  and a candidate list with such a module then says "run alone with no test failing that
  passed in the shard". With neither, the message says that no module, run alone with no
  test failing that passed in the shard, left the same state. It used to name only the
  shard's modules. Still exit 3.
- A boot-lane control whose worker is killed by a signal (SIGKILL from the OOM killer, a
  SIGTERM) now fails naming the signal: "the control's worker died by SIGKILL: …", a
  harness error of category `control` that a retry can help, exit 3. It gave a harness
  error whose reason was a raw `FunctionClauseError` (category `control`, or
  `harness_error` for a kill's own control), which no retry was offered for.

## [0.6.0] - 2026-12-16

Most of these changes close a way for a run to pass when it should fail, so a project that
passed on 0.5.2 can now fail. Three of them are breaking (see Changed): a `core` pattern
that names no file stops the run, a core file with a mutant the build left `unproven` fails
the gate, and a kill that rests only on a timeout counts only when it repeats. The first
two have a setting that keeps 0.5.2's behaviour. The
[upgrading guide](guides/upgrading.md) says what can newly fail and what to do once.

### Added

- `mix juggernaut --fail-on-empty` fails (exit 1) a run that measured nothing: one that
  scored no mutant (rule `empty`), each core file planned whole that scored no mutant
  (rule `empty` with the file), and a `--changed` or `--since` run that compared HEAD with
  itself: its base is HEAD and nothing is changed or untracked in the working tree (rule
  `base`); an untracked file counts only when the scope looks at it (one it plans, or for
  `--changed` one that widens it), so a stray scratch file does not hide `base`.
  Uncommitted work on the base branch is measured, so it is not `base`. Use it
  where a gate must test something, such as a release run: add it to the release command
  (`mix juggernaut --lane release --core --fail-on-empty`). It is off by default in every
  lane, the release lane included, because on by default it would fail a release run that
  passes on 0.5.2 when the core holds a file of only structs, and that would be a breaking
  change.
- Every run names the core files it planned whole that scored no mutant (warning
  `unscored_core`): a file of code Juggernaut does not mutate, such as a struct, or whose
  every mutant was ignored, equivalent, not compiled or unproven. Its core score of 100%
  measured no test, so a core made only of such files passed unseen. Every document names
  them too: `scope.unscored_core` in the agent document, `juggernaut.unscored_core` in the
  `--format json` report, and a `Warning` row in the human and markdown summaries.
- Every run warns (code `unused_exclude`) of an `exclude` glob that excludes no `.ex`
  file under `paths`. It is only a warning: such a glob leaves nothing out, but holds no
  code to the wrong threshold.
- `unmatched_core: :warn` in `.juggernaut.exs` keeps the 0.5.2 behaviour of a `core`
  pattern that names no source file: a warning, and the run goes on.
- The agent output guide ends with a JSON Schema of the documents agents read: the run,
  error, plan (`--dry-run`), check and explain documents, each event of the stream, a
  line of a recorded run's `mutants.ndjson` and Juggernaut's objects in the
  `--format json` report. Juggernaut's tests check each of them, from fixture runs and
  from real runs of example projects, and the guide's own examples, against it, so a
  field changes only on purpose. The guide names the few objects that take any key, and
  the documents with no schema yet (`survivors`, `history`, `profile`, `compare`,
  `advise`).
- The agent output guide has a table of what each status means in every document: its
  mutation-testing-elements status in `--format json`, and whether it is scored.
- An `unproven` configuration key (`:fail` by default, or `:warn`) decides what a mutant
  left `unproven` by the build does to the gate; see Changed. `:warn` keeps the 0.5.2
  verdicts.
- An unproven mutant says why it was not decided, in a new `origin` field: `build` (the
  build never proved it compiles, so it never ran), `signal` (its worker died by a signal
  from outside twice) or `timeout` (the timeout kill did not repeat when confirmed). The
  rule `unproven` judges only those of origin `build`; the others ran, and are judged by
  the rule `incomplete`. The field is in the agent document's `not_scored` (`null` for
  any other status), in `mix juggernaut.explain`, in each mutant's `juggernaut` object in
  `--format json`, in the HTML report and in a recorded run's `mutants.ndjson`; a run
  recorded before 0.6.0 reads `signal` for an unproven result with deaths by signal, else
  `build`.
- A `bisect_file` configuration key (default 128) caps poison isolation's bisect compiles
  for a whole file. `bisect` is a budget per function, so a file of many functions whose
  mutants do not compile could spend `bisect` compiles on each of them; past the cap, the
  file's mutants not yet proven are `unproven`, never dropped, with a reason naming the
  file's budget. 128 is four times the budget 0.5.2 gave a whole file.
- A `cache_env` key names the environment variables cached results rest on
  (`cache_env: ["FEATURE_LIMIT"]`). A change to one's value, or setting or unsetting it,
  drops every cached result, and the run says so in `summary.reused.miss.globals`
  (`environment variables changed: FEATURE_LIMIT`). Before, the same commit run under
  another value reused the old results: 100% where a fresh run gave 83.3%. Values are
  never printed or stored; the cache keeps a short hash of each, so leave secrets out.
  The default, `[]`, keeps the cache as before. A change to one also makes the sandbox
  compile the project again, so code that reads it while compiling is never tested as it
  was compiled under the old value.
- `Juggernaut.cache_inputs/1` lists what the project's cached results rest on besides
  its code and its tests: the data files, the `cache_env` names and the path
  dependencies no key covers. A project's test can assert that a file its tests read
  is among them (`assert "STANDARDS.md" in Juggernaut.cache_inputs(request).files`)
  instead of calling the internal `Juggernaut.Engine.Reuse.data_files/2`. Called from the
  project's own tests, it lists the project's path dependencies as a run keys them.
- `invalid_mutants`, in the agent document and at `juggernaut.invalid_mutants` in
  `--format json`: every mutant the build could not include (`compile_error`), with its
  `id`, `file`, `line`, `function`, `operator`, `variant`, `original`, `replacement`,
  `cause` and `reason`. Each one is still in `not_scored` and in the JSON report's
  `files` as `CompileError`, as before. Its `cause` is `rejected` when the compiler
  rejected it: the human and markdown summaries have a `Warning` naming each `file:line
  operator`, `--format github` puts a `::warning` at each, and every format says so on
  stderr. Inside a macro's own language, such as an Ecto query, it means the macro
  belongs in `raw_calls`; in plain Elixir it is a mutator bug, so please report it. The
  agent section `mix juggernaut.install` writes says the same. It is `limit` when the
  build cannot include it by design (in a macro body, say): the human, markdown and GitHub
  summaries and stderr say so in one `Note`. Neither changes the exit code.
- A changed test file the coverage index does not know, as in a fresh clone, is followed
  by name (its conventional source file, whole, or nothing when no source file has its
  name), and the run now says so: a `test_followed_by_name` warning for each such test on
  stderr, in the stream and in the `--dry-run` plan, and the tests with what they were
  followed by in `scope.followed_by_name` of the agent document, the `--format json`
  report's `juggernaut` object and a `Warning` line of the human, markdown and GitHub
  summaries. It was silent, so a gate that followed a weakened test by a guess, or not at
  all, looked the same as one that followed what the test ran. A test file added since the
  base is followed by name with no warning: a new test cannot have weakened anything.
- `mix juggernaut --require-index`, and `require_index: true` in `.juggernaut.exs`, refuse
  such a test when it existed at the base and no `--full` run probed any content of it but
  the current one (what it covered is lost): the run is a usage error (exit 2) naming the
  test files and the command that builds a whole index, and never falls back to the name.
  A test added since the base had no coverage to lose, so it is still followed by name,
  never refused, and a pull request that adds tests passes. A renamed test whose old path
  the index has seen is followed by that path, with no warning.
  `--no-require-index` turns the option off for one run. `--since` follows no tests, so it
  is unaffected. The option is off by default. The flag leaves the result cache alone;
  setting the key edits `.juggernaut.exs`, which drops it, as any edit to that file does.

### Changed

- **Breaking:** a core file with a mutant the build left `unproven` now fails the gate,
  under a new rule `unproven` (exit 1). In 0.5.2 such a mutant was only counted and
  warned of, so a core file could pass at 100% while code in it was never tested. To keep
  the 0.5.2 verdicts, add `unproven: :warn` to `.juggernaut.exs`; better, list the macro
  whose language is mutated in `raw_calls`. Mutants left unproven by a worker's deaths by
  signal are judged as before, by the rule `incomplete`. The inner lane and `--fail-fast`
  still run every mutant: they stop only on the results of mutants that ran, and the rule
  `unproven` fails the run at the end. Every summary (human, Markdown,
  agent) now shows the unproven count, even when it is 0. See the upgrading guide.
- **Breaking:** a `core` pattern that names no `.ex` file under `paths` (less `exclude`),
  such as the typo `"lib/biling/**"`, now stops every run with exit 2 (category
  `config`, the patterns in the error's `patterns`), in every lane and scope. It was a
  warning, and the code it meant was held to the `changed` threshold, not the core one.
  The patterns are checked against the project's files, not the files the scope selects,
  so a run with an empty diff still passes. Set `unmatched_core: :warn` to keep the
  warning; see the [upgrading guide](guides/upgrading.md).
- **Breaking:** a kill that rests only on a timeout (ExUnit's per-test timeout, or the
  job's deadline) counts only when it repeats, so a run that passed on 0.5.2 can now fail,
  and no setting keeps 0.5.2's verdict. In every lane, the mutant's tests run once with
  no mutant, on the same worker, and then the mutant runs again with the same limits:
  - It passes: it `survived`, and the gate fails if its score is then too low. Running
    again does not help; write a test that kills it.
  - A test fails another way: that kills it.
  - It times out again, on a test that passed there with no mutant: it is killed.
  - Nothing can show whether the mutant or the project is slow, usually because the tests
    time out with no mutant too, twice: it is `unproven` (origin `timeout`).

  A mutant that needs a fresh boot is compared with one run with no mutant on a fresh boot
  of its own: it is killed if its test passed there, `unproven` if that timed out too.
  A run that writes the cache then also confirms a kill by the per-test timeout, once,
  with twice the limits: one that passes there, or cannot run, is `unproven` too, and is
  not cached. Two kinds of kill get no such confirmation: one of a mutant that needs a
  fresh boot, and one found when a core survivor runs again on a fresh worker. A mutant
  left `unproven` this way makes the run `incomplete` (exit 1) when the gate would fail
  with it counted as survived: run again on a quieter host, or raise `timeout`. Each
  reason says which it was. The cost for each timeout kill is a run with no mutant (the
  gate and release lanes already made one, as its control) and a second run of the mutant,
  so a mutant that loops takes its timeout twice; a run that writes the cache adds the
  confirmation. See the [upgrading guide](guides/upgrading.md).
- A mutant whose function cannot be lifted, and the mutants of a file that does not
  compile with every mutant off ("compile error outside its mutants"), are `unproven`, no
  longer `compile_error`: nothing showed that they do not compile.
- The compile budget of poison isolation, `bisect`, is per function, not per file. A
  function whose mutants do not compile (a mutated Ecto query, say) can no longer use up
  the budget of the other functions in its file: their mutants are still compiled and
  run, where 0.5.x left them `unproven`. In the reported case all 22 mutants of an
  ordinary function were lost to three queries beside it. A mutant left unproven by the
  budget names its function in the reason. A file with many such functions takes longer
  to build; list the macro in `raw_calls` to avoid that.
- The grammar of `Ecto.Query`'s macros is no longer offered as mutation sites: a
  binding (`o in "orders"`), a binding list (`[o]`), a join's qualifier, and the keys of
  `from/2`'s clauses, a join's options, an ordering (`asc:`, `desc:`) and an update.
  None of those mutants compiled, so they were compile errors, or unproven when finding
  them used up the compile budget. The expressions inside a query are still mutated
  when its macro is not in `raw_calls`, so a project without Ecto `raw_calls` sees fewer
  mutants that never ran and a truer score.
- Inside an Ecto query, a fragment's SQL (`fragment("lower(?)", o.name)`) and the unit of
  `ago`, `from_now`, `datetime_add` and `date_add` (`"day"`) are no longer offered as
  mutation sites: Ecto checks both when it compiles the query, so those mutants never
  compiled. The fragment's values and the counts are still mutated, and so is a project
  function of the same name under a `^` pin or in the queryable a macro is given
  (`where(fragment(x), [o], ...)`), which Ecto runs as Elixir.
- `mix juggernaut.install` writes each Ecto query macro by position for an `ecto_sql`
  project, every position but 0, the query the macro is given, as the configuration
  guide's example now does. The code that builds a query is mutated whether it is piped
  in or written in the brackets (`where(base(shop), [o], o.paid)`), where a whole entry
  kept it as written. An existing `.juggernaut.exs` is kept as it is.
- A run on a pool of `mix juggernaut.server` reused from an earlier request no longer
  writes the cache, nor the coverage index (in the gate or inner lane it reads it; the
  release lane and `--no-cache` read nothing): every such run, in any lane, on a dirty
  tree and with `--no-cache` too, says `a warm run does not write the cache` in
  `cache_written`. A warm worker can still measure on state from its start that no reload
  sees (known cases include a module moved to another file with its code unchanged, an
  edit to a persisted attribute, project code that `config/runtime.exs` calls, and a
  document a `doctest_file` wildcard newly matches), and a cached result from it would
  then be reused by every later run, cold ones included. A warm verdict is for the edit
  loop: before any verdict run (the gate, the release lane before a tag, `--no-cache`),
  stop the server with `mix juggernaut.server --stop`, or take the verdict from CI. The
  run that boots the pool writes as a cold run does. `mix help juggernaut`, the skill and
  the `AGENTS.md` section `mix juggernaut.install --agents` writes say so too; after a
  change to a file read while compiling, the skill no longer points to the release lane
  alone, which measures on the old sandbox build, but says to stop the server and delete
  `_build/juggernaut/sandbox` and `_build/juggernaut/coverage` first.
- A gate run no longer counts a kill the cache gives: each cached kill's mutant is
  measured again by its normal job, in this run's build and in the normal queue, with
  its recorded killing test run first, as a run whose history named that test would.
  Its result is a fresh result like any other, and is written to the cache again. And a
  gate's baseline is now a `--no-cache` run's: it runs the tests of the survivors it
  reuses too, so a test that fails under a change the cache does not see (an environment
  variable, a file on disk) stops the gate with exit 3, as it stops a run with no cache.
  So every kill a gate counts was measured in this build by the job a `--no-cache` run
  whose history named the same killers would run, after the same baseline, with one
  exception that predates 0.6.0 and has a fix planned: a gate that may write the cache
  traces each mutant-on run's calls, which slows call-heavy code against a deadline
  taken from untraced baseline durations, and a run past its deadline is never run
  again, so a mutant that only slows code can be killed by its deadline there and
  survive a `--no-cache` run. To check, use `--no-cache`, the release lane, or
  `timeouts: :survived`. Survivors are still
  reused as they are, and their jobs do not run; `no_coverage` results are never cached.
  A reused survivor can only lower the score, provided the tests share no state outside
  the VM between jobs (files, a shared tmp dir): in a suite that does, the jobs around a
  reused survivor's can resolve otherwise than in a `--no-cache` run, which runs that
  job, so check such a suite with a `--no-cache` gate. This predates 0.6.0. The release
  lane reads no cache. A gate the cache answered whole used to boot no pool; one that
  reuses any result now boots one, to run the baseline and the cached kills' jobs. The
  run's summary says what was done (`reused.verify` in `--format agent`, `run.json` and
  the json stream: `remeasured`, every cached kill, and of those `verified`, killed
  again, `failed` and `errors`), and each kill again is marked `verified` in the json
  stream. The live `cache: N results reused` line and the stream's `reuse` event now
  count only the results reused. The inner lane (`--watch`, the edit loop) still reuses
  cached kills.

### Deprecated

- `mutare:ignore` in the default `ignore_prefixes`. 1.0 drops it; until then a run that
  honours a `mutare:ignore` comment through the default warns once (code
  `deprecated_ignore_prefix`), naming the first five, and never fails for it. Rename such
  comments to `juggernaut:ignore` with a reason, or list `"mutare:ignore"` in
  `ignore_prefixes` to keep them.

### Fixed

- `mix juggernaut --output PATH` empties the file at PATH before it asks for the run, on a
  server too, and before each run of a `--watch`. Before, a run that was killed (`docker
  stop`, the OOM killer) left the previous run's document there, and a script that reads the
  file took its pass for this run's. An empty file, or none, now means that the run left no
  result, which is not a pass. A file that cannot be emptied is exit 3 before any work
  starts. A file that git tracks is left as it is, since emptying it would make a clean
  checkout look edited: do not commit the report. A symlink, a directory and a device are
  left too, and `--dry-run` empties nothing.
- A run attached to `mix juggernaut.server` that the server ended without a result (it was
  stopped, or the run crashed on it) gave exit 3 and one line on stderr at most: no error
  document on stdout in the `agent` and `json` formats, and nothing in `--output`, which
  kept the previous run's document. The same held for a refused token (exit 2), and a run
  refused by `refuse_env` or a bad config wrote no `--output` either. Each is now reported
  as it is without a server.
- A run that is stopped no longer exits 0, which means "gate passed". `docker stop`, a
  cancelled CI job, a service manager or `kill` sends SIGTERM, on which Erlang ends the VM
  with status 0, so a script that trusts the exit code took half a run for a pass. Every
  `mix juggernaut` task but the installer now exits 143 on SIGTERM and 131 on SIGQUIT, says
  on stderr that it was stopped, and releases the checkout lock, so a run in another
  container need not wait for it to go stale. This holds until the VM has ended, so a signal
  that comes just after a failed gate is not 0 either. The client of a server says whether
  it still waited for its run to start, or the server may still finish the run. On Windows,
  where signals cannot be trapped, nothing changes.
- The agent output guide's example run document lacked `scope.unmatched_core`, which
  every run document has.
- The configuration guide said that changing `plan_limit`, `bisect` or `unproven` keeps
  cached results, as 0.5.2's did for the first two. Those keys are not in the config
  fingerprint, but a tracked `.juggernaut.exs` is itself a cache input, so any edit of
  the file drops every cached result (`nothing reused: data files changed:
  .juggernaut.exs`). The guide now says so.
- The agent skill's row for exit 0 said a pass with an unproven mutant meant the project
  set `unproven: :warn`. That holds only for one the build left in a core file; the row
  now says what each `origin` means, and that the rule `incomplete` also covers mutants
  left unproven by a signal or a timeout.
- A cached result no longer outlives a change to code compiled into the code it rests
  on: a struct's defaults, a macro's body, a module attribute computed by a call to
  another module, what a `use` injects, or a file declared with `@external_resource`.
  Before, changing `defstruct limit: 10` to `limit: 5` kept every result of the code
  and tests that build the struct, and a cached run passed at 100% where a fresh run
  failed at 71.4%. Juggernaut now reads Mix's own graph of the project's files (`mix
  xref graph`) and traces what the test files compile in as they load. An unchanged or
  docs-only commit still finds every result in the cache. An edit to one function finds
  fewer than in 0.5.2: a result whose test compiles against code that reaches the
  edited file through a macro, a `use` or a call made while compiling now rests on that
  whole file. On Juggernaut itself, a one-function edit to `error.ex` found 61% to 79%
  of the results in the cache, where 0.5.2 found 99%. Of those, a gate run now reuses
  only the survivors and measures each kill again (see Changed). A file reached only
  through a struct or an import counts by its exports (its attributes, its struct and
  its function names), as Mix recompiles for them, so an edit inside one of its function
  bodies keeps the results of the code and tests that build its struct. Reading the graph
  costs about a second, only in runs that write the cache; a run that cannot read it
  writes nothing and says why in `summary.cache_written`.
- A cached result no longer outlives an edit to a function whose name is computed
  (`def unquote(name)(x)`), or to the struct of a nested module with no plain name
  (`defmodule __MODULE__.State`). The hashes it rests on left such code out, so a kill could
  be reused after the edit that undid it; 0.5.2 has this fault too. A triage or warm-safe
  claim on a function of a module with such code lapses once and must be made again. Every
  cached result is measured once more after the upgrade, as after any upgrade.
- A cached result no longer outlives a change that one part of a file compiles into
  another: the defaults of a nested struct (`%State{}`), a macro of the same file, a value
  another module of the file works out (`@limit Limits.max()`, `unquote(Limits.max())`), or
  a doc the code reads (`def help, do: @moduledoc`). Mix's graph, which has no edge from a
  file to itself, does not show these. Three kinds of edit drop more cached results than
  before. In a file that defines more than one module (`defimpl` and `defprotocol` count),
  any macro, a compile hook, an inlined function (also set by `Module.put_attribute/3`,
  piped or not, by `@compile @opts` or by `@compile Opts.fast()`) or code outside its
  module, every edit to its code drops the results of the tests that ran code of it.
  Adding, removing or moving a function does too; adding or removing a clause next to the
  others of its function, with no attribute between them, does not. In a module with a
  `use` (a schema, a LiveView, a GenServer), so does an edit to a doc, a spec or a type;
  when such a module is also part of what ran as the workers started (a GenServer the app
  starts, a schema a test builds as it loads), that edit drops every cached result. A
  comment or the layout never does.
- A cached result no longer outlives an edit to a doctest example. `doctest MyMod` builds
  its tests from `MyMod`'s docs as the test file compiles, yet a `@doc` is in no hash, so
  changing or removing an example kept a kill the new example no longer makes. Any change
  to `MyMod`'s file now drops the results of the tests of the file that doctests it. A
  doctested module is also part of what ran as the workers started, so a new function in
  it, a doc edit in one with a `use`, or any edit in one whose file counts whole or holds
  other modules measures every mutant again. 0.5.2 has this fault too.
- A cached result no longer outlives a function added to or removed from a file it ran code
  of (code can find one by name, as a LiveView finds `handle_params/3`), a function moved
  past an attribute or a decorator, or an edit to an inlined function (`@compile {:inline,
  ...}`), to a function `@on_load` runs, to an anonymous function made outside the job (also
  in a function `defoverridable` renamed), or to a default argument. 0.5.2 has these faults
  too.
- A cached result no longer outlives an edit to code that ran as the workers started: the
  application's `start/2`, a GenServer's `init/1`, a closure made then, code under `paths`
  that a `worker_setup` step (the test alias's `run priv/seeds.exs`) runs, or that the test
  helper or a test file runs as it loads, a value compiled into such code (`@limit
  Limits.initial()`, an `init/1` a `use` injects), and a function `@on_load` runs, with what
  it calls in other files.
  A module of the project that the test helper compiles again (`Mimic.copy/1`) counts as
  run, every function of it. What a test file runs as it loads, outside its tests (a call
  in its module body, an attribute set by a call or read through `Module.get_attribute/2`,
  a helper module of the file that such code may call, and a module of the file with a
  compile hook such as `@after_compile`), counts even when the cache
  answers every job and no worker starts. Such code runs in no job, yet every job sees what
  it did; 0.5.2 has this fault too. Only `test`, `property`, `describe`, `setup`,
  `setup_all`, `doctest` and `doctest_file` count as tests there: a library's test macro
  (Wallaby's `feature`, Mock's `test_with_mock`) counts as load code, so an edit to the
  body of such a test measures every mutant again. The cost: any edit to a file whose
  code ran at start measures every mutant again, unless it is inside a function of the
  file that did not run and the file does not count whole; a file that counts whole does on
  any edit to its code, and a file compiled into that code or one with an `@on_load`
  function on any change, a comment included. The modules a test file uses as it loads
  (a struct it builds as `%Cart{}`, a module it imports, a module it doctests) are
  among them, so a new field of such a struct, or a new function in a doctested module,
  does too. A module that a test starts or stops using as it loads (a new `doctest`,
  the first `%Cart{}` of an existing struct, a new import, or a new schema with its
  test) makes the run after the one that adds it measure every mutant again.
  `summary.reused.miss.globals` names the files (`the code that ran as the workers started
  changed: lib/my_app/application.ex`, `what the test files run as they load changed:
  test/my_app/setup_test.exs`).
  A run whose workers ran other code as they started writes its results alone, without the
  earlier ones, and the next run that misses says so in `miss.globals` (`the last run that
  wrote the cache started it over, ...`).
- The server's warm pool (`mix juggernaut.server`, `--watch`) boots a worker again when
  code that ran as it started changed, instead of loading the new code into it. A
  GenServer's state, or a term put at start, stayed as the old code made it, so the run
  measured mutants against the old start and could pass where a fresh run fails; with the
  cache on, those results were also kept for later runs. The server also starts a new pool
  when a file the start may read changes outside the code: a file under `priv/` (a table
  `init/1` loads, a script the test alias runs, a built asset git ignores), test data the
  test helper reads, a path dependency in the repository, or a `cache_env` value; such a
  file counts for the cache too. 0.5.2 has this fault too.
  An edit that adds or removes a mutant renumbers the mutants of the files after it in the
  run, so those files compile again: a worker boots again when one of them ran as it
  started or a test file was compiled against it, and the recycle reason then says
  `renumbered` (its source is unchanged).
- In the server's warm pool, a module of the project that the test helper loads from memory
  (`Mimic.copy/1`) was never loaded again when its code changed, so the run measured the
  old code and the cache kept its results. A worker now boots again once such a module's
  beam changes. 0.5.2 has this fault too.
- In the server's warm pool, a doc-only edit to a doctested module kept the doctests the
  workers built at start from the old examples, so a stale kill was measured and cached.
  A worker now boots again, instead of loading the new code, when a module that a test
  file was compiled against changes: any change to a doctested module, a macro, or a
  module called as the file compiles, docs included, and a code change to a module whose
  struct a test builds. 0.5.2 has this fault too.
- In the server's warm pool, a module added to `lib/` after the workers started was never
  counted in the results that ran it, as the workers kept the module list of their start:
  after an extract-module refactor, an edit to the new module reused kills it no longer
  gave, and a run could pass where a fresh one fails. A deleted module stayed loaded, so
  the run passed where a fresh one stops. A worker now boots again when the modules of an
  application of the project change. 0.5.2 has this fault too.
- A Markdown file a test file doctests with `doctest_file` on a path built as it loads
  (`for f <- Path.wildcard("docs/*.md"), do: doctest_file(f)`, or an attribute) is now an
  input of that file's results, so an edited example measures them again instead of
  reusing kills the old example gave. The names of the files, of any extension, in the
  directory of each file a test file reads as it compiles (each document it doctests, each
  `@external_resource`) count too, untracked, git-ignored and hidden files and
  subdirectories included, so a file added to or removed from that directory, as a
  wildcard over one or several extensions picks it up, measures them again instead of
  keeping survivors its examples would kill (the miss is reported as `code`); any other
  file added there, a crash dump included, does so too. A directory outside the project is
  not listed. Such a new document kills the core mutants at once, but no other
  mutant until the test file is probed again. A document a wildcard matches in a directory
  where the test file doctests none yet is still not seen, and a newly failing example is
  reported only after the test file is probed again (delete `_build/juggernaut/coverage`;
  `--full` probes it again only if no earlier whole run probed that content): until then a
  run may exit 0 or 1 where a fresh run exits 3. In the server's warm pool, a worker boots
  again when such a file, or an `@external_resource` of a test file, changes, as its tests
  were built from the old one. 0.5.2 has this fault too.
- A test file counts whole, so that any edit to it, a test included, measures every mutant
  again, when any module of it has a compile hook (`@on_load`, `@before_compile`,
  `@after_compile`, `@after_verify`, `@on_definition`, also set by
  `Module.put_attribute/3`), defines a macro, or defines a hook callback by its default
  name (`__after_compile__/2`, also by `defdelegate`); when it names `Module` other than
  in a direct call (`alias Module, as: M`, `m = Module`); when its modules `use`, `import`
  or `require` one another; and when the code it runs as it loads does not provably stay
  outside the file. That code, the names of its tests and `describe` blocks, what a setup
  is given, the options of a `defdelegate` and its `unquote` fragments included, is
  trusted only when every call in it goes to a module the file does not define and the
  compiled project, Elixir or OTP has, and it names no module or function of the file in
  any form; a call to a module or a function of the file, a module or a function of it
  named as data or captured (`{MyTest, :f}`, `Task.async(MyTest.A, :f, [])`,
  `&__MODULE__.f/1`, `&f/1`), an alias bound to two modules or to `__MODULE__`, an `alias`
  or a `require` given `as:` twice, a module no alias resolves or no build has, a call on
  a value (`mod.f()`, `f.()`, `apply/3`), a module or an atom made at run time
  (`String.to_atom/1`, `Module.concat/2`) or `Code.eval_string/1` counts the file whole. A
  field of a variable or an attribute (`c.n`, `@cfg.t`) is data. Before, such code (a
  sibling called in a test name, a case template named by an atom, a hook set through a
  computed `Module`, a `defdelegate` hook callback, a test module's function handed to
  `Enum.each/2`) kept the results, so a stale kill stood even on a cold run. Such files
  are rare: three of Juggernaut's 194 test files and one of its 35 fixture test files are
  such. 0.5.2 has this fault too.
- The code a test file runs as it loads now counts with its whole text, the parts of
  forms that run nothing else included: the names of tests and `describe` blocks, what a
  `setup` is given, the options of `use`, `import`, `alias`, `require` and `defdelegate`,
  and `unquote` fragments out of a `quote`. A literal or a variable there (`test "double
  #{n}"`) is no code. Before, an edit to a call in a test name or in an `unquote`
  (`test "x #{Application.put_env(...)}"`) kept every result. 0.5.2 has this fault too.
- A file that a test file's load code names as a string or reads
  (`File.read!("docs/limit.txt")`, a root `LIMIT.md`), from the root or the test file's
  directory, is now an input of every result, as the code reading it runs before any job,
  and so are the `@external_resource` files of a test file that runs load code. A miss
  names the changed file. A path is seen only when one plain string names it whole: a
  string literal (`"docs/limit.txt"`, `Path.join(__DIR__, "data/x.json")`), a `~s`, `~S`
  or `~c` sigil without interpolation, or one kept in a constant attribute the load code
  reads; a path built from parts (`Path.join("docs", "limit.txt")`) or by interpolation
  is not. A directory named that way rests on the names in it, but not the project root
  or a directory outside it, where files come and go that no test reads. A named file or
  directory that cannot be read (a root-owned directory of mode 700) is no error: whether
  it can be read is then its input. Before, a change to such a file kept the results of
  the jobs that did not run that test file, so a stale kill stood even on a cold run.
  0.5.2 has this fault too.
- A test or a function that reads a root Markdown file, or one under `docs/` or
  `.github/`, at run time no longer needs `cache_inputs: :tracked` widened to
  `:all_tracked`. Such a document, when a file under `paths` or the test paths names it
  as a string (`File.read!("STANDARDS.md")`), is now a cache input under `:tracked`. Named
  by a test file, it is an input of the results of that file's tests only: a commit that
  changes it drops those results, and the others are reused. Named by the code, a test
  helper or a file under test support, it is an input of every result, since the code may
  read it where no result sees it (an application's `start/2` at boot). Before, a commit
  that changed only `STANDARDS.md` reused the results of the test that reads it. A mention
  in a comment or a doc does not count, so docs-only commits still find everything in
  the cache.
- A protocol implementation added, removed or moved (a `defimpl` in a new file) drops the
  cached results and is named in `summary.reused.miss.globals` (`protocol implementations
  changed: Lim`). Before, the new implementation, linked when protocols are consolidated,
  was in no key, and a cached run passed where a fresh run failed.
- A run whose data files, named documents, `cache_env` values, `mix.lock`, `config/`,
  `priv/` or files under the test paths (but the tests) changed compiles the project in
  the sandbox again before any mutant runs. Mix does not
  recompile for a file read in a module body without `@external_resource`, an environment
  variable, or a config value read with `Application.compile_env/3`, so the run tested
  code compiled from the old value and cached results on it, and `--no-cache` gave the
  same stale verdict. After a `config/` change that `Application.compile_env/3` reads,
  the run stopped with exit 3 ("the sandbox compile raised: ... has a different value set
  for key :limit during runtime compared to compile time") until the sandbox was deleted;
  it now compiles again and runs.
- A commit that changes only test support, config, `mix.exs`, `mix.lock`,
  `.juggernaut.exs` or `.gates.exs` no longer passes the default `--changed` gate on zero
  mutants. Such a change can weaken any test without changing a source or test file, so
  the scope now adds the core, as `--core` would. A warning on stderr names the files that
  widened it, before any check can stop the run, and the agent and JSON documents carry
  them in `scope.widened`. Test support here is every file under the test paths that is
  not a `*_test.exs` file, `test_helper.exs` and fixtures included; config is the
  directory of the project's `config_path` and the files it imports with `import_config`.
  A core pattern that names nothing stops the run with the config error before anything
  widens, as in every scope; under `unmatched_core: :warn` it is left out and warned of.
  With no core file to add, the run passes as before, but the warning, `widened` and
  a `Warning` row in the human summary say to run `--full` instead. A gate can newly
  fail on such a commit, on core survivors it never ran, or stop with exit 2 where it
  passed on zero mutants before: when the core has more mutants than `plan_limit` (pass
  `--size-ok` or raise `plan_limit`), or when a core file has an ignore comment that
  is an error, or under `strict_ignores` a warning (fix it;
  `mix juggernaut --dry-run --core` finds them all).
  Support outside the test paths, path-dependency fakes, `priv/` data and config reached
  through a symlink still do not widen the plan (see the upgrading guide). This removes
  the known limit of 0.5.2, so its `--core` workaround is no longer needed.
- `test_paths: :project` (the default) now means the test paths the project's `mix.exs`
  sets, as documented, not always `test`. A project whose tests live elsewhere (`spec/`)
  got no coverage of its changed tests under `--changed` (they were not seen as tests),
  and a change to its test support did not widen the plan. A test path written `./test`
  is now the same as `test`.
- A kill's control that timed out on the fresh worker it moves to no longer makes a
  harness error at once. A fresh worker loads its dependencies' modules, and runs what
  they or the project set up on first use, as its first run calls them, so a test whose
  per-test timeout comes from warm runs can pass it there once (one of Juggernaut's own
  tests: 103 ms warm, about 320 ms in a fresh VM, and the release lane exited 3). Such a
  control now runs once more on that worker, warm; only a second failure is a harness
  error.
- A mutant that changes nothing is no longer scored killed because a test timed out the
  first time it ran on a worker. This affects a project whose code, or a library it
  uses, sets itself up the first time it is called, and takes longer over it than a test's
  timeout: the first test to call it on each worker timed out, the surviving mutant was
  counted as killed, and a run could pass when it should fail, in any lane. A run that
  wrote the cache kept the kill, and later runs reused it. Such a mutant now survives, as a
  timeout kill counts only when it repeats (see Changed). Known limits, both toward the
  safe side: a mutant of code that runs only once per VM, whose first run timed out, can be
  scored survived, since the run with no mutant has already done that work; and a mutant
  that really loops is `unproven` when the set-up times out twice with no mutant. Two gaps
  are left. A mutant that needs a fresh boot, and whose boot itself hangs, is still killed
  in the `inner` lane with no run to compare it with. And where such a set-up takes about
  as long as the timeout, chance can still count a surviving mutant as killed: the mutant
  comes out late, and the run with no mutant in time. This concerns a mutant that needs a
  fresh boot, and tests that leave something behind on every run, so that each run starts
  on a new worker, where no confirmation with twice the limits follows (see Changed). No
  kill cached by 0.5.2 is reused.
- A condition whose match binds a variable a later read needs is no longer replaced
  whole. `for e <- es, (c = Map.get(m, e, 0)) < 3, do: {e, c}` with the filter made
  `true` or `false` left `c` undefined, a mutant that does not compile; the same held
  for `if`, `unless`, `cond` and `with` conditions and for a connective's operand.
  Mutants that keep the match, such as `<` → `<=`, are still made, and so is a node
  whose bindings no later read needs: one that never leaves its `fn`, clause or `for`,
  or that is shadowed or rebound first. A bitstring segment's type (`binary` in
  `<<content::binary>> = x`) is not a binding, and a `for` over a bitstring of several
  segments (`for <<r::8, g::8 <- bin>>`) binds each of them for its body. A few
  shapes still give such a mutant, where the binding is read later: a match on the right
  of `and`, `or`, `&&` or `||` that rebinds the name; a match in one argument, element or
  operand that rebinds a name the one beside it reads (`{(c = 3), c}`, `max((c = 3), c)`,
  `(c = 3) + c`); a capture `&(...)` that rebinds the name; and a name read only in
  `quote`'s own options (`bind_quoted:`, `line:`). The build drops each one that does not
  compile and names it in `invalid_mutants` as `rejected`.
- A `for` written with a `do` block no longer has its option keys renamed: `for x <-
  xs, reduce: 0 do` became `juggernaut: 0`, and likewise `uniq:` and `into:`, which
  does not compile ("unsupported option :juggernaut given to for"), even when written
  in brackets (`[reduce: 0]`) or as tuples (`[{:reduce, 0}]`). The options' values
  are still mutated. Only the last clause before the `do` block is options, as `for`
  reads it: a keyword list before it is a filter, and is mutated as one.
- A `rescue` clause's `e in ArgumentError` is no longer mutated as a comparison: `e not
  in ArgumentError` is not a valid rescue clause, and `true` or `false` leaves `e`
  undefined, so neither compiled. `rescue_type` still narrows and drops the clause.
- A failed `--changed` gate no longer passes when it is run again. A run records what the
  changed test covers in the coverage index, in place of what the test covered before, so
  the next run followed a weakened test only to the code it still ran: a gate that had
  failed with exit 1 passed on the same commit. 0.5.2 has the bug too. It let through, with
  no warning:
  - a test weakened, deleted, or renamed and weakened, from the second gate on;
  - a weakened test on the first gate, when an `inner` run, a `mix juggernaut.check` of a
    mutant it no longer covers, or a run stopped by a failing test came before it;
  - a weakened test on the first gate, when an earlier gate had planned only another file
    the test covers: the index then knew the test for that file alone.

  The index now keeps every function a test was ever seen to cover, and the scope follows a
  changed test to all of them that still exist. A gate can newly fail on a commit it passed
  on a rerun, and a changed test can be followed to code it covered long ago; deleting
  `_build/juggernaut/coverage` starts again.
- An index that a run over some files built (`--core`, `--since`, `--files` or the default
  scope) no longer passes for one that knows what a test covers. A weakened test was
  followed to nothing in the other files, and the gate passed on zero mutants, even under
  `--require-index`. Only a `--full` run (outside the inner lane) knows a test whole now. A
  changed test whose content at the base none probed (but not one added since the base) is
  warned of on every run (`test_followed_by_name`) and followed by name too, as is one some
  of whose tests ExUnit excluded. `mix juggernaut --full --max-mutants 1` on the base
  builds a whole index (it exits 1, as incomplete). An index 0.5.2 wrote still reads, as
  one that is not whole.
- A whole index no longer goes stale in silence. When a source file was moved on the base
  after the index was built, or `.juggernaut.exs` gained a path there, a test weakened
  since was followed to nothing in that code, and the gate passed with no warning, even
  under `--require-index`. Such a test is now warned of, or refused, as one the index does
  not know, and the message names the file that is gone. The same goes for any change to
  `paths`, `exclude`, `operators`, `raw_calls`, `skip_calls` or `ignore_prefixes`, and for
  another version of Juggernaut, and the message says so: build the whole index again on
  the base after one. A branch that moves or deletes a source file itself, or changes those
  keys, is not refused.
- A `--full` run whose build left a mutant `unproven` no longer makes the coverage index
  whole: no probe sees which tests run such a mutant's code, so a test of it weakened later
  passed with no warning. The run says so and names the function (warning
  `index_not_whole`). List the macro that stops it in `raw_calls`, or ignore the mutant,
  and run it again.
- `mix juggernaut.check` exits 1 for a mutant it could not decide (`unproven` or
  `pending`), and its line says so and why. It exited 0, which reads as killed. A mutant
  that does not compile (`compile_error`) still exits 0, as the gate does not score it,
  but its line now says it was neither killed nor tested. The agent section and the skill
  that `mix juggernaut.install --agents` writes say what both codes mean.
- A large run no longer spends minutes re-reading files before its first mutant. Between
  starting its workers and the coverage probe, a run read and parsed each source file
  again for every mutant in it, on one core and with nothing printed. It now reads each
  file once, and the time is part of the `probe` phase, where it was in none before. On
  Juggernaut's own release run of about 18,000 mutants that gap was 12 minutes of 56.

## [0.5.2] - 2026-12-05

A patch release despite its Added entries: each addition fixes a wrong verdict (a wrong
PASS, or with `:tmp_dir` tests a false kill) and no configuration breaks, so projects on
`~> 0.5.1` get it.

Known limit: a commit that changes only `test/support`, `config/`, `.juggernaut.exs`,
`.gates.exs` or `mix.exs` plans no mutants under `--changed`; run `--core` on such
commits. The fix is planned for 0.6.0.

### Added

- An `unproven` mutant status: a mutant that was not decided, with the reason why: poison
  isolation's compile budget ran out before it was proven to compile or not, or its
  worker died by a signal twice (see Fixed). It is counted (`Mutants ... N unproven` in
  the run summary, `counts.unproven` in the agent and JSON summary), not scored, and fails
  no rule, though one left by deaths by signal can make the run incomplete (see Fixed).
- A `Deaths` line in the run summary, and `signal_deaths` in the agent and JSON summary,
  count the worker deaths by a signal while a mutant was on, by signal (`3 by signal with
  a mutant on (2 SIGKILL, 1 SIGSEGV)`). Many of them mean the workers ran short of memory
  or were stopped from outside.
- The `bisect` key sets poison isolation's compile budget per file (default 32, as
  before): the compiles spent finding the mutants of a file that do not compile, after which
  those not proven either way are `unproven`. The README and the configuration guide
  describe the budget. Changing it keeps cached results.
- Unproven mutants are shown wherever a run is read. The human summary has an `Unproven`
  row counting them per file, core files first. Every format ends such a run with a warning
  on stderr: the count, then each file with its count and one reason, core files named.
  The agent document lists them in `not_scored` with their reason, and the
  mutation-testing-elements report (`--format json`) gives them `Pending` with the reason as
  `statusReason`. The markdown format counts them per file under its table, and the
  dashboard's Mutants tile counts them with the other mutants not scored. The compile
  budget's reason now names the `bisect` key. The agent skill tells an agent that an
  unproven mutant in a core file means core code was never tested, even on a pass.
- A run with more than one worker warns when its jobs will run a `@tag :tmp_dir` test.
  Every worker runs in the same working directory, so such a test's `tmp/` is shared, and
  two workers running it at once break each other's files: false kills, or a flaky
  baseline (exit 3). A flaky baseline, or a run whose controls failed, with more than one
  worker now ends with a hint: run with `--workers 1`, or give each partition its own
  directory. The configuration guide's new "Tests that write files" section shows how,
  with `MIX_TEST_PARTITION`, which each worker has its own of.

### Changed

- `mix juggernaut.install` writes more Ecto `raw_calls` for a project that depends on
  `ecto_sql`: the query macros a pipe chains after `from` (`join`, `where`, `or_where`,
  `select`, `select_merge`, `order_by`, `group_by`, `having`, `or_having`, `distinct`,
  `preload`, `update`, `windows`, `dynamic`), besides `from`, `schema` and
  `embedded_schema`. The configuration guide's example and `mix help juggernaut.install`
  now list the same entries, so the installer, its help and the guide give one answer. An
  existing `.juggernaut.exs` is not changed.
- Juggernaut requires sourceror 1.12.3 or a later 1.x (`>= 1.12.3 and < 2.0.0`), not any
  1.12: 1.12.0 to 1.12.2 lack range fixes the mutators rely on. 1.13 is still allowed. The
  upgrading guide says why switching Juggernaut between a Hex, git and path dependency
  moves its dependencies to newer versions, and how to hold them.
- The documentation now names what a run cannot see. The configuration guide's new
  "What the cache does not see" section says a cached run reuses results after a change
  to compile-time code (a struct default, a macro, `@attr B.f()`, a `use`) or to an
  environment variable, and that `--lane release` gives a fresh verdict while deleting
  `_build/juggernaut/cache` drops the old results; `--no-cache` does not refresh them. The
  agent skill says the same. The README's new "What is never mutated" section lists the
  code no mutant reaches (functions a `for` or `if` defines, custom `def` macros,
  `__using__` quotes, `defguard`, struct and schema defaults, EEx, `~H`), so a core file
  of only such code passes with no mutant. The `timeouts` row says a kill only by timeout
  can differ between runs and that `timeouts: :survived` keeps it from flipping the
  verdict. The `env` row shows how to cap worker memory with `ERL_FLAGS` (`+hmax`) and
  says a list replaces the default, so its `MIX_TEST_PARTITION` entry must stay.
- `mix help juggernaut` and the README say that `--no-cache` changes nothing on the
  release lane, which never reads or writes the cache.
- The agent skill and the agent output guide say that `"status": "timeout"` appears only
  in the survivors list (under `timeouts: :survived`): the stream's `mutant` events and
  `mutants.ndjson` record such a mutant as `killed` with `kill_kind` `timeout`, and the
  JSON report as `Timeout`.

### Fixed

- Mutants that poison isolation gave up on when a file used up its compile budget (32
  compiles) are `unproven`, not `compile_error`. They were never shown not to compile, so
  untested code (an Ecto query's neighbours, say) no longer hides among real compile
  errors. They are still not scored.
- A worker killed by a signal while a mutant was on (the OOM killer, a CI timeout,
  `pkill`) no longer counts as a crash kill: the mutant runs once more on a fresh worker,
  and that verdict stands. If the worker dies by a signal again, a fault the VM raised on
  itself (`SIGSEGV`, `SIGABRT`, ...) is a crash kill whose reason names the signal, and a
  signal from outside (`SIGKILL`, `SIGTERM`, ...) leaves the mutant `unproven`. Before,
  killing every worker once turned a 57.1% FAIL into a 100.0% PASS. The run that died was
  already never cached, and a test now keeps it so; a retry that settles is a whole run on
  a fresh worker, so its result is cached as any. A worker now dies by `SIGTERM` instead of
  stopping cleanly, so a terminated worker is no longer mistaken for a mutant that halts.
  This changes one verdict: a mutant whose own memory use brings in the OOM killer was a
  crash kill and is now `unproven`, so its file's score can fall. To keep such a mutant
  killed, cap each test process's heap so the test fails before the VM is killed, with
  `env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}, {"ERL_FLAGS",
  "+hmax N +hmaxk true"}]` in `.juggernaut.exs` (`env` replaces its default, so keep the
  partition entry). Memory that runs out inside the VM (exit status 1, no signal) is
  still a crash kill.
- A control whose worker dies by a signal names the signal in its reason, and its error
  category is `control` with a retry that can help, instead of a flaky test that a retry
  will not fix.
- A run that passes only because mutants were left `unproven` by deaths by signal is now
  `incomplete` (exit 1) instead of passing: when a core or changed rule would fail with
  those mutants counted as survived, the summary lists that rule as an `incomplete`
  failure with the file and the score it would have (`incomplete: lib/a.ex would score
  50.0% if its mutants left unproven by deaths by signal had survived, threshold 100`).
  Before, killing every worker twice turned a 57.1% FAIL into a 100.0% PASS. A run that
  fails anyway still fails, and `--fail-fast` does not stop on these mutants.
- A `raw_calls` entry without positions, such as `{Ecto.Query, :limit}`, no longer hides
  the value piped into the call. Before, it kept every stage of the pipe before the call
  as written, so `xs |> Enum.map(...) |> limit(10)` offered no mutant for the `Enum.map`
  stage and a file of such code could pass with untested code in it. The piped value is
  position 0, as in Elixir: list 0 to keep it as written. Upgrading: list every Ecto macro
  in a piped chain, or upstream grammar is mutated; see the upgrading guide.
- `mix juggernaut.install --from-mutare` converts a Mutare `:raw` route with an arity, such
  as `{Ecto.Query, :where, 3, :raw}`, to an entry listing every position from 0, so the
  value piped into the call stays as written, as in Mutare. A `:raw` route without an
  arity still becomes a whole entry, which now mutates the piped value where Mutare did
  not, and the task prints a notice naming each such route. The documentation no longer
  says a whole entry is the same as Mutare's `:raw`.
- A change to a file under `paths` that is not a compiled Elixir source, such as a data
  file a function reads, an `.exs` file read with `Code.eval_file`, or an EEx or HEEx
  template compiled in with `@external_resource`, now drops cached results. Before, such
  a commit reused the old verdicts, so a run could pass on results the changed file would
  have failed. Under `paths`, only the `.ex` files, which Mix compiles, are left out of
  the data files (the default `cache_inputs: :tracked` also leaves out the test paths,
  the triage file and the documentation). The cost: a commit that changes a template
  drops the whole cache, as a change under `priv/` does.
- A change to a path dependency inside the project's git repository, such as
  `{:shared, path: "../shared"}` in a monorepo, now drops cached results, and an
  uncommitted change to one keeps a gate run from writing the cache. Before, such a
  dependency was in no cache key, so a run reused results its old code made. Every file
  git tracks in it counts, whatever `cache_inputs` says (its `src/*.erl` and its data
  files too), except its documentation (the Markdown files at its root, `docs/`,
  `.github/`) and its `test/`. Git finds the dependency as it is on disk, through a
  symlink and whatever case `mix.exs` spells its path in. A path dependency outside the
  repository is still in no key, but no longer silently: a run that uses the cache warns
  of each one and names it in `summary.reused.miss.unkeyed` (and the human report). After
  changing one, run with `--lane release` and delete `_build/juggernaut/cache`:
  `--no-cache` neither reads nor refreshes the cache, so the next run that uses it would
  reuse the old results. Juggernaut itself, as a path dependency, is
  not one of them: its code is in the config fingerprint already.
- A `cache_inputs` glob that leaves the project but stays inside its git repository,
  such as `"../shared/lib/**/*"`, now hashes the files it matches. Before, each match
  hashed as `missing` whatever it held, so changing it never dropped the cache. A glob
  that leaves the repository now stops a run that reads or writes the cache (the gate
  and inner lanes, in a git repository) with exit 2 (category `config`) instead of being
  ignored the same way, and so does one that uses `..` after a wildcard (such as
  `"{../../x,lib}/*.txt"`), since where it leads cannot be told before matching. A run
  that does not use the cache (`--no-cache`, the release lane, `cache: false`), or one
  without git, which never writes it, warns of such a glob and goes on. Only a glob's
  literal prefix, up to its first wildcard, is resolved from the project root.
- A warning about a whole file, such as `.juggernaut.exs`, names the file alone in the
  live output (`(.juggernaut.exs)`), not with an empty line number after a colon.
- With no coverage index (a fresh CI clone), a changed test under a test dir that mirrors
  a source root by its name, such as `test/gates/config_test.exs` for the `gates` path,
  now brings in that root's file (`gates/config.ex`). Before, it was looked for at
  `gates/gates/config.ex` and `lib/gates/config.ex`, found nowhere and dropped, so a
  commit that only weakened such a test planned none of the code it guarded and passed.
- `mix juggernaut.install --agents` no longer deletes a project's own text in `AGENTS.md`.
  It replaced everything between `<!-- juggernaut:start -->` and `<!-- juggernaut:end -->`,
  so a section a project had written inside the markers was lost without a word, and with
  no end marker it removed everything to the end of the file. Now it replaces only a
  section Juggernaut wrote (this release's or an earlier one's). Any other text between
  the markers, or a start marker with no end marker, leaves the file as it was, and the
  task prints the lines to move outside the markers, still writes the agent skill, and
  exits 2, with or without Igniter (under `mix igniter.install`, a task queued after the
  writes fails, so that run exits non-zero too). An edited copy of Juggernaut's own
  section, with lines removed or reordered, is left alone too, and the task names the
  lines it lacks, which a refresh would put back. The section now says, in a comment under
  its start marker, to keep your own text outside it.
- The release command that the `AGENTS.md` section, the agent skill and the README give
  is now the scoped `mix juggernaut --lane release --core --since <last tag>` (the core
  plus the clauses changed since the tag), in all three. They gave
  `JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core` with no word of the
  difference; that wider form is still named, as the one that also catches a weakened
  test (it takes the changed files whole and the code changed tests cover). Run
  `mix juggernaut.install --agents` again to refresh the section and the skill.
- A run that finishes with harness errors (exit 3) now says what kind they were in its
  document, in every format, not only on stderr and in the agent document. Before, a
  `--format json` report kept with `--output` had no verdict, exit code or category, so a
  wrapper could not tell a cause to fix (`control`) from one a retry can clear (`pool`,
  `database`). The mutation-testing-elements report has a top-level `juggernaut` object
  (`run_id`, `verdict`, `exit_code`, `error`) and each `RuntimeError` mutant's
  `juggernaut` object a `category` and `retry`; the human summary and the GitHub summary
  annotation have an `Error` row, the markdown document an `**Error:**` line, and the
  stream's `run_finished` event an `error` field.
- A score that is exactly one decimal is shown as it is. From 125 scored mutants such a
  score was often shown 0.1 too low (3 of 125, 2.4%, as 2.3; 14 of 125, 11.2%, as
  11.1), because rounding down to one decimal floored the binary float just under it. The
  shown score is now computed in integers. Only the display changed: the rules always
  compared the exact score.
- A `core` pattern that names no source file, such as the typo `"lib/biling/**"`, is now
  a warning in every run, whatever its scope, on stderr and in the stream, and every
  document names such patterns: the agent document in `summary.scope.unmatched_core`, the
  `--format json` report in its top-level `juggernaut` object, and the human, markdown and
  GitHub summaries in a `Warning` line. Before, only `--core`
  noticed, so a typo held the code it meant to the `changed` threshold instead of the core
  one without a word. A full-scope run also warns of a `raw_calls` or `skip_calls` entry
  that matched no call, which it found but did not print. Neither warning stops a run,
  under `strict_ignores` either.
- When the base and `HEAD` share no commit, as in a shallow CI clone, the error now says
  "no common commit: is this a shallow clone?" and how to fetch the history. It ended
  with a blank reason (`cannot find the merge base of main and HEAD:  (name files ...`).
- The reason a worker is recycled for a survivor under `lasting_supervisors` now says the
  recheck is deliberate. It read like the drift that setting turns off ("processes under
  :kernel_safe_sup: 1 at boot, 3 now"). Now it names the lasting supervisor and says a
  survivor is rechecked on a fresh worker by design, as such state can spare a mutant,
  at one reboot per survivor. The configuration guide and the option's documentation say
  the same.
- The dry run's first line names both file counts, `4 files planned, 3 with mutants`. It
  said `4 files`, counting a file with no mutant (only comments, say), while the run's
  `summary.scope.files` counts only the files with mutants, so the two seemed to
  disagree. The `--dry-run` help, the README, the agent skill and the configuration
  guide now say the time estimate is a lower bound: drawn from recent runs of any lane,
  it leaves out the boot lane when those runs had none.
- The clauses of a keyword-form `with`, `case`, `cond`, `receive` or `try`, such as
  `else: (_ -> nil)`, are no longer mutated as a list literal. They parse as a list of
  `->` clauses, and the `list` family emptied them to `[]`, which is no clauses, so the
  function did not compile with that mutant switched in. Every other mutant of the
  function was then lost as `compile_error` too, untested code among them, and the
  search for the bad mutant spent the file's `bisect` budget. The block (`do ... else
  ... end`) form was not affected, nor were `if` and `unless`.

## [0.5.1] - 2026-12-02

### Fixed

- The typespecs of `Juggernaut.FileGuard` name its `:cwd` and `:mode` options, so Dialyzer
  no longer reports calls that pass them, such as the sandbox sync and the server, as
  calls that never return. Nothing changes at run time.
- The typespecs of `Juggernaut.Plan.Size.mutants/1` and `top_files/1` take a whole
  inventory, not a map holding only its mutants, so Dialyzer accepts
  `Juggernaut.View.DryRun.size/3` and the dry run that calls it.
- Dialyzer no longer reports `Juggernaut.CLI.ExitCode.halt/1` called with 1, 2 or 3 as a
  call that will not succeed.

## [0.5.0] - 2026-12-02

### Added

- A coverage probe that fails says why in its error's details: the `reason`
  (`tests_failed`, `harness_error`, `timeout`, `worker_down` or `worker_error`) and, for
  failing tests, `tests` (the failing tests) and `failures` (the first five, each with its
  failure message, cut at 2 000 characters), so an agent or a CI gate can read them from
  the agent and JSON error document. A `hint` says where those tests ran: in the sandbox, a
  copy of the project without `.git`, so a test that passes in the checkout but fails there
  (one that runs `git`, say) depends on something the copy lacks. The human format prints
  it after the error as `hint: ...`.
- Every error says what kind of failure it is and whether running the same command again
  can help: `category` and `retry` in the agent and JSON error document, and for an exit 3
  a `category: <category>; a retry can help` (or `will not help until the cause is fixed`)
  line on stderr. The categories are `lock`, `probe`, `baseline`, `pool`, `database`,
  `compile`, `sandbox`, `filesystem`, `server` and `internal` (exit 3), and `usage` and
  `config` (exit 2); the agent output guide lists when each is retryable. A database that
  ran out of connections is `database`, retryable, wherever it happened. A run that ends
  with harness errors has `summary.error` (`category`, `retry`, `message`; `null` for other
  runs), each `not_scored` entry its own `category` and `retry`, and `mix juggernaut.check`
  an `error` object of the same shape.
- The configuration guide says what becomes of the workers' test databases: each worker's
  partition gets one from the project's setup steps, and Juggernaut keeps them for the next
  run rather than dropping them. A throwaway checkout, such as a CI clone with a partition
  of its own, should drop them when it ends; the guide gives the command for PostgreSQL,
  which refuses to run without a partition and drops only that partition's databases.
- A coverage probe job that passes its deadline names the test that was running when it
  hit (`running` in the error's details, and in its message), or the test module when it
  hung outside its tests (in `setup_all` or `on_exit`). Before, the error named the test
  file only. The worker asks the stopped job's VM what it was running before it stops it.
- A failing test's own output (what it printed, as a command's message often is) goes with
  its failure: a probe or baseline error's `failures` entries carry `output`, the last 4 000
  bytes of what that test wrote, and the error message adds its first line (`it wrote:
  ...`). Output that bypasses the test's group leader, such as an OS command's own stderr
  (`System.cmd/3` without `stderr_to_stdout: true`), is not captured.
- `mix juggernaut --core` adds the decision core (`core` in `.juggernaut.exs`) to any
  scope, so a release run on the core plus the files changed since the last tag is one
  command: `JUGGERNAUT_BASE=v0.4.1 mix juggernaut --lane release --core`. A core glob adds
  its files whole; a module pattern adds the file that holds the module (only the core
  modules' functions when the file holds others too). An empty `core`, or a pattern that
  names no file under `paths`, is a usage error rather than a run that quietly added
  nothing. The agent document, the stream and `--dry-run` show `scope.core`.
- The default `--changed` scope also takes the functions that each test file changed
  since the base (edited or deleted) covered when it was last probed, from the coverage
  index, so a commit that only weakens a test runs again the code it guarded and the gate
  catches it; before, such a commit planned no mutant and passed. A test file the index
  does not know (a fresh clone has no index) gives its conventional source file whole
  (`test/a/b_test.exs` gives `lib/a/b.ex`). A gate that passed on 0.4 can therefore
  fail on a commit that changes only tests; the upgrading guide says how to read and
  handle that.
- `--since REF` combines with `--files` (or files given as arguments): only the clauses
  of those files changed since REF are mutated. Before, the two could not be combined, so
  a wrapper had to run the wider scope and filter the report.
- Every run says why its cache missed and what it wrote. `summary.reused.miss` gives
  `globals`, what changed since the cache was written when nothing was reused at all
  (such as `data files changed: personas/chief.md`), and `mutants`, the misses by reason
  (`new`, `code`, `tests`, `coverage`, `weakened`, `boot`). `summary.cache_written` gives
  `written`, `entries` and the `reason` nothing was written (the lane, `--no-cache`, the
  uncommitted files when the run started or by its end, no new result). The human summary
  has a `Cache` line with the same. A cache write also records what its inputs were, in
  `_build/juggernaut/cache/results/inputs.json`. The first run over a cache written by
  0.4, which kept no such record, says the cache predates 0.5.0 rather than that nothing
  has been cached.
- `docs/agent-guide-analysis.md`: how coding agents can use Juggernaut quickly without
  losing what mutation testing proves. It lists every lane, scope, flag and config key with
  what each costs and proves, and gives a cost model from recorded runs: 20 s to 2 min of
  fixed cost per run, then 50 ms to 25 s per mutant depending on how its tests are chosen.
  It sets out what to run after an edit, before a handover, at a merge and at a release,
  how to read each exit code and exit 3 message, and the anti-patterns, each with the
  incident that showed it. It also proposes wording for the release run, scoped to the
  decision core and the files changed since the last tag rather than the whole tree, and
  eight changes to Juggernaut.
- The agent skill can be installed with the GitHub CLI as well:
  `gh skill install holsee/juggernaut juggernaut` (gh 2.102 or later, a preview command)
  installs it for Claude Code, Copilot, Cursor, Codex and the other agents gh supports.
  The skill is now one file, `skills/juggernaut/SKILL.md`, that meets the Agent Skills
  specification and ships in the Hex package, and `mix juggernaut.install --agents` writes
  exactly that file. The README's "Use with an AI agent" section shows both ways.
- The boot-set guide and the agent skill explain what happens to a test that runs git
  under Juggernaut: the sandbox has no `.git`, so the test fails at the coverage probe
  (exit 3) when `_build` is a separate mount, as in most containers, or else reads the
  project's checkout instead of the sandbox. They show how to write such tests: pass the
  repository path in, set `GIT_CEILING_DIRECTORIES`, and set
  `GIT_DISCOVERY_ACROSS_FILESYSTEM` only where reading the checkout is the intent.

### Changed

- `--full` (or any scope) on a large tree no longer runs unbounded: a plan of more mutants
  than `plan_limit` (a new `.juggernaut.exs` key, default 5,000) is refused before
  anything compiles, with exit 2, the count, the five largest files and an estimate of the
  run's time from the run history. On 0.4 such a run started at once; a whole-tree run or
  CI job that plans more than 5,000 mutants now stops with exit 2 instead. `--size-ok`
  runs it anyway, as does `--max-mutants N` within the limit, and `plan_limit: :none`
  turns the guard off. Whole-tree plans of 19,901 to 31,877 mutants had run unbounded for
  an hour; the largest gate runs measured hold 1,665 to 3,193. `--dry-run` prints the same
  estimate (`size` in its agent document). `plan_limit` is not part of the config
  fingerprint, so changing it keeps cached results.
- `cache_inputs: :tracked`, the default, no longer counts the documentation: Markdown
  files at the project root (`CHANGELOG.md`, `README.md`, `AGENTS.md`), `docs/**` and
  `.github/**`. A commit that only adds a changelog line, as every user-facing commit
  does, no longer drops every cached result, and a modified doc no longer keeps a gate run
  from writing the cache. Markdown elsewhere, such as `personas/*.md`, still counts. If a
  test reads a root Markdown file or something under `docs/`, set
  `cache_inputs: :all_tracked`, the previous default.
- A run whose results all come from the cache boots no pool: it reads the test inventory
  and the boot set from the last runs at the same code, tests and config
  (`_build/juggernaut/coverage/warm.etf`), takes its selections from a coverage index
  that needs no probe, and looks the cache up before any worker starts. It has no
  `pool_boot` or `mutants` phase. On notbrain's decision core (3,225 mutants, 3,193
  cached) a rerun at the same commit took 11.6 s against 17.9 s, the 9.7 s pool boot gone.
  Any change to the code, the tests or the config, a cache miss or a boot-set mutant boots
  the pool as before.
- The agent skill and the `AGENTS.md` section that `mix juggernaut.install --agents`
  writes now keep runs fast without losing what they prove. Mutation is scoped to the
  decision core and what changed. Before a tag, the release run is the decision core plus
  the files changed since the last tag
  (`JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core`); `--full` is left to
  a person who asks for it. A run bigger than an edit is sized with `--dry-run` first, and
  a plan over `plan_limit` goes to a person rather than running with `--size-ok`. The
  skill explains what each run costs, which runs read and write the result cache, what
  drops it and how to read why a run missed it (`summary.reused.miss`,
  `summary.cache_written`), what each exit code means, what to do about each exit 3
  `category` and when to run it again (`retry`), where an exit 3 puts its message (the
  run document with verdict `error`, or an error document), that a capped run is never a
  pass, and what to report in a handover, with the `--output` file that holds the
  document even when the run ended in an error. The README and the agent output guide
  say the same in brief. Run `mix juggernaut.install --agents` again to get the new
  skill.
- For contributors: the parts of a run that live outside the controlling VM sit behind
  seams the tests can fake. The engine reaches the sandbox compile, the pool, the probe,
  the baseline and the jobs through `Juggernaut.Engine.Harness` (a request's `:harness`);
  a pool worker starts, calls and stops its VM through `Juggernaut.Pool.Vm` (the worker's
  `:vm` option); and the server runs each request kind's task through its `:tasks`
  option. With fakes in test support (`Juggernaut.FakeHarness`, `Juggernaut.FakeVm`,
  `Juggernaut.FakeServerTask`), the engine, the pool and its workers, the server, its
  client and `mix juggernaut.server` are tested in the test VM, so Juggernaut's own
  self-run can judge them; the fixture tests still run the real code end to end.
  Juggernaut's 0.5.0 release self-run (the decision core plus every clause changed since
  0.4.1, 7,556 mutants) scores the core 100 and every file it mutates 80 or more, with no
  harness error.
- For contributors: the self-run excludes `lib/juggernaut/peer/**`, the code that runs
  inside workers, which a worker loads from Juggernaut's own beams, so its mutants could
  never run. It also leaves out the tests that act on the environment a worker runs on
  (tagged `:harness`): the poison build tests, which compile metamutants into the test VM
  where a job's own mutant could fail them, and the sandbox guard's test against the real
  working directory, which a mutant of the guard would turn into a sync that empties the
  worker's sandbox; the guard is tested against a working directory given as an option.
  The lock tests take a heartbeat's age from the lock file's mtime, so they no longer fail
  when the clock crosses a second.

### Fixed

- A kill whose control failed (a harness error, category `control`) said only "test
  fails without the mutant" and the test, or "the job's tests" when the control never
  finished, so a flaky test could not be told from a slow one. The reason now says why
  (the first failure and what the test wrote, the deadline passed and the tests it was
  running, or how the worker died), and `control_failure` in `not_scored`, `check` and
  `explain`, and in the run record, gives the failing tests and their failures.
- A job that removes or rewrites files the workers boot from (`mix.exs`, `mix.lock`,
  `config/`, the sources, a test path's `test_helper.exs` and `support/`) no longer breaks
  the rest of the run. The sandbox is checked against its last sync before every worker
  boot and recycle and after every job: those files by the hash of their content, so a file
  changed in place is caught as well as one deleted, and the others by their presence.
  What differs is synced again from the project (with the build's metamutant sources),
  so a recycle inside the job that damaged the sandbox boots on it whole, and a boot that
  failed while the sandbox was put back under it boots once more. The job's mutant is a
  harness error that names it and the files (category `sandbox`), and the run goes on.
  Only when the same files go again after being put back, or cannot be put back, does
  the run stop, with the rest reported as not run. Before, every later worker boot failed
  and each remaining mutant was a harness error, "no worker left to run it", that named
  no cause. Any other file a test removes, such as a scratch directory's
  `test/tmp/.gitkeep`, is put back quietly and is no error, as in 0.4.1, and a directory a
  test replaced with a link out of the sandbox is made again, never written through.
  Nothing is kept beside the sandbox. Every file Juggernaut writes, links or deletes while
  it runs (the sync, the store, the cache, the lock, the sandbox's build) goes through one
  guard that refuses an empty or relative path, a path outside the directory the
  operation may touch or reached through a link, and the working directory or anything
  above it (category `sandbox`, naming the caller), so a mutant of Juggernaut's own code
  run by its tests cannot write into the sandbox every worker boots from. The agent skill
  and the agent output guide describe each `sandbox` case (git cannot list the files, a
  refused file operation, a job that removed or changed boot files) and list `sandbox`
  among the `not_scored` categories.
- With `--format agent` or `--format json`, an error (exit 2 or 3) was printed only as the
  JSON document on stdout, so a caller that kept stderr and dropped stdout, such as a CI
  gate that reads the report file instead, saw the exit code and nothing else. Every
  format now also prints `error: <message>` on stderr; stdout still holds the one
  document.
- `mix juggernaut --output PATH` wrote the file only when the run finished, so a run that
  ended in an error (exit 2 or 3) left the previous run's document there, or none, and a
  CI gate reading the file could not tell why it failed. The error is now written to PATH
  in the requested format: the error document in `agent` and `json`, an `::error`
  annotation in `github`, and the `error:` and `hint:` lines in `human` and `markdown`.
- A run that finished with harness errors (exit 3) said why only in the stdout document and
  `--output`, so a caller reading stderr saw exit 3 and nothing else, and the survivors of
  the same run were hidden behind it. Such a run now ends, in every format and with
  `--stream`, with stderr lines naming each mutant that hit a harness error with the first
  line of its reason (the first ten; `not_scored` in the agent document lists all), then
  the survivors' counts and whether the thresholds fail on them too.
- A run or check attached to `mix juggernaut.server` whose connection dropped printed only
  an `error:` line on stderr, with no error document on stdout in the agent and JSON
  formats and nothing in `--output`. It is now reported as every other error is: exit 3,
  category `server`, retryable. A watch prints it and keeps watching.
- `mix juggernaut.check` that ended in an infrastructure error (exit 3) named a `run_id` in
  the error's details, the id of a run it never records, so the id led nowhere. A check
  now reports the error as it happened; a run still names the run it recorded.

## [0.4.1] - 2026-11-28

The 0.4.0 package on Hex was built after the v0.4.0 tag, from the README refresh below, so it
already carried the logo, the two guides and the new README; 0.4.1 is the first tag that holds
them.

### Added

- A project logo: centred at the top of the README, and as the HexDocs sidebar logo and
  favicon.
- HexDocs guides for upgrading and for the boot set, seams and warm-safe declarations
  (moved from the README).
- For contributors: `mix dialyzer` (dialyxir, dev and test only), with Mix, ExUnit,
  `:tools`, Igniter, Credo and ExCrap in its PLT. It passes with no warnings: three specs
  that listed exact map keys now take what their callers pass, the server queue is built
  at run time rather than as a compile-time default, and two pieces of dead code are gone.
  Ten MapSet warnings, false positives of dialyzer's opaque checks on Elixir 1.20 and OTP
  29, are excused on the six functions that raise them.
- For contributors: CI on GitHub Actions (`.github/workflows/ci.yml`) runs the format
  check, `compile --warnings-as-errors`, `credo --strict`, dialyzer, the unit lane of the
  tests and `bin/check-without-igniter` in the dev image, on pushes to `main`, tags and
  pull requests. It does not yet run the rest of `mix gates` (the integration lane,
  coverage, CRAP and the self-run); that is to be reviewed and extended.
- The README lists what gets mutated: each of the 47 operator families, what it changes,
  with before and after examples.

### Changed

- The README opens with badges, a dashboard screenshot that follows your light or dark
  theme, why Juggernaut (with the measured figures and where they come from) and a
  three-command quick start.
- Juggernaut no longer reads the private structure of Sourceror's zipper when it places
  mutants, so a Sourceror release that changes that structure cannot silently break it.
- A stored run with no start time is refused when it is read, with an error naming the
  field, as other malformed fields are. Before, it was read and the report showed "-".

## [0.4.0] - 2026-11-28

### Added

- `lasting_servers` in `.juggernaut.exs`: project server modules whose state tests change
  but no later test reads, such as a debug event ring or a fake backend keyed by each
  test's own fresh ids. A change in their state no longer recycles a probe worker or sends
  a survivor to a fresh one. Never list a memo or cache: a value it kept can spare a
  mutant, which a test pins on the memo fixture.
- HexDocs guides: a configuration reference covering every `.juggernaut.exs` key with its
  default and an example, and a reference of the `--format agent` documents, exit codes
  and event stream. The module pages are grouped (mix tasks, API, configuration, output
  formats, dashboard, operators, internals), module docs link to the guides or cite the
  design notes by section, the README's links work on HexDocs and it shows the
  dependency to add by hand, and the changelog's links are absolute.

## [0.3.0] - 2026-11-27

### Added

- A boot-lane job records the stage clocks of each fresh boot it made (`boots` in its
  result: the mutant's boot, then its own control's), and `mix juggernaut.profile` has a
  section "Boot-lane jobs by part": each boot stage, the control boots, and the test runs
  and waits, with p50, p90, p99, max and total (JSON `boot_parts`). It shows where the
  boot lane's time goes, which was most of a large Phoenix app's run with no way to tell why.

### Changed

- A boot-lane job of more than one run (a strike, then the rest of the suite) boots with
  only its first run's test files loaded, and loads the others before its next run; a
  struck kill's own control loads the same files. Compiling the whole test suite on a
  worker's two schedulers was most of each boot, twice per struck kill. A job that runs
  past its first run still loads every test file first, so a survivor has faced the
  whole suite with the mutant on, as before. A test file that fails to load then counts
  as a boot kill, as at boot; a boot whose first files fail to load (a test file that
  needs a module another one defines) boots again with every file.

### Fixed

- `mix juggernaut.install --agents` works in a project without Igniter: it writes the
  `AGENTS.md` section and the agent skill, as it does with Igniter, so a project that
  added Juggernaut by hand can refresh them after an upgrade. Before, it only said that
  Igniter was needed. The rest of the installer still needs Igniter.

## [0.2.2] - 2026-11-27

### Changed

- The `--stream` `plan` event no longer has `reused`, and the progress line `plan: ...`
  no longer ends in "N reused". A `reuse` event (`reused`, `recorded_ms`) and the line
  `cache: N results reused (... recorded)` follow once the cache has been looked up;
  neither is sent with the cache off.

### Fixed

- The result cache is keyed on Juggernaut's code (`Juggernaut.code_id/0`, a hash of its
  compiled modules) instead of its version, so a fix released without a version change,
  or a path dependency on a checkout that moved, never reuses results the old code made.
- The progress said "0 reused" on every run, even when the cache answered every mutant:
  the count was written at the plan, before the cache is looked up.
- No `tuple` mutant of a tuple that binds a variable in a `match?/2` pattern:
  `match?({:ok, info} when ok?(info), x)` with `{}` left `info` unbound in the guard, so
  the mutant did not compile.
- A worker forgets the files a job required (`Code.require_file/2`) when it puts the VM
  back, as it already deleted their modules: the next job that required the same file
  loaded nothing, and its tests failed with every mutant off.
- "Tests fail with every mutant off", "flaky baseline" and "tests fail during the probe"
  errors now end with the first failure (`first failure, <test>: <message>`), so the cause
  is in the error instead of needing a rerun by hand.
- A drift report no longer lists the process running the check among the "new
  processes", where it read as a leak.

## [0.2.1] - 2026-11-27

### Added

- The README has an Upgrading section, and the agent skill has "After upgrading
  Juggernaut". Both cover a path dependency on a read-only checkout: there, the first
  compile after an upgrade can fail with `could not touch ...: read-only file system`,
  and `mix deps.compile juggernaut --force` once per environment fixes it.

### Changed

- A worker boots without checking the compile and the dependencies again (`app.config
  --no-compile --no-deps-check`): the compile phase has built the sandbox before any
  worker boots, so the check found nothing to do, yet it was about half of every boot,
  recycle and boot-lane job (2 s of 4.4 s on a small fixture). 0.2.0 shipped without it
  because it made another project's coverage probe fail; the cause was the compile fixed
  below.

### Fixed

- The sandbox compile loads the project config, as `mix` does before any task. Before,
  code that reads the config while it compiles got the defaults: Phoenix's `~p` compiled
  unsorted query strings where `config/test.exs` sets
  `sort_verified_routes_query_params: true`. A worker's boot then recompiled those
  modules with the config, which hid the bug and cost every boot its time. A sandbox
  built by an older Juggernaut is rebuilt once, on the first run after the upgrade.

## [0.2.0] - 2026-11-26

### Added

- Spare workers (`spares: true`, the default): a worker VM parked with the project
  loaded, which has started no app, loaded no test file and touched no database, so it
  holds no database connection and the connection budget is unchanged. A pool worker
  that has recycled once keeps one beside its own, and its next recycle boots from it
  once the old VM has stopped; each boot-lane slot keeps one, so every boot-lane job
  finds its VM started and its project loaded while the job before it runs. Nothing the
  spare did depends on the mutant or the database, so a boot from it is the same boot a
  fresh VM gives. `spares: false` starts every VM inline, as before.
- Test lanes: `test_lanes: [integration: [tags: [...], paths: [...]]]` in
  `.juggernaut.exs` names the integration tests (by default, those tagged `:integration`
  or under `test/integration/`); every other test is a unit test. Each mutant now runs
  its unit tests first and its integration tests only when every unit test passed, so a
  mutant that only an integration test kills is told apart: it counts as killed for the
  gate, and the run counts it separately (`counts.integration_only`, and `test_lane` on
  its result). The boot lane runs its suite in the same two stages. A project without
  integration tests runs as before.
- Timeouts per test lane: `test_lanes: [integration: [timeout: [multiplier: M, min_ms:
  N]]]` gives integration tests their own per-test timeout and job deadline, calibrated
  from their own recorded durations; a key left out takes the top-level `timeout`'s
  value. Unit tests keep the top-level `timeout`, now calibrated from the unit tests
  alone.
- Every output names the mutants killed only by integration tests: a `Lanes` row in the
  human summary, `integration_only` (count and list) in `--format agent`, `test_lane`
  on each NDJSON `mutant` event, a table in `--format markdown`, a `::notice` at each
  one's line in `--format github`, `test_lane` in the mutation-testing-elements
  export, and a `lane` row in `mix juggernaut.explain`.
- `mix juggernaut.compare` counts each side's kills made only by integration tests and
  lists the mutants killed on both sides by a different test lane (a unit test in A, only
  an integration test in B: a unit test that no longer catches it), in every format.
- The `mix juggernaut.report` dashboard shows the kills made only by integration tests:
  on the Killed tile, in a card of their own on the overview (each opens the
  inspector), and as a Test lane line in the inspector.
- `mix juggernaut.install` (with or without `--from-mutare`) writes a `test_lanes`
  entry: the `:integration` tag plus the conventional integration tags the project's
  test files already set (`:external`, `:e2e`, `:db`, ...), and says which it found.
- Warm-safe declarations: a person can declare, in the committed
  `.juggernaut.warm_safe.json`, that a function's boot-set mutants may be judged on a
  warm worker. The inner and gate lanes then settle those mutants with the tests that run
  the function after boot instead of a fresh boot each; the release lane ignores every
  declaration and boots them all fresh. A declaration rests on evidence: each run now
  records, for every boot-set mutant tried on a warm worker, whether it was killed or
  survived there and the hash of its function, so it pairs with the mutant's fresh-boot
  result, and a declaration needs at least one pair at the function's current code and no
  pair that disagrees. It lapses when the function changes, needs a person's
  acknowledgement on core code, and is refused to an agent (`JUGGERNAUT_ACTOR`
  starting with `agent`). Warm-settled results are never cached, so revoking a
  declaration takes effect on the next run.
- `mix juggernaut.advise` reads a recorded run and the coverage index and says, without
  running anything: which mutants are `unit`, `startup` (they need a fresh boot) or
  `integration` (whole files or the suite run for them), per module; which test files
  behave unlike their lane (a test declared a unit test whose code runs in processes no
  test owns, or an integration test every hit of which its own tests own), with the
  lane read from `test_lanes` (tags and paths) and the tags from the test sources and
  the case templates they use; the seams that would let specific tests judge the code
  (a boot-only function, a value kept at boot and compared with a fresh call, a cast or
  timer no test owns, `setup_all`); and, for each boot-set function, its warm/fresh
  evidence with one piece of advice (`declared`, `unsafe`, `declare`, `verify`,
  `boot_only`). `--verify` runs a seeded sample of boot-set mutants both warm and on a
  fresh boot and keeps the pairs. `--warm-safe`, `--ack`, `--revoke` and
  `--declarations` manage the declarations: declaring needs evidence that allows it and a
  person, never an agent. Human and agent (`--format agent`) output; the agent document
  lists the commands an agent may run (`next`) apart from those only a person may
  (`for_a_person`).
- `mix juggernaut.install --agents` also installs an agent skill,
  `.claude/skills/juggernaut/SKILL.md`: when to use the inner, gate and release lanes,
  how to read the agent output and kill a survivor, when code needs a fresh boot or the
  integration tests (two-stage `test_lanes`: their tags, paths and timeout) and why, how
  to use `mix juggernaut.advise`, and that an agent never declares warm-safe code or
  acknowledges a claim. A second run changes nothing; an outdated or edited skill is
  written again.

### Changed

- A harness error from a failed control now says why the test failed, not only which
  test: the reason ends with the first line of the failure, at most 300 characters, as
  in "test fails without the mutant: test/x_test.exs:12 (Assertion with == failed)".
- The coverage probe recycles a worker as soon as a probe job leaves state that the
  restore cannot put back (a project server's state, a protected table), when the worker
  has more test files to probe. The next file then runs once on a fresh worker, where it
  used to run, find the state and run again on a recycled one.
- The time a run spends before its first phase (reading the checkout, hashing the files
  cached results rest on, the checkout lock) is the new `prepare` phase, and is in the
  recorded wall; the server's first request spent it in no phase. The `cache` phase now
  also holds the check that the tree is still clean (`git status`), which ran before the
  phase opened: on a large tree it was seconds in no phase between `mutants` and `cache`.
  `mix juggernaut.profile` shows what remains of the wall outside the phases ("in no
  phase", JSON `unphased_ms`).
- The `AGENTS.md` section written by `mix juggernaut.install --agents` now covers the
  three lanes, `mix juggernaut.advise`, and points to the skill.
- The compile phase keeps one compile VM for the whole build instead of starting
  `elixir` for every compile. A build compiles the sandbox again after each poisoned
  mutant it takes out, and each fresh VM spent seconds starting Mix and loading the
  dependency paths before compiling one changed file. On the `ecto_app` fixture (one
  file with 35 mutants inside Ecto query macros, 21 compiles) the build went from
  79.7 s to 5.5 s on a loaded host, with the same mutants switched and byte-identical
  beams. A compile VM that exits hands its compile, and the rest, to a fresh one.
- The compile phase classifies and renders the files' metamutants a scheduler each at
  once; only the switch blocks are numbered in order.

## [0.1.0] - 2026-11-26

### Added

- Boot-set mutants are tried first on a warm worker: a mutant whose code runs while the
  app starts, and which tests also run again afterwards, first runs as an ordinary job
  with those tests. The result is never the mutant's verdict, since on a warm worker the
  app started with the mutant off, and a test that compares a fresh call with what boot
  kept can fail there yet pass after a real boot. Every boot-set mutant is decided in the
  boot lane; a warm kill only makes its tests run first there, so the rest of the suite
  is skipped when they kill after a real boot too. Each run records its boot set (how
  many mutants, how many were killed warm and the job time that took, how many ran in
  the boot lane and how many of those their warm killers killed, at what concurrency and
  why), shown by `mix juggernaut.profile` and on the dashboard's Performance page.
  On `genserver_app` (`docs/benchmarks.md`), `Limits.window/1`'s mutants, killed warm, survive
  in the boot lane, as they do in a real boot.
- `--force-unlock` on `mix juggernaut` and `mix juggernaut.server` removes the checkout
  lock first, whoever holds it, and says whose it was: for a run or server whose
  container was removed before its lock went stale. A refused run's message names it.
- `mix juggernaut.survivors` lists a recorded run's survivors (and NoCoverage), core
  first, grouped by file, module or operator, paged (`--page`, `--per-page`), optionally
  core only, in `human` or `agent` format. The agent document's `page.next` from a run
  points at it, so an agent can read every survivor without running the mutants again.
- A per-mutant result cache (`_build/juggernaut/cache/results/`): a gate run on a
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
  The cache is kept as one compact file per mutated source file: what entries share
  (function hashes, file hashes, test references) is written once per file. A run reads
  only its mutants' files and rewrites only the files that gained entries, and each
  source file is parsed once per write, not once per entry. Replayed on a large Phoenix app's
  cache (1,622 entries): 157 MB became 10 MB in 10 files, and the footprints that took
  about 262 s to hash (extrapolated from 200 entries) took 1.8 s. A cache written in the
  old single-file layout is not read; it is removed on the next write.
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
  default format of every task that offers it.
- `mix juggernaut.install` (run by `mix igniter.install juggernaut`): adds Juggernaut as a
  dev and test dependency, creates `.juggernaut.exs` (keeping an existing one and showing
  the recommended contents instead; Ecto projects get the Ecto compile-time macros as
  `raw_calls`), ignores `/_build/juggernaut/` unless `_build` is already ignored, and
  with `--agents` writes a marked `AGENTS.md` section for coding agents. `--from-mutare`
  converts `.mutare.exs` call routes. A second run changes nothing. Without Igniter the
  task says how to add it and exits 2; Juggernaut itself compiles and runs without it.
- The agent format (`--format agent`): one compact JSON document with the run summary
  first (verdict, counts, kill kinds, scores against the thresholds, failed rules, new
  ignores, triage claims, weakened tests, the seed, measured phase times, worker recycles
  and the recorded time of reused results), then a page of survivors, each with its diff, a source excerpt, the tests that ran and
  passed, the nearest miss, a suggested test file (umbrella
  apps included) and the command that re-checks it.
  Every mutant that could not be scored (harness errors, compile errors, pending) is
  listed with its reason, never paged.
  Pages say how many survivors are left and give the command for the next page, with
  the page size, in every paged format; invalid UTF-8 is replaced rather than failing
  the document.
- `mix juggernaut.check --format json`: the mutation-testing-elements report of the
  checked mutants.
- The event stream (`--stream`): one compact JSON object per line as the run goes (run
  start and finish, phases with their measured duration, the plan, worker start and
  recycle, each mutant, each survivor with the same detail as the agent format,
  warnings), each stamped with the run id and the milliseconds since the run started.
  With `--format agent` the last line holds the agent document.
- The human view: a quiet progress line on a terminal (counting killed, survived and not
  covered mutants as the final summary does), each survivor printed as soon as
  it is found (its diff, the tests that ran and passed, the nearest miss and the command
  that re-checks it), and a final summary with the counts, scores against the
  thresholds, measured phase times, the recorded time of reused results (labelled as
  recorded, not measured), new ignores, triage claims and the gate verdict with the rules
  that failed. A page of survivors past the end names the last page. Output to a pipe or
  file has no control sequences.
- The markdown format (`--format markdown`), for pull requests and CI step summaries:
  counts table, failed rules, the score of each file against its threshold, survivors
  grouped by file with their diffs, and the measured timings.
- The GitHub Actions format (`--format github`): one error or warning annotation per
  survivor on its file and line (errors for core and for files that failed their
  threshold), then the run summary as one annotation.
- The mutation-testing-elements export (`--format json`, schema version 2), readable by
  Stryker's report viewer and other tools: every mutant with its status, location,
  replacement, killing and covering tests, recorded duration and Juggernaut's kill kind,
  selection and cache source, plus test files and recorded phase times.
- `mix juggernaut.explain ID`: one mutant of a recorded run (`--run`, default the latest)
  in full: where it is, the diff and the source around it (as the file reads now), its
  status and kill kind, the killing test with `file:line` or the tests that ran and
  passed, why those tests were selected, the nearest miss, its ignore comment or triage
  claim, where a reused result came from, the control rerun and its duration. The id may
  be the full id, its hash or a unique hash prefix of 4 or more digits; an ambiguous
  prefix lists the candidates (exit 2). `--format agent` gives the agent mutant object
  with these details added.
- `mix juggernaut.survivors`: the survivors of a recorded run grouped by file, module or
  operator (`--group-by`), core groups first, each group with its total; `--core-only`;
  one page at a time with the number left and the command for the next page, keeping the
  grouping; a page past the end says so and names the last page (the agent document gives
  the number of pages and a `past_end` flag). Formats: human, agent, markdown and GitHub
  annotations.
- `mix juggernaut.history`: the recorded runs, newest first (id, start, actor, lane,
  scope, commit, mutants, score, verdict, wall time, reused results with their recorded
  time), then sparkline trends of the score, mutants, wall time and reuse, oldest to
  newest. `--lane`, `--since DATE` and `--limit` filter; runs a limit hides are counted
  with the command that shows them; unreadable history lines are listed with the reason,
  and a readable line with a missing or malformed field is shown with dashes rather than
  failing the command. `--format json` for scripts.
- `mix juggernaut.profile [RUN]`: where a run's time went: the phase clocks; mutant job
  durations (p50, p90, p99, max, total) by test selection; fallbacks to a whole test file,
  the whole suite or the boot lane, with their cause and the functions behind them; the
  tests that cost the most across mutant jobs; each worker's busy time and share;
  recycles by reason; reused results with their recorded time (kept out of every measured
  figure); and survivors only caught by reconfirmation. `--format json` for scripts.
- `mix juggernaut.compare RUN_A RUN_B`: pairs the two runs' mutants by stable key and
  lists, first, every mutant killed in A that B does not kill on core code (survived, not
  covered, pending or any other status), then every
  other status change and the mutants only one side has; counts; the score under
  Stryker's formula (Juggernaut's) and Mutare's (no coverage left out); and the time each
  run took per phase and per mutant. `mix juggernaut.compare RUN --mutare REPORT.json`
  uses a Mutare (or other mutation-testing-elements) report as the baseline, pairing by
  file, location, operator family and replacement; a report with Pending mutants is
  refused unless `--allow-pending`, Mutare kills it marks with a reason are flagged in
  doubt, and a malformed report (including a mutant id or replacement of the wrong type)
  is a usage error naming the file. Timeout kills on both sides are scored as `.juggernaut.exs` says (`timeouts`):
  with `:survived`, a core mutant A killed that B only times out on is blocking, and the
  output says how timeouts were scored. Formats: human, JSON and markdown; the markdown
  for pull requests holds the same lists and tables as the human output, including every
  unpaired mutant and the largest per-mutant duration changes.
- `mix juggernaut.report`: one self-contained HTML dashboard of a recorded run (`--run`,
  default the latest; `--output`, default `_build/juggernaut/report/index.html`), with its
  styles, script and data inline and a Content Security Policy that forbids network
  requests, in light and dark themes (following the system, or a toggle) and usable on a
  phone. Pages: an overview (the verdict against each gate rule as the run judged it, with
  the thresholds its failures recorded; a threshold the run did not record is labelled as
  taken from the configuration now,
  counts, survivors with the ones new since the run before first, kill kinds, new
  ignores, triage claims, and trends of score, mutants, wall time and reuse over the last
  `--limit` history records, a gap marking a run that did not record the value); a code
  map of files and functions coloured by their share of survivors, core marked; a mutant
  inspector (filters, the source with a marker per mutant, and for the selected mutant its diff, status, kill kind, tests, killer and
  re-check command; `#inspector/<hash>` links to one); tests that ran but never kill
  and slow killers (tests excluded or skipped in a job are not counted); and performance
  (phase clocks for the run and over the
  history, per-mutant percentiles by test selection, fallbacks, workers, recycles and
  reuse). Every figure is recorded or counted from the recorded results, and each
  section says which; reused time is labelled as recorded, never measured.

- `mix juggernaut.server`: one warm daemon per checkout. It holds the checkout lock and
  one pool of workers that later runs reuse (the workers load only the code a run's
  compile changed), queues requests first in, first out, tells a waiting client its
  position and drops a waiting request whose client hangs up (those behind it are told
  their new position), listens on 127.0.0.1 with a token file readable only by the owner from the
  moment it is written (in an owner-only directory), checks
  `refuse_env` on every client's variable names (never sending their values), and stops
  after `--idle-timeout`, on `--stop` or Ctrl-C. `--status` shows the port, the pool and
  the queue. A change to `.juggernaut.exs`, `mix.lock`, `mix.exs`, `config/` or a test
  file boots a fresh pool, so an attached run always sees the config a standalone run
  would. If the server can no longer accept connections it stops and releases the
  checkout instead of holding it unreachable. `mix juggernaut` and `mix juggernaut.check` attach to a running server
  unless `--no-server`, with the same output and exit code as a standalone run.
- An end-to-end acceptance suite (`test/acceptance/`) on the plain, GenServer and Ecto
  fixture projects: known kills (boot kills included), survivors, compile errors and
  ignores by stable id, exit codes, history records, the analysis tasks, the dashboard and
  a comparison of two runs.
- `mix juggernaut --watch` (and `mix juggernaut.server --watch`): starts or attaches to
  the server and runs the inner lane after every saved change under `paths`,
  `test_paths` and `config/`. A bad `.juggernaut.exs` is reported (exit 2) before any
  server starts. The server a watch runs on has no idle timeout, so it never stops while
  the watch waits for the next save; a change that finds no server (one stopped from
  another shell) is reported, not skipped, and the watch still ends with exit 0.
- `lasting_supervisors` in `.juggernaut.exs`: registered supervisors under which tests may
  leave state that is meant to last, such as Req's `Req.FinchSupervisor` pools or the
  sessions an app keeps. Changes in their subtrees are no longer drift. A survivor found
  on a worker holding such state still runs again on a fresh worker.
- Each survivor in the agent document carries `selection_reason`, why its job ran the
  tests it ran.

### Changed

- Jobs run the likeliest killers first. A mutant whose code runs outside any single
  test (a cast, a timer, a `setup_all`) keeps the tests the coverage probe saw hit it,
  and its job runs those tests first, alone, then the rest only if they did not kill.
  In every job the previous killer comes first, then the tests that hit the site, then
  the rest, and workers start the test modules in that order instead of sorted, so a
  kill no longer waits for every module whose name sorts before the killer's. A kill's
  control still replays the modules in the kill's order. The boot lane keeps sorted
  modules.
- The boot lane runs its mutants at once on as many fresh workers as the pool had, each
  in its own test partition and database (`boot1`, `boot2`, ...), within the connection
  budget: every peer counts the same, the server's live workers are subtracted, and with
  no budget beside a live pool it stays at one at a time. The lane never goes over the
  budget: when the budget sets the server's pool size, the server starts one worker
  fewer, so its boot lane has room for one boot worker; a budget that fits a single
  worker leaves the boot lane no room, and its mutants are `pending` with a reason that
  names the budget that would give it one. The chosen concurrency and why are shown as
  the lane starts (a `boot_lane` event).
- The boot lane's control (its suite once with every mutant off) now starts only when
  the lane first kills a mutant, on the next free slot while the others go on, instead
  of before every boot lane; kills wait for it. When it fails, the kills are harness
  errors and the survivors stand. A run whose boot lane kills nothing runs no control.
- `dirty` and `dirty_hash` look only at a run's inputs: `paths`, the test paths,
  `config`, `priv`, `mix.exs`, `mix.lock`, `.juggernaut.exs` and the triage file. A notes file or a log directory beside the
  project no longer marks every run `+dirty`.
- The coverage index tracks the functions each test file ran (index format 4; the first
  run after the upgrade probes everything once). An edit re-probes only the test files
  that ran sites of an edited function, that hit the file when one of its functions
  without mutants changes, or that hit the file when new mutants appear in a function
  that had none. Before, a one-line edit in a large Phoenix app re-probed the whole suite
  (168.65 s), which made the inner lane's first verdict slower than `mutare --since`.

### Fixed

- Workers load the call-count footprint module before Mix prunes the code paths. In a
  project that does not depend on Juggernaut itself (another project's mutation canary
  fixture), the coverage probe stopped on its first job with
  `Juggernaut.Peer.Footprint is not available`, and the run exited 3.
- `mix juggernaut.compare` counts every core mutant A killed and B did not kill as
  blocking, whatever B's status. A mutant B left pending, ignored, called equivalent or
  failed to compile was not blocking before, so a run that tested nothing showed
  `Blocking: 0`.
- Workers run their boot, and so the project's test helper, in a process that lives as long
  as the worker. It ran in the short-lived process of the call that boots the worker, so
  what a helper owned (a named ETS table, a linked process) was gone by the first job,
  while under `mix test` the helper's process lasts the whole run. In one project the
  baseline then read the loss of a helper's two tables as drift and stopped with exit 3.
- A baseline that drifts because the process count grew names the new processes, each
  with its initial call, current function and ancestors. It gave only the count, which in
  that project pointed at no test.
- `operand_swap` makes no mutant of a `<>` inside the pattern of a `match?/2`. Swapping
  `"member:" <> _` there gave a pattern that does not compile (a Phoenix app's
  `Compose.origin/1`), which the gate reported as inconclusive.
- Workers drop the `ExUnit.after_suite/1` callbacks the project's test helper and test
  files register. Every job ran them as if the suite had ended, so one written for the
  end of a whole run failed the job: in one project a callback reading an ETS table its
  helper's process owned raised in the probe, and none of the 1,665 mutants ran.
- A boot-lane kill is now controlled on the slot it came from. Each boot slot has a
  database of its own that outlives the run, and the lane's one control ran on whichever
  slot was free, so a row left in another slot's database (by an aborted run, or a test
  writing outside the sandbox) made every job there "kill" with `control: :passed`,
  hiding survivors. Each slot that kills now runs its own control before its kills are
  accepted; a slot whose control fails reports its kills as infrastructure errors (exit
  3). With 8 slots this costs up to 8 whole-suite control runs where there was one.
- Writing the result cache is now timed: it is a `cache` phase of its own, before the
  verdict, so `profile`, the dashboard and the recorded wall time include it. Before, it
  ran after the run had been recorded, so its time showed nowhere (on a large Phoenix app, a 150 MB
  cache took 318 s, and the run reported 68 min 20 s for a command that took 74 min 06
  s). A failure to write it now records the run as an infrastructure error, with the
  phases it got through. A run that ends up writing nothing (its tree changed during the
  run) has no `cache` phase.
- A checkout lock left by a removed container is taken over sooner, and only when its
  holder is provably gone. The lock now records its holder's heartbeat interval (60 s),
  and a holder on another host counts as gone once two heartbeats are missed, instead of
  after 5 minutes; until then the run is still refused. A taken-over lock is reported as
  a warning naming the run, its host and why (before, it was replaced silently).
- A kill caused by an earlier test of the same run no longer passes its control. The
  control reran the killing test alone, so when one test leaked state that made a later
  one fail, the kill stood (and was cached) and the verdict depended on the worker count.
  The control now replays the job's runs (strike, then rest) with the same tests and
  seed, so in the same order, with every mutant off; such a kill is a harness error
  (exit 3). It replays only the tests the kill's run reached (every test it started,
  including one still running in another async module when the run stopped), never the
  tests it never started, so a controlled kill costs no more than the killing run. On
  a large Phoenix app, replaying the whole selection had made each controlled kill of a
  test-suite-wide job cost a full suite run (median 55.6 s against 151 ms before).
  Workers now hand ExUnit the test modules sorted, so the replay runs sync modules in the
  kill's order however many tests are selected (from 33 tests up they had followed a hash
  order, and a replay could run them in another order than the kill).
- Boot-lane kills are controlled in the gate and release lanes. Before the first
  boot-lane mutant the lane runs its suite once on a fresh boot worker with every mutant
  off; when that fails, no boot-lane mutant runs and each is a harness error naming the
  failing test (exit 3). Before, boot-lane kills had no control at all, and the sharded
  pool baseline never showed the suite passing in one VM.
- A boot-lane kill by the tests a warm kill ran first (or by the rest of the suite
  after them) no longer stands on controls that never ran those tests in that order on
  a fresh boot. A test that passes only after an earlier test's state fails when it runs
  first on a fresh boot, so it could kill the mutant there and pass both the warm
  control and the lane's whole-suite one. Such a kill now gets its own control: the
  same runs, in the same order, with every mutant off on a fresh boot worker; when that
  fails the kill is a harness error naming the test (exit 3). It costs one more boot
  per such kill, plus its tests.
- A cached verdict no longer survives a change to a data file the tests read. The cache
  rested only on code, tests, `config/`, `priv/` and `mix.lock`, so a commit that changed
  only, say, `data/limit.txt` reused a kill that the honest run reported as a survivor.
  Every git-tracked file outside `paths` and the test paths now joins the cache's
  globals, and the cache is written only when no tracked file is modified. The new
  `cache_inputs` key narrows this to a list of globs (default `:tracked`), for a project
  whose docs change often and whose tests read only known files.
- `mix juggernaut.install --from-mutare` writes `.juggernaut.exs` when a `.mutare.exs`
  exists. It crashed in Igniter's write step (`Rewrite.SourceKeyError`, key `:quoted`)
  and wrote nothing, because `.mutare.exs` was kept in the igniter as plain text.
- A task that raises, or a run whose `--output` document cannot be written, now ends
  with exit 3 and an `internal error:` / `cannot write PATH` message in the requested
  format (an error document with `--format agent`), never exit 1 and a stack trace. An
  agent read such a crash as a failed gate before. The run's `--output` file is written
  before its stdout document, so a failure leaves only the error document on stdout.
- `Juggernaut.run/1` refuses a scope it cannot record before any mutant runs: a scope
  with only its `:kind` gets `ref: nil` and `files: []`, and an unknown key, a `:ref` that
  is not a string or a `:files` that is not a list of strings is a usage error. Before,
  `%{kind: :full}` ran every mutant and then crashed while recording the run.
- The dashboard's inspector and `mix juggernaut.explain` no longer call a `file`
  selection "a whole test file": it runs every test of the file the unattributed hits
  came from and the tests of other files that ran the code too. Both now use the same
  words.
- The dashboard inspector's Diff pane wraps long lines instead of cutting them at the
  pane's width, so the end of a line, where the change often is, stays in view.
- `mix juggernaut.report` writes each test once instead of once per mutant that ran it.
  A large run's page shrinks accordingly: a large Phoenix app's 2067-mutant run, whose suite
  selections each listed every test, went from 39.5 MB to 6.6 MB.
- The dashboard names each test a `for` loop defines on one line. Such tests share a
  `file:line` id, and the inspector's "Tests run" table and "Killed by" line showed one
  of their names for all of them; the tests page also merged their counts into one row.
- `mix juggernaut.profile` keeps the tests a `for` loop defines on one line apart too.
  It merged them into one row and counted the killing test's kill for each of them.
- The mutation-testing-elements export lists every test a `for` loop defines on one
  line in `testFiles`, each with its own name under the shared `file:line` id. It used to
  keep one of them and drop the others. `coveredBy` lists that id once.
- `mix juggernaut.profile` and the dashboard measured the boot lane worker's busy time
  against the mutants phase, so a run with a long boot lane showed shares such as
  4077%. The boot worker's share is now of the `boot_lane` phase.
- The dashboard's mutant inspector centres the source view on the mutant's line from the
  row's own position in the box, and again once fonts and the page have loaded, so a
  late layout change no longer leaves the source scrolled to its top.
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
- A probe job or a survivor is no longer re-run on a fresh worker because Ecto's pool
  queue changed: only ETS tables owned by processes running the project's own code (or
  the application's start process, which owns the tables `Application.start/2` creates)
  count as state a job may leave behind. Library tables in the app's tree
  (`DBConnection.ConnectionPool.Queue`, `Registry` partitions) are neither restored nor
  reported. On a large Phoenix app this state recycled a worker after almost
  every probe job (68 recycles in one 3-file run).
- A baseline that drifts now names the test modules of the shard that left the state,
  and the supervisors (registered at boot) the new state was created under, with the
  setting that accepts them. Before, a large Phoenix app's baseline stopped with exit 3 on every
  attempt and named no test.
- A run that stops while a worker is booting again no longer prints the peer's
  GenServer termination report, with its whole command line and environment, over the
  run's own error. The worker already records why its peer went.
- A run that ends in an infrastructure error (exit 3) is recorded. Its history line and
  run files carry the error (`error`), verdict `error`, the phases it got through and the
  results it had, so `profile`, `history` and `report` can show where its time went. The
  error names the recorded run, and `check`, `triage` and the previous-killer ordering
  skip it for the newest run that was not stopped that way, so a failed run never hides
  the last good run's killers. A run that finished with some `harness_error` mutants
  (also exit 3) is not skipped: it holds all its results, so the ids it printed resolve. Before, nothing was written.
- When git cannot list the files of a project root that has its own `.git` (a worktree
  whose gitdir is not mounted), the run stops with an infrastructure error that names
  git and its message. Before, the sandbox silently mirrored only `lib`, `test`,
  `config` and `priv`, and the app failed to boot on a missing file far from the cause.
- `mix juggernaut.compare --mutare` pairs mutants that Mutare and Juggernaut place
  differently: the tool's own name in a replacement reads as one, then the same family on
  the same line is paired in column order, then the one mutant of a family left in a file
  is paired when it is at most three lines away. Such pairs are counted as `near` and
  shown. On a large Phoenix app's trial the unpaired mutants fell from 46 to 24, all real inventory
  or family differences, so a status difference on the others is no longer unseen.
- A `file` selection's reason counts every test it runs: all the tests of that file, and
  the tests of other files that hit the site too. Before, a 57-test job from about ten
  files read as "the whole file ran".
- The dashboard's source view shows at most five markers a line (the open mutant always
  among them) and a `+N` for the rest, so a line with many mutants no longer pushes the
  whole file's code far to the right. The overview's Mutants tile now breaks down the
  mutants no other tile counts (ignored, equivalent, not compiling, harness errors, not
  run); it showed only those not run.

[Unreleased]: https://github.com/holsee/juggernaut/compare/v0.6.1...HEAD
[0.6.1]: https://github.com/holsee/juggernaut/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/holsee/juggernaut/compare/v0.5.2...v0.6.0
[0.5.2]: https://github.com/holsee/juggernaut/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/holsee/juggernaut/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/holsee/juggernaut/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/holsee/juggernaut/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/holsee/juggernaut/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/holsee/juggernaut/compare/v0.2.2...v0.3.0
[0.2.2]: https://github.com/holsee/juggernaut/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/holsee/juggernaut/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/holsee/juggernaut/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/holsee/juggernaut/releases/tag/v0.1.0
