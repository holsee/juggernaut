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
- Umbrella projects (Igniter refuses them; the runner exits 2 with a message).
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
- Errors print `error: <message>` on stderr, or, when the requested format is `agent` or
  `json`, the error document of §5.2 on stdout.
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
| 3 | Infrastructure or harness error. Never a verdict. | lock held, worker boot failed after retries, flaky baseline, selected-tests count mismatch, peer call exception, control failed on a fresh worker, sandbox compile failed outside mutants |

Precedence when several apply: 2, then 3, then 1, then 0. A run with any `harness_error`
mutant exits 3 even if other mutants survived; its survivors are still reported.

### `mix juggernaut`

```
mix juggernaut [--changed | --since REF | --full | --files PATH...] [--lane inner|gate|release]
               [--format human|agent|json|markdown|github] [--stream] [--fail-fast]
               [--max-mutants N] [--budget DURATION] [--workers N] [--no-cache]
               [--dry-run] [--seed N] [--watch] [--page N] [--per-page N] [--output PATH]
               [--strict-ignores] [--no-server]
```

| Flag | Default | Meaning |
| --- | --- | --- |
| `--changed` | on | Every function in files changed vs the merge base of `base` and HEAD, plus uncommitted and untracked files under `paths`. |
| `--since REF` | | Only the function clauses whose lines changed since `merge-base(REF, HEAD)` (and uncommitted work). Line hunks map to enclosing clauses (I11). |
| `--full` | | Every file under `paths`, less `exclude`. |
| `--files PATH...` | | These files (globs allowed), whole. Repeatable; also positional args. |
| `--lane` | `gate` | Preset (§9). `--full` alone does not change the lane. |
| `--format` | `human` | Output format (§5). `json` prints the mutation-testing-elements report. |
| `--stream` | off | NDJSON events on stdout as they happen (§5.3). Combines with `--format agent` (final document is the last line, as event `report`). |
| `--fail-fast` | off (inner: on) | Stop dispatching at the first mutant that fails a threshold rule. Exit 1. |
| `--max-mutants N` | none | Run at most N mutants, chosen in dispatch order (§10.6). The rest are `pending`; verdict `incomplete`, exit 1. |
| `--budget DURATION` | none | `90s`, `5m`, `1h`. Stop dispatching when elapsed. Same outcome as `--max-mutants`. |
| `--workers N` | config | Pool size for this run. |
| `--no-cache` | off | Do not read or write the result cache (release lane implies it). |
| `--dry-run` | off | Plan and mutate only: list mutants (counts by file, operator, ignored), no sandbox compile, no workers. Exit 0, or 2 on a plan error. |
| `--seed N` | random, recorded | ExUnit seed for every job and the baseline. |
| `--watch` | off | Start or attach to the server, run the inner lane on each saved change under `paths`/`test_paths` until interrupted (§12). |
| `--page N`, `--per-page N` | 1, 20 | Pagination of survivors in `human`/`agent`/`markdown` output. Never a silent cap: the output says `N more, see --page 2`. |
| `--output PATH` | | Also write the chosen format's document to PATH. |
| `--strict-ignores` | config | Ignore warnings (§8.3) become exit 2 before any mutant runs. |
| `--no-server` | off | Never attach to a running server. |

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
mutant is killed (or ignored/equivalent), 1 if any survives, 2 unknown id, 3 harness.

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
"killed in A, survived in B" on core listed first), counts, scores, phase clock deltas and
per-mutant duration deltas. With `--mutare REPORT.json` the imported report is the
baseline A and the run is B, so the blocking class reads "Mutare killed, Juggernaut
survived" (N1). Pairing is by file, location, `mutatorName` and replacement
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
- Blocking: killed in A and `survived` or `no_coverage` in B, core on either side (a
  report knows no core, so the run's flag decides).
- Durations: wall and phases as each run measured them (a report has neither); per-mutant
  time summed over the pairs both sides ran (killed or survived, not reused), as recorded;
  the ten largest per-mutant changes are listed with "N of M that changed". Every status
  change and unpaired mutant is listed.
- Report ids are shown as `#<id>` (run-local). A report entry with an unknown status,
  no `mutatorName` or no location is exit 2 naming the file.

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

### `mix juggernaut.server`

Starts the single warm daemon for this checkout (§12): one pool, a job queue, file
watching optional (`--watch`). Flags: `--workers N`, `--idle-timeout DURATION` (default
`30m`; `0` = never), `--stop` (stop a running server), `--status`. Exit 0 on clean stop,
2 if one is already running (prints its address), 3 on boot failure.

### `mix juggernaut.install` (Igniter)

Run as `mix igniter.install juggernaut` or `mix juggernaut.install`. Adds
`{:juggernaut, "~> X.Y", only: [:dev, :test], runtime: false}`, creates `.juggernaut.exs`
(skipped with a notice if present), appends `/_build/juggernaut/` to `.gitignore` unless
`_build` is already ignored (the triage file is committed, so it is never ignored), and
with `--agents` writes a marked `<!-- juggernaut:start -->`/`end` section
in AGENTS.md. `--from-mutare` converts `.mutare.exs` `call_routes` (`:raw` → `raw_calls`,
`:skip` → `skip_calls`; other treatments are a warning naming the route). When
`ecto_sql` is a dependency the created config lists the three Ecto raw calls (§13).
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
  test_paths: :project,             # the Mix project's :test_paths
  core: [],
  thresholds: [core: 100, changed: 80, per: :file],
  no_coverage: :count,
  timeouts: :killed,
  base: "main",
  workers: :auto,
  worker_schedulers: 2,
  operators: :default,
  ignore_prefixes: ["juggernaut:ignore", "mutare:ignore"],
  strict_ignores: false,
  raw_calls: [],
  skip_calls: [],
  arid_calls: [],
  timeout: [multiplier: 3.0, min_ms: 1_000],
  env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}],
  worker_setup: :test_alias,
  cache: true,
  refuse_env: :secrets
]
```

| Key | Type | Meaning and validation |
| --- | --- | --- |
| `paths` | list of strings | Source roots to mutate (`.ex` only). Must exist. |
| `exclude` | list of globs | Files never mutated. |
| `test_paths` | `:project` or list | Where tests are. |
| `core` | list | File globs (`"lib/a/b.ex"`, `"lib/core/**"`) or module patterns (`MyApp.Core`, `"MyApp.Core.*"`). A pattern matching nothing is a warning. |
| `thresholds` | keyword | `core` 0..100 (default 100), `changed` 0..100 (80), `per` `:file` (each non-core file on its own, as notbot's gate) or `:run`. |
| `no_coverage` | `:count` \| `:fail` | `:count`: NoCoverage counts against the score (Stryker). `:fail`: any NoCoverage fails the gate (notbot). |
| `timeouts` | `:killed` \| `:survived` | How a `timeout` kill is scored. notbot: `:survived`. |
| `base` | string | Git ref for `--changed`. `JUGGERNAUT_BASE` overrides. Unresolvable: exit 2 (no silent fallback). |
| `workers` | `:auto` or pos int | `:auto` = `min(8, max(1, div(System.schedulers_online(), worker_schedulers)))`. |
| `worker_schedulers` | pos int | `+S` per worker. Also caps pools sized from `schedulers_online` (notbot: pool 4). |
| `operators` | `:default`, `:all` or list | `:default` = all 47 families. A non-empty list (an empty one is an error) holds family atoms or categories (`:operator`, `:literal`, `:call`, `:condition`, `:function`, `:pattern`, `:clause`, `:otp`). Unknown name: error listing valid names. |
| `ignore_prefixes` | list of strings | Comment prefixes recognised (§8.3). |
| `strict_ignores` | boolean | Ignore warnings are exit 2. |
| `raw_calls` | list | `{Mod, :fun}`, `{Mod, :fun, arity}`, `{Mod, :fun, arity, [pos]}`: arguments never mutated (Mutare `:raw`). `Mod` may be `:*`. |
| `skip_calls` | list | Same shapes without positions: the call, its arguments and its piped upstream are never mutated (Mutare `:skip`). |
| `arid_calls` | list | Extra calls whose arguments the inner lane skips (§9.1). |
| `timeout` | keyword | `multiplier` (float > 1.0), `min_ms` (pos int). §10.7. |
| `env` | list of `{name, template}` | OS env for each worker, set through `:peer` `env:` before config loads. `${NAME}` is the controller's value (empty if unset), `{worker}` the worker index or `boot`. |
| `worker_setup` | `:test_alias` or list of strings | Mix tasks run once per worker before app start. `:test_alias` = the steps of the project's `test` alias other than `test` (notbot: `ecto.create --quiet`, `ecto.migrate --quiet`). |
| `cache` | boolean | Per-mutant result cache (§7.3). |
| `refuse_env` | `:secrets`, list of regex strings, or `[]` | A run refuses (exit 2) when a set, non-empty env var name matches. Names only are printed. `:secrets` = notbot's pattern (`API_KEY`, `TOKEN`, `SECRET`, `PASSWORD`, `PASSWD`, `CREDENTIAL`, `PRIVATE_KEY`, `ANTHROPIC`, `OPENAI`, `XAI_`, `AWS_`). |

Config fingerprint: SHA-256 over the validated config (canonical `term_to_binary` of the
sorted keyword), Juggernaut's version, Elixir/OTP versions and `mix.lock`. The
`JUGGERNAUT_BASE` override is applied after fingerprinting: the base chooses which
mutants run, not how one is judged, so it never invalidates cached results.

Loading (E1): a file that does not evaluate (syntax error, raise, throw, exit) is also a
config error; a `paths` entry that is not a directory is `:paths entry "src" does not exist`.
`operators` names are checked against `Juggernaut.Operators.Catalog`. Nested groups are
returned in schema order (`thresholds: [core:, changed:, per:]`, `timeout:
[multiplier:, min_ms:]`). `Config.refused_env/2` and `check_env/2` apply `refuse_env`;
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
    "scope": {"kind": "changed", "base": "main", "files": 3},
    "commit": "84d4297", "dirty": true,
    "counts": {"mutants": 412, "killed": 380, "survived": 9, "no_coverage": 1,
               "timeout": 2, "ignored": 18, "equivalent": 1, "compile_error": 1,
               "harness_error": 0, "pending": 0, "reused": 120},
    "kill_kinds": {"assertion": 301, "exception": 70, "timeout": 2, "crash": 1, "boot": 8},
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
    "reused": {"results": 120, "recorded_ms": 51200, "basis": "recorded durations of the reused results"}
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
- `nearest_miss`: the covering test that executed the mutated site most times and passed;
  `null` when nothing covered it.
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
  --run RUN --page 2 --format agent"`.
- `check` and `explain` emit `"kind": "check"` / `"kind": "explain"` with the same mutant
  object shape (an explained killed mutant adds `killed_by` and `kill_kind`).
- Errors (exit 2/3) emit `{"format":1,"kind":"error","exit_code":2,"error":{"type":"config",
  "message":"...","file":".juggernaut.exs"}}`.

### 5.3 NDJSON stream (`--stream`), format 1

One compact JSON object per line on stdout. Every event has `v` (1), `event`, `run_id`,
`t_ms` (ms since run start). The same lines are written to `runs/<id>/events.ndjson`.

| `event` | Extra keys |
| --- | --- |
| `run_started` | `lane`, `scope`, `commit`, `dirty`, `seed`, `workers`, `config_fingerprint` |
| `phase_started` / `phase_finished` | `phase`, (`duration_ms` on finished) |
| `plan` | `mutants`, `by_file` (`{path: n}`), `ignored`, `reused` |
| `worker` | `worker`, `state` (`up`, `recycled`, `down`), `reason`, `duration_ms` |
| `mutant` | `id`, `file`, `line`, `operator`, `status`, `kill_kind`, `selection`, `tests`, `duration_ms`, `worker`, `reused` |
| `survivor` | `survivor`: the full agent survivor object (§5.2); follows its `mutant` line |
| `warning` | `code`, `message`, `file`, `line` |
| `run_finished` | `verdict`, `exit_code`, `counts`, `durations_ms` |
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
| `pending` | `Pending` | partial/streaming export, budget |

Per mutant, extra keys go in one `"juggernaut"` object: `key`, `kill_kind`, `selection`,
`reused_from`, `worker`. `mutatorName` is the family name; `description` is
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
- `rhash`: first 12 hex of SHA-256 of the replacement rendered with
  `Sourceror.to_string(locals_without_parens: [])`, comments stripped.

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
                              and a fresh one started; nothing is deleted)
  lock                        checkout lock (§7.1)
  sandbox/                    persistent mirror, compiled in place (§10.2)
  sandbox.json                per-file {hash, size, mtime} of synced inputs; schemata hashes
  schemata/<Module>.etf       switch ↔ key map, line ranges per switch (poison map)
  coverage/index.etf          coverage index (§10.5)
  cache/results.json          per-mutant result cache (§7.3)
  history/runs.ndjson         one summary line per finished run, append-only
  runs/<run_id>/run.json      the Run (§14.1) without mutants/results
  runs/<run_id>/mutants.ndjson  one {mutant, result} per line
  runs/<run_id>/events.ndjson   the NDJSON stream
  runs/<run_id>/mutation.json   mutation-testing-elements export
  runs/<run_id>/harness.log     worker stderr and diagnostics
  report/index.html           last dashboard
  server/server.json          {"port","token_file","pid","started_at","workers"}
  server/token                random 32 bytes hex, mode 0600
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
`{"format","run_id","pid","os_pid","host","started_at"}`. It is never visible half-written:
the record is written to a temporary file that is then hard-linked to `lock` (a link fails
when `lock` exists, so exactly one of several concurrent acquirers creates it). A held
lock is exit 3 naming the holder and the lock path. A stale lock is replaced, and the
replaced holder is returned so the caller warns about it. Stale means:

- same host: the holder OS pid is gone;
- another host: the lock file has not been modified for 5 minutes. Decision (E1): each
  `bin/dev` run is a fresh container with its own pid namespace and host name, so a pid
  from another container cannot be checked. A holder that runs longer than that calls
  `Store.Lock.refresh/1` at least once a minute (E6 runner, S1 server), which touches the
  file only while it still holds that run's record (it never creates it);
- the file is unreadable and was last modified at least 2 seconds ago (so a lock being
  written by another tool is not taken for an abandoned one); `replaced` is then
  `%{"unreadable" => true}`.

Replacing a stale lock is a compare-and-swap. The acquirer hard-links its record to
`lock.replace-<first 16 hex of SHA-256 of the stale record>`; only one acquirer that judged
that record stale succeeds. It checks that `lock` still holds the stale record and renames
its own record over it; the others judge again and find the new holder, or report the lock
as contended (exit 3). A marker left by a crashed acquirer is cleared once 2 seconds old.

The server holds the lock for its lifetime; clients attach instead of locking.

### 7.2 History record (`history/runs.ndjson`, format 1)

`{"format":1,"run_id","started_at","finished_at","actor","commit","dirty","dirty_hash",
"base","lane","scope","argv","config_fingerprint","juggernaut","elixir","otp","seed",
"workers","phases":[{"name","ms"}],"counts","kill_kinds","score","verdict","exit_code",
"reused":{"results","recorded_ms"},"recycles","selection":{"tests","file","suite","boot"}}`

- `actor` = `JUGGERNAUT_ACTOR` (trimmed) or `null` when unset or blank.
- `dirty_hash` = SHA-256 of `git diff HEAD` plus the contents of untracked files under
  `paths` and `test_paths`; `null` when clean.
- `base` is the run's `scope.ref`; `scope` is the scope kind; `recycles` is a count;
  `selection` counts results per selection reason. Summary fields (`counts`,
  `kill_kinds`, `score`, `verdict`, `exit_code`, `reused`) are `null` for a run without a
  summary. The record is built by `Store.History.record/1` from the `Run`.

### 7.3 Result cache (`cache/results.json`, format 1)

Keyed by canonical mutant key. Entry:

```json
{"status": "killed", "kill_kind": "assertion", "killed_by": "test/a_test.exs:42",
 "footprint": {"Elixir.A|f/2": "h…", "Elixir.B|g/1": "h…"},
 "tests": {"test/a_test.exs": "h…"}, "covering": ["test/a_test.exs:42"],
 "duration_ms": 31, "run_id": "…", "commit": "…"}
```

- Whole file is invalid (rebuilt empty) when its `globals` differ: config fingerprint,
  SHA-256 of `mix.lock`, of every file under `priv/`, of `test_helper.exs` and test support
  (`elixirc_paths(:test)` outside `lib`), and of `config/`.
- `footprint`: the `{module, fun/arity}` set executed by the killing (or, for a survivor,
  every covering) run with the mutant active, each with its function AST hash (SHA-256 of
  the Sourceror AST of all clauses, metadata stripped). Recorded in the peer by the probe
  recorder during that job.
- A `killed` entry stands while every footprint hash and the killing test file hash match.
- A `survived`/`no_coverage` entry stands while the mutated function's hash, every covering
  test file's hash match and the coverage index lists no new covering test.
- `weakening_patch?` (ported from notbot `gates/mutation_cache.ex`, same author): a diff since the entry's commit that changes
  test support or config, deletes a test module, adds a `skip` or excluded tag, or
  configures ExUnit inside a test module invalidates every entry.
- Written only when the working tree is clean under `paths`, `test_paths`, `config/`,
  `priv/` and `mix.lock` (clean-HEAD rule). The inner lane only reads. `--no-cache` and the
  release lane neither read nor write.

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
`Juggernaut.Mutant` for aliases. Parity compares by family and variant, not sentinel text.

### 8.2 Raw and skip calls

Resolved by alias-expanded module and function. A raw call's arguments are not walked; a
skipped call is not walked and offers no call-level mutants, and takes its piped upstream
with it. A route that matches nothing in a `--full` scan is a warning.

### 8.3 Ignore comments

Mutare's grammar under each prefix in `ignore_prefixes`
(`docs/research/mutare-operators.md`, "Ignore comment syntax"): line, `-start`/`-end`
regions, `-file`; filters `family` and `family:label`; precedence most specific filter,
then narrowest scope. Resolved by line from the file's comment list, not by the node that
carries the comment (deps:sourceror). Errors (unpaired or nested region, unknown label for
a known family) are exit 2. Warnings (directive that suppresses nothing, unknown family,
malformed filter, misspelt verb such as `mutare:ingore`) are reported and become exit 2
under `strict_ignores`. Ignored mutants stay in results with their reason and are not
compiled. New ignores (lines not present at the merge base) are listed in the summary.

### 8.4 Inner-lane reductions (I21)

Only in the inner lane, never on core files:

- Arid calls skipped: `Logger.*`, `IO.*`, `:telemetry.*`, `Kernel.raise/1,2` message
  arguments, `@doc`/`@moduledoc`, plus `arid_calls`.
- One mutant per line: the first by family order in the registry, ties broken by key.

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
7. **Baseline and probe** (§10.5): sharded run of the needed tests with the probe on;
   proves every worker's partition, records per-test durations and the coverage index.
   Skipped when the index is current for every mutant's file and the tests.
8. **Schedule and run** (§10.6-§10.8): order, pack, dispatch jobs; control; reconfirm;
   boot lane.
9. **Verdict** (`Juggernaut.Verdict`): merge reused and fresh results, apply thresholds.
10. **Record**: run files, history line, cache (gate lane, clean tree), MTE export, views.

Telemetry spans wrap the run and each phase; the NDJSON stream is fed from the same
events (§15).

### 10.2 Sandbox mirror (I8)

- Path `_build/juggernaut/sandbox/`, stable so Mix does not rebuild on path change
  (deps:mix-compile). It is a Mix project: `mix.exs`, `mix.lock`, `.formatter.exs`,
  `config/`, `priv/`, every `elixirc_paths(:test)` directory, `test_paths`, `test/support`.
- Sync copies a file when size, mtime or SHA-256 differ (content decides; mtimes are
  copied). Deleted files are deleted. Unchanged files are untouched so Mix stays
  incremental.
- Deps: `MIX_DEPS_PATH` points at the project's `deps/` (read-only use); the sandbox has
  its own `_build/test`, so deps compile once into it and again only when `mix.lock`
  changes.
- Mutants never touch the working tree; workers run with cwd = sandbox. Paths in stack
  traces under `sandbox/` map back to the project for test files (verbatim copies); lib
  locations always come from the mutator, never from compiled code.

### 10.3 Schemata (I9)

- Runtime switch: `:persistent_term` key `:juggernaut_active`, a small integer (0 = off),
  set at most once per job (deps:code-loading: well under 1 ms at notbot's process
  counts). Probe flag `:juggernaut_probe` (boolean), set once per worker phase.
- Expression sites: the enclosing clause body gets one hoisted read
  `jg_active = :persistent_term.get(:juggernaut_active, 0)`, and each site becomes
  `case jg_active do 17 -> <mutant 17>; 18 -> <mutant 18>; _ -> <probe hit>; <original> end`.
  The probe hit is `Juggernaut.Peer.Recorder.hit(site_index)` guarded by the probe flag.
- Pattern, guard and clause sites (lifted dispatch): `def f(a, b)` keeps its head and
  calls `__jg_f_2__(:persistent_term.get(:juggernaut_active, 0), a, b)`; the private
  helper holds each mutated clause guarded `when jg_active === 17`, placed before the
  original, and `clause_drop` adds `when jg_active !== 23` to the dropped clause. Exports
  never change (only private helpers are added), so `use`/struct dependents do not go
  stale (deps:mix-compile). Default arguments, `defmacro` and multi-head defaults follow
  Mutare's lifting rules; each case has a test.
- Module-body sites (module attributes, compile-time code) are not mutated: they run at
  compile time and cannot be switched. They are listed in `--dry-run` as `compile_time`.
- Rendering: Sourceror AST normalised to plain AST, rendered to source with
  `locals_without_parens: []`, comments stripped, with Mutare's formatter workarounds
  each covered by a regression test (deps:sourceror).
- Compile: `mix compile --no-verification` in the sandbox with `MIX_ENV=test`, type
  inference off through the option name validated against `Code.compiler_options/0` at
  start (deps:mix-compile). If `--no-verification` errors, retry once without it and warn.
  The compile is a subprocess in a one-shot run, and in-VM in the server (later
  optimisation, measured first).
- Only files with unresolved mutants get a metamutant; others are copied verbatim.

### 10.4 Poison isolation (I10)

A compile error's `file:line` maps to switches through `schemata/<Module>.etf` line
ranges; those mutants become `compile_error` and the module is re-rendered without them.
When no line maps (an inline DSL macro rejecting the selector), attribute by the macro
name on the error line. At most 5 rounds per module; then every mutant of that module is
`compile_error` with the diagnostic, and the run continues. Only error diagnostics are
read, never warnings. Ecto's `^(case ...)` pin form and the binding-drop case
(`[d] -> []`) are fixtures.

### 10.5 Workers, baseline and probe (I1-I3, I5, I7, I18, I19)

Worker start (`Juggernaut.Pool.Worker`, one GenServer per `:peer`):

- `:peer.start_link(%{connection: :standard_io, peer_down: :crash, wait_boot: 60_000,
  args: [~c"+S", n, ~c"-pa", ...code paths...], env: rendered env})` (deps:peer).
- Boot call (`Juggernaut.Peer.Boot.boot/1`, `:peer.call/5` with an explicit timeout):
  set cwd to the sandbox; start Mix in `:test`; load the project, `loadpaths` and
  `loadconfig` without compiling; run `worker_setup` tasks (DB connection errors retried
  4 times with backoff, then exit 3; never a kill); arm the recorder when probing; set the
  switch when this is a boot-lane worker; start the app; `ExUnit.start(autorun: false)`;
  require `test_helper.exs`; require test files with
  `Kernel.ParallelCompiler.require(files, return_diagnostics: true)`; build the test
  inventory (`{module, name}` → file, line, tags) from `__ex_unit__/0`; snapshot state.
- Partition: each worker's env is set before config loads; the boot asserts the
  partition the app actually uses (e.g. repo database name) matches.
- Output: test and app output is captured in the peer; the controller's stdout carries
  only our formats (deps:peer).

Job protocol (`Juggernaut.Peer.Runner.run_job/1`, serial per worker):

1. `ExUnit.configure` every key it relies on: `only_test_ids` (a `MapSet` of
   `{module, name}`), `max_failures: 1`, `seed`, `timeout`, `formatters:
   [Juggernaut.Peer.Formatter]`, `autorun: false` (deps:exunit).
2. Set switch; `ExUnit.run(modules)` with only the selected tests' modules; reset switch
   to 0.
3. Verify the number of tests run equals the number selected (excluded tags counted
   separately); a mismatch is `harness_error`.
4. Restore: app env per app, `System.get_env` (set back and delete added keys),
   app-owned `persistent_term` keys whose value changed (never `telemetry` or other
   libraries' keys; deps:telemetry).
5. Health check: registered names, supervisor children and restart counts, ETS table set,
   Logger level and handlers, leftover `:sql_sandbox_owner` processes, ExUnit config,
   loaded modules, process and port counts. Drift: recycle the worker after reporting the
   result. A canary job (switch 0, one fast test) every 200 jobs.
6. Return per-test outcomes from the formatter: `{id, state, time_us}`, plus the
   footprint when asked.

Baseline and probe:

- Tests needed = tests in test files that cover any planned mutant's module per the
  current index, or every test when the index is missing or invalid.
- Sharded across workers by test id, longest first by recorded duration (I14), with the
  probe flag on. Every worker runs at least one shard (partition check, I19).
- A failing test in the baseline is re-run once on the same worker; still failing: exit 3
  listing tests and workers (flaky baseline). Atom table and memory are recorded.
- Recorder (`Juggernaut.Peer.Recorder`): ETS tables created before app start, so boot
  hits are recorded (boot set). A hit stores `{site, label}` where label is resolved in
  this order: the process's own ExUnit label `{module, test_name}` (ExUnit sets it with
  `Process.set_label/1` in `spawn_test_monitor`); the labels of `$callers`; for code
  inside `handle_call/3` of a module using GenServer, the label of the caller pid stored
  by instrumentation (`$juggernaut_from`, set at clause entry in probe mode only); none.
  `setup_all` and `on_exit` labels map to the whole file.
- Coverage index (`coverage/index.etf`): site → `{tests, files, :suite | nil, boot?}`;
  per-test durations; keyed by SHA-256 of each lib module source and each test file.
  Refresh: re-probe tests in changed test files and tests that covered changed modules;
  any change to test support, `test_helper.exs`, `config/` or `mix.lock` re-probes all.
- Selection per site: labelled hits → those tests (`tests`); unlabelled hits → whole
  file when every unlabelled hit is provably confined to one file's module run, else the
  whole suite (`suite`) (Mutare's rule; the proof method is chosen in E5 and pinned by
  the timer, cast and PubSub fixtures); boot set → `boot` (§10.8); no hits →
  `no_coverage`, no job.

### 10.6 Scheduling (I14)

- Tests within a job: the previous killer (cache or last run) first, then ascending
  recorded duration. `max_failures: 1` ends the job at the first kill.
- Jobs: estimated cost = sum of selected tests' recorded durations; dispatched longest
  first (LPT) to the first idle worker. Boot-lane jobs are queued separately.
- `--max-mutants N` takes the first N in dispatch order; `--budget` stops dispatch when
  elapsed. Unrun mutants are `pending`.

### 10.7 Statuses, kill kinds, timeouts

- Per-test ExUnit `timeout` = `max(min_ms, multiplier × recorded test time)`. Job
  deadline = `max(min_ms, multiplier × estimated cost) + 2 s`; past it the controller
  kills the worker: status killed, kind `timeout`, worker recycled.
- Kill kind from the first failing test's state (deps:exunit table): `ExUnit.AssertionError`
  → `assertion`; other exception or throw → `exception`; `ExUnit.TimeoutError` →
  `timeout`; `{:EXIT, pid}` reason → `crash`; worker death with the switch set
  (`peer_down: :crash`: `System.halt`, `:init.stop`, VM abort, exit 137, atom table) →
  `crash`; app start failure in the boot lane → `boot`.
- A job that raises in the peer outside the tests, a selected-count mismatch, or a
  worker death with the switch at 0 is `harness_error` (retried twice on a fresh worker
  first).
- Statuses: `killed`, `survived`, `no_coverage`, `ignored`, `equivalent`,
  `compile_error`, `harness_error`, `pending`. Score = killed / (killed + survived +
  no_coverage) × 100, where `timeouts: :survived` moves timeout kills to survived and
  `no_coverage: :fail` additionally fails the gate on any NoCoverage.
- Gate rules (`Juggernaut.Verdict`): every scored core mutant killed (≥ `core`
  threshold, default 100); each non-core file (`per: :file`) or the run (`per: :run`)
  at least `changed`; any `pending` → `incomplete`; any `harness_error` → error (exit 3).

### 10.8 Control, reconfirm, boot lane (I7, I17)

- Control (gate, release): after a kill, rerun the killing tests with switch 0 on the same
  worker and seed. Fails: recycle, rerun mutant then control on a fresh worker; the fresh
  worker's verdict stands. Control fails there too: `harness_error` "test fails without
  the mutant".
- Reconfirm (gate, release): a survivor on a core file is rerun on a fresh worker with
  every test file that covers its module. Killed there: status killed, selection
  `reconfirm`, and a selection miss recorded for `profile`.
- Boot lane: each boot-set mutant runs on a fresh worker (partition `{worker}` = `boot`)
  with the switch set before app start. App fails to start: killed `boot`. Otherwise the
  whole suite runs with `max_failures: 1`. Boot workers count toward `workers`.

### 10.9 Hot loading (server and watch)

After a recompile, for each changed beam: `:code.soft_purge/1`, then load; if soft purge
returns false, recycle the worker (deps:code-loading). A changed test file recycles the
workers. Load the metamutants of one compile unit with `:code.atomic_load/1`.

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
  (no new dependency), debounces 300 ms, and queues an inner-lane run of the changed
  clauses.

## 13. notbot mapping

| notbot today | Juggernaut |
| --- | --- |
| `.mutare.exs` `call_routes: [{Ecto.Query, :from, :raw}, {Ecto.Schema, :schema, :raw}, {Ecto.Schema, :embedded_schema, :raw}]` | `raw_calls: [{Ecto.Query, :from}, {Ecto.Schema, :schema}, {Ecto.Schema, :embedded_schema}]` |
| 35 `# mutare:ignore[...]` comments in `lib/` (the plan counts 36) | unchanged: `mutare:ignore` is in `ignore_prefixes` by default; families and labels identical |
| `.gates.exs` `mutation.core` (10 files) | `core:` the same file paths |
| `.gates.exs` `mutation.min_score: 80` | `thresholds: [changed: 80, per: :file]` |
| `.gates.exs` `mutation.excluded` | `exclude:` the same paths |
| `.gates.exs` `mutation.paths: ["lib", "credo", "gates"]` | `paths:` the same |
| gate: NoCoverage fails, timeouts count as survivors | `no_coverage: :fail`, `timeouts: :survived` |
| gate: kill in doubt is a survivor | control re-run; a doubtful kill becomes `harness_error` (exit 3), never killed |
| `GATES_BASE` (default main, then origin/main) | `JUGGERNAUT_BASE`, or `base:`; notbot's wrapper may pass `GATES_BASE` through |
| secret-name refusal (`mutation_scope.ex`) | `refuse_env: :secrets` (same pattern) |
| `MIX_TEST_PARTITION` per checkout (`bin/dev`) | worker env `${MIX_TEST_PARTITION}_jg{worker}`, DB `notbot_test_<checkout>_jg<i>` |
| test alias `ecto.create`, `ecto.migrate` | `worker_setup: :test_alias` |
| pool `schedulers_online * 2` | `worker_schedulers: 2` → pool 4 per worker; 8 workers + boot ≈ 36 connections [E] |
| `cover/mutation-cache.json` (per file) | per-mutant cache in `_build/juggernaut/cache` (the file cache stays notbot's until cutover) |
| reports in `cover/mutation.json` | `runs/<id>/mutation.json`; `--output cover/mutation.json` keeps the old path |

The resulting notbot `.juggernaut.exs`:

```elixir
[
  paths: ["lib", "credo", "gates"],
  exclude: [...same as .gates.exs mutation.excluded...],
  core: [...same 10 files...],
  thresholds: [core: 100, changed: 80, per: :file],
  no_coverage: :fail,
  timeouts: :survived,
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
| `Juggernaut.CLI`, `.CLI.Task` (behaviour: `cli/0`, `execute/3`), `.CLI.Options`, `.CLI.ExitCode` | Shared argv parsing, `--help`, format selection, error reporting, exit mapping (`exit({:shutdown, code})`). | E1 |
| `Juggernaut.Install` | The installer's file edits as pure functions (config template, `.gitignore`, `AGENTS.md` section). | E1 |
| `Juggernaut.Operators.Catalog` | The 47 family names and their categories; `operators:` and ignore filters are checked against it; E2's `Operators.Registry` registers exactly these names. | E1 |
| `Mix.Tasks.Juggernaut*` | Thin: parse, call the API or a view, exit. No logic. | E1-V2, S1 |
| `Juggernaut.Store`, `.Store.Codec`, `.Store.Layout`, `.Store.Runs`, `.Store.History`, `.Store.Lock` | Files of §7 (§14.2). `Store.Writer` (the process that serialises `events.ndjson`, history and cache writes) lands with the runner. | E1, E6 |
| `Juggernaut.Telemetry` | Event names, span and event helpers, a forwarding handler (§15). The NDJSON/history handler feeding `Store.Writer` lands with the runner. | E1, E6 |
| `Juggernaut.Run`, `.Mutant`, `.Result`, `.TestRef`, `.Summary`, `.Phase` | Data structs (§14.1). | E1 |
| `Juggernaut.Plan`, `.Plan.Git`, `.Plan.Hunks` | Scope resolution; git via `System.cmd` behind a behaviour for tests. | E2 |
| `Juggernaut.Mutator`, `.Mutator.Context`, `.Mutator.Walk`, `.Operator`, `.Operators.<Family>` (47), `.Operators.Registry` | Sites and mutants. | E2 |
| `Juggernaut.MutantId`, `.Ignore`, `.Routing`, `.Diff` | Keys and short ids, ignore grammar, raw/skip, unified diff over the original text (`Sourceror.patch_string/2`). | E2 |
| `Juggernaut.Sandbox`, `.Sandbox.Sync` | Mirror. | E3 |
| `Juggernaut.Schemata`, `.Schemata.Render`, `.Schemata.Lift`, `.Schemata.Compile`, `.Schemata.Poison` | Metamutants, compile, poison. | E3 |
| `Juggernaut.Pool` (Supervisor), `.Pool.Worker` (GenServer, owns one `:peer`), `.Pool.Env` | Warm pool. | E4 |
| `Juggernaut.Peer.Boot`, `.Peer.Runner`, `.Peer.Formatter`, `.Peer.Snapshot`, `.Peer.Health`, `.Peer.Recorder`, `.Peer.Switch` | Code that runs inside workers. Never mutated (excluded by default even when Juggernaut tests itself). | E4-E5 |
| `Juggernaut.Coverage`, `.Coverage.Index`, `.Coverage.Selection` | Index and selection rules. | E5 |
| `Juggernaut.Runner`, `.Runner.Schedule`, `.Runner.Job`, `.Runner.Classify`, `.Runner.Control`, `.Runner.BootLane`, `.Verdict` | Jobs and verdict. | E6 |
| `Juggernaut.Cache`, `.Cache.Footprint`, `.Cache.Weakening`, `.Triage` | Reuse and triage. | E7 |
| `Juggernaut.View` (options, survivor listing, paging, excerpts, shared text), `.View.JSON` (ordered objects, UTF-8 scrub), `.View.Human`, `.View.Live` (the live terminal view, a reducer over run events), `.View.Agent`, `.View.Stream`, `.View.Markdown`, `.View.Github`, `.View.MTE` | Formats. | V1 |
| `Juggernaut.View.Explain`, `.View.Survivors`, `.View.History`, `.View.Profile`, `.View.Compare`, `.Compare`, `.Import.MTE`, `.CLI.Inputs` | Analysis views; `Compare` pairs and scores two sides; `Import.MTE` reads a report as a side; `CLI.Inputs` loads a run and the view options (config, sources, test files) for the tasks. | V2 |
| `Juggernaut.Report` (reads the store, writes the page), `.Report.Data` (the embedded document), `.Report.Overview`, `.Report.CodeMap`, `.Report.Tests`, `.Report.Trends`, `.Report.Html`, `.Report.Assets` (`assets/report.css`, `report.js`, read at compile time) | Dashboard. | V3 |
| `Juggernaut.Server`, `.Server.Queue`, `.Server.Protocol`, `.Server.Client`, `.Watch` | Daemon. | S1 |

Processes (all in the controller VM unless noted):

```
mix juggernaut (task process)
└── Juggernaut.Run.Supervisor (one_for_all, started per run or by the server)
    ├── Juggernaut.Store.Writer      (GenServer: serialises events.ndjson, history, cache writes)
    ├── Juggernaut.Pool              (Supervisor, one_for_one)
    │   └── Juggernaut.Pool.Worker × N  (GenServer; links its :peer; restarts are recycles)
    └── Juggernaut.Runner            (GenServer: queue, dispatch, deadlines, control)
Juggernaut.Server (S1) owns one Run.Supervisor for its lifetime, plus Server.Queue and an
acceptor; each client connection is a Task.
peer node: Juggernaut.Peer.* modules, the project's app, ExUnit server
```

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
  status: :killed | :survived | :no_coverage | :ignored | :equivalent | :compile_error | :harness_error | :pending,
  kill_kind: :assertion | :exception | :timeout | :crash | :boot | nil,
  selection: :tests | :file | :suite | :boot | :reconfirm | :none,
  tests: [Juggernaut.TestRef.t()], killed_by: Juggernaut.TestRef.t() | nil,
  nearest_miss: %{test: String.t(), site_hits: pos_integer()} | nil,
  duration_ms: non_neg_integer(), worker: non_neg_integer() | :boot | nil,
  reused_from: String.t() | nil, control: :passed | :recovered | :skipped | nil,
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
  failures: [%{rule: :core | :changed | :no_coverage | :incomplete, file: String.t() | nil,
               mutant_id: String.t() | nil, score: float() | nil, threshold: number() | nil}],
  new_ignores: [map()], triage_claims: [map()],
  reused: %{results: non_neg_integer(), recorded_ms: non_neg_integer()},
  wall_ms: non_neg_integer()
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
  summary: Juggernaut.Summary.t() | nil, recycles: [%{worker: non_neg_integer() | :boot, reason: String.t()}]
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
  `:reused`). `Summary.new_ignores` and `triage_claims` hold string-keyed maps, exactly
  as the agent JSON shows them (§5.2).
- `Result.scored?/1` is true for `killed`, `survived`, `no_coverage`.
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
| `Store.Layout.ensure(root)` | `{:ok, :created \| :current \| {:moved, old_path}} \| {:error, infrastructure}` (a store moved aside in the same second as an earlier one gets `-2`, ...); and one path function per entry of §7 (`run_file/2`, `history_file/1`, `report_file/1`, ...) |
| `Store.Layout.check(root)` | `:ok \| {:error, infrastructure}`; whether `root` has the current `LAYOUT` |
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
| `[:juggernaut, :phase, :start \| :stop \| :exception]` (span) | `duration` | `run_id`, `phase` (`:config`, `:plan`, `:mutate`, `:sync`, `:compile`, `:pool_boot`, `:probe`, `:mutants`, `:boot_lane`, `:report`) |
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
    under cwd, a test that leaks a named process.
  - `ecto_app`: Ecto SQL + Postgrex on `nbdev-db`, database
    `jg_fixture_ecto_test${MIX_TEST_PARTITION}`, `Sandbox` manual mode, async DataCase,
    `Ecto.Query.from` routed raw, a schema, a migration, the `^(case ...)` pin form.
    Its deps (ecto_sql, postgrex) follow the same age rule and get a note in
    `docs/dependencies/fixtures.md` before use. Tagged `:db`; runs when `DB_HOST` is set.
- Fixture tests are tagged `:fixture`; `mix precommit` runs them. They run
  `mix juggernaut` in the fixture via `System.cmd` and assert on agent JSON and exit codes.
- Every test asserts behaviour; no assertion-free tests. `start_supervised!/1` for
  processes; no `Process.sleep/1` (monitor or `:sys.get_state/1`).
- Quality bar per commit: `mix precommit` (format, compile `--warnings-as-errors`, credo
  `--strict`, tests with coverage, CRAP ≤ 12, ideal 4). The compile also passes with
  Igniter removed, and the installer then exits 2: `bin/dev bin/check-without-igniter`
  (release check).
- Mutation of Juggernaut itself: core modules (`Config.Schema`, `MutantId`, `Ignore`,
  `Verdict`, `Runner.Classify`, `Cache`, `Cache.Weakening`, `Plan.Hunks`) held to 100%,
  others 80%, first under Mutare, later under Juggernaut. One mutation job at a time
  across notbot and Juggernaut (shared `nbdev-db`).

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
| **S1** server and watch | §12 | One pool only (a second server exits 2); an attached run equals a standalone run on `plain_lib`; token required; `refuse_env` re-checked per request; FIFO queue; idle timeout releases the pool; watch runs the inner lane on a saved change. |
| **N1** notbot parity (verification, no notbot commits) | run in notbot's `bin/dev` with Juggernaut as a path dependency in a scratch copy | `--dry-run --full` inventory per family against Mutare on notbot's 10 core files (differences explained); all 35 ignores resolve; a gate run on the core at a recorded commit: no "Mutare killed, Juggernaut survived" on core; `compare --mutare` against a same-commit Mutare report; phase clocks recorded in history. One mutation job at a time. |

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
