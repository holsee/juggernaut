# mutation-testing-elements report schema

Not a Hex dependency. This is the JSON format Juggernaut exports (`--format json` export
and `mix juggernaut.report` data). `mix juggernaut.compare --mutare REPORT.json` imports it,
because Mutare 0.5.1 and Stryker write it. Nothing is fetched at run time. The HTML
dashboard is our own and makes no external requests. We do not embed Stryker's web
component, which would be a JavaScript bundle to vendor.

Sources:
- Schema: <https://github.com/stryker-mutator/mutation-testing-elements/blob/master/packages/report-schema/src/mutation-testing-report-schema.json>,
  read on 2026-11-23. It matches npm `mutation-testing-report-schema` 3.9.0 (latest,
  published 2026-07-27). A `:line` reference below is to that JSON file.
- States and metrics: <https://stryker-mutator.io/docs/mutation-testing-elements/mutant-states-and-metrics/>.
- Mutare's writer: `mutare/lib/mutare/report/json.ex` and
  `mutare/lib/mutare/result/status.ex` (Mutare 0.5.1, MIT).
- A real Mutare report: notbot `cover/mutation.json`.

## Top level (`MutationTestResult`, JSON Schema draft-07)

- Required: `schemaVersion`, `thresholds`, `files` (`:7`).
- `schemaVersion`: a string matching `^([1-2])(\.(([1-9]\d*)|0)){0,2}$`, so `"1"`, `"2"`,
  `"2.0"` and `"2.0.0"` (`:13-18`). Mutare writes `"1.0"`
  (`mutare/lib/mutare/report/json.ex:21`). Juggernaut writes `"2"` and reads 1 and 2.
- `thresholds`: `{high, low}`, both required integers from 0 to 100 (`:152-173`). Mutare
  writes `high: 80, low: 60` by default, or both equal to `--min-score`
  (`json.ex:26-27`, `:59-64`). Ours come from the configured thresholds.
- `files`: an object keyed by **file path relative to the project root**. Each value
  (`FileResult`) requires `language`, `source` (the whole original file) and `mutants`
  (`:19-111`). `language` is a Prism highlighting name. We write `"elixir"`, as Mutare
  does.
- Optional: `config` (free-form), `testFiles`, `projectRoot`, `performance`, `framework`,
  `system` (`:9-12`, `:113-303`).
  - `performance` requires `setup`, `initialRun` and `mutation`, in milliseconds
    (`:179-198`). We fill it from our recorded phase clocks.
  - `framework` requires `name`. It may hold `version`, `branding.homepageUrl` and
    `dependencies` (`:199-240`).
  - `system` requires `ci` (a boolean). It may hold `os.platform`, `cpu.logicalCores` and
    `ram.total` in MB (`:241-303`).

## Mutant (`MutantResult`, `:37-103`)

- Required: `id` (a string), `mutatorName`, `location`, `status`.
- `location`: `{start: {line, column}, end: {line, column}}`, both 1-based, with start
  inclusive and end exclusive (`:305-337`). This is the same convention as
  `Sourceror.Range` (see sourceror.md).
- `status`, exactly one of: `Killed`, `Survived`, `NoCoverage`, `CompileError`,
  `RuntimeError`, `Timeout`, `Ignored`, `Pending` (`:88-93`).
- Optional:
  - `replacement`: the code that was applied;
  - `description`;
  - `statusReason`: the failure message for a kill, or the error for an error status;
  - `duration`: **net** test time in ms, without framework overhead (`:55-58`);
  - `coveredBy` and `killedBy`: test ids. They should be filled, even with only the first
    killing test;
  - `testsCompleted`;
  - `static`: a mutant that is active at load time (`:84-87`). This is the closest schema
    concept to our boot lane: set `static: true` for boot-lane mutants.
- `mutants` has `uniqueItems: true`. Two mutants that serialise identically are invalid,
  so the `id` must make each one distinct.
- The schema does not set `additionalProperties: false` on a mutant, so extra keys are
  allowed. Mutare adds `position`, `testSelection` and `partition`
  (`json.ex:91-124`). We add our own keys under one `juggernaut` object per mutant (kill
  kind, selection reason, cache source), so they cannot collide with future schema fields.

## Test files (`testFiles`, `:113-151`)

- An object keyed by test file path (or class name). Each value requires `tests`, a list
  of `{id, name}` with an optional `location` whose `end` is optional (`:338-351`).
  `source` is optional.
- `killedBy` and `coveredBy` refer to these test ids. We use a stable id such as
  `test/foo_test.exs:42`, so the killing test is shown with its file and line.

## Metrics (Stryker definitions)

- detected = killed + timeout
- undetected = survived + no coverage
- covered = detected + survived
- valid = detected + undetected
- invalid = runtime errors + compile errors
- total = valid + invalid + ignored + pending
- **mutation score = detected / valid x 100**
- score on covered code = detected / covered x 100

So `NoCoverage` counts against the score, while `CompileError`, `RuntimeError`, `Ignored`
and `Pending` are outside it.

## Mapping Mutare's statuses (for `compare --mutare`)

Mutare has eight internal statuses, and its writer maps them to schema statuses
(`mutare/lib/mutare/result/status.ex:78-153`):

| Mutare status | Schema status | Mutare: kill? | Mutare: scored? | Note |
| --- | --- | --- | --- | --- |
| `killed` | `Killed` | yes | yes | |
| `timeout` | `Timeout` | yes | yes | |
| `atom_exhausted` | `Timeout` | yes | yes | Atom table exhausted; no dedicated schema status. |
| `survived` | `Survived` | no | yes | |
| `no_coverage` | `NoCoverage` | no | **no** | Mutare leaves it out of its own score; Stryker counts it. |
| `ignored` | `Ignored` | no | no | `statusReason` carries the ignore reason. |
| `poisoned` | `CompileError` | no | no | The mutant broke the metamutant's compile. |
| `harness_error` | `RuntimeError` | no | no | No verdict; `statusReason` holds the diagnostic. |

Consequences for import and parity:

- **Mutare's own score and the Stryker score differ** whenever there are `NoCoverage`
  mutants: Mutare leaves them out of the denominator (`status.ex:116-124`), and Stryker
  counts them. `compare` must say which formula each number uses. Juggernaut follows the
  Stryker definition, so NoCoverage counts against the score.
- **Mutare ids are run-local integers** (`"id":"100"`, from `site.id`; `json.ex:105`).
  They are not stable across runs or tools. To pair a Mutare mutant with a Juggernaut
  mutant, match on file, `location`, `mutatorName` (Mutare writes the family atom, for
  example `"atom"` or `"return_value"`) and `replacement`. Report the ones left unpaired.
- A Mutare `Killed` with a `statusReason` may be a **doubtful kill**: the partition it ran
  on failed with no mutant active (`json.ex:127-141`). notbot's gate already treats it as
  "in doubt" (`notbot/gates/mutation_verdict.ex:100-104`). Import it as killed, flagged
  in doubt.
- Mutare 0.5.1 writes no `killedBy`, `coveredBy`, `testsCompleted`, `description`,
  `performance`, `framework` or `config`. notbot's report on 2026-11-23 has none of them,
  and has `statusReason` on 3 of 205 mutants. Kill-attribution parity is therefore not
  possible from a Mutare report: compare only statuses and counts.
- A Mutare report written before its run finished marks the missing mutants `Pending`
  (`json.ex:5`). A comparison must refuse, or clearly label, an input that contains
  `Pending`.
- Mutare encodes with Elixir's built-in `JSON.encode!/1` (`json.ex:56`), not Jason. Read
  it as ordinary JSON.

## Mapping Juggernaut's statuses and kill kinds to the schema

| Juggernaut status / kill kind | Schema status |
| --- | --- |
| killed: `assertion`, `exception` | `Killed` |
| killed: `timeout` | `Timeout` |
| killed: `crash` (peer or VM died with the mutant active) | `Killed`, with `statusReason` naming the crash |
| killed: `boot` (the app would not start with the mutant active) | `Killed`, `static: true` |
| `compile` (the mutant was isolated as poison) | `CompileError` |
| survived | `Survived` |
| no coverage | `NoCoverage` |
| ignored or triaged equivalent | `Ignored`, with `statusReason` the reason |
| unproven (not decided: poison isolation's compile budget ran out before it was proven either way) | `Pending`, with `statusReason` the reason |
| infrastructure or harness error (exit 3, never a verdict) | `RuntimeError` |
| not run yet (partial or streaming export) | `Pending` |

The kill kind itself goes in the `juggernaut` extension object. Mutare maps
`atom_exhausted` to `Timeout`; a crash kill can be mapped either way, and the design must
choose and document one.

## Validation in our tests

A JSON-Schema validator would be a new dependency. The export tests can instead check the
schema's required keys, enums and patterns directly with ExUnit assertions, against a copy
of the schema file kept under `test/fixtures/`, so a schema update is a visible diff.
Before release, the exported JSON can be checked once against the official schema with
any validator inside the dev container.
