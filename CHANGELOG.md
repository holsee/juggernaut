# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0/).

## [Unreleased]

### Added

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
  default format of every task that offers it. A task whose slice has not landed yet
  checks its arguments (and `mix juggernaut` its configuration and environment) and then
  reports that it is not yet available.
- `mix juggernaut.install` (run by `mix igniter.install juggernaut`): adds Juggernaut as a
  dev and test dependency, creates `.juggernaut.exs` (keeping an existing one and showing
  the recommended contents instead; Ecto projects get the Ecto compile-time macros as
  `raw_calls`), ignores `/_build/juggernaut/` unless `_build` is already ignored, and
  with `--agents` writes a marked `AGENTS.md` section for coding agents. `--from-mutare`
  converts `.mutare.exs` call routes. A second run changes nothing. Without Igniter the
  task says how to add it and exits 2; Juggernaut itself compiles and runs without it.
- The agent format (`--format agent`): one compact JSON document with the run summary
  first (verdict, counts, kill kinds, scores against the thresholds, failed rules, new
  ignores, triage claims, measured phase times and the recorded time of reused results),
  then a page of survivors, each with its diff, a source excerpt, the tests that ran and
  passed, the nearest miss, a suggested test file (umbrella
  apps included) and the command that re-checks it.
  Pages say how many survivors are left and give the command for the next page, with
  the page size, in every paged format; invalid UTF-8 is replaced rather than failing
  the document.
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
  lists, first, every mutant killed in A that B no longer kills on core code, then every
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
