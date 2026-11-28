# Juggernaut

Fast mutation testing for Elixir, built for people and for coding agents.

Juggernaut changes your code in small ways (a `>` becomes `>=`, a `true` becomes `false`,
a clause is dropped) and checks that your tests notice. Each change is a *mutant*; a
mutant your tests fail on is *killed*, one they pass with has *survived*: a place where
the tests do not pin the behaviour down.

It is fast because it compiles every mutant of a file once (switched on and off at run
time), keeps a warm pool of test nodes instead of starting `mix test` per mutant, runs
only the tests that reach each mutant, and reuses results that nothing has changed since.
Every run is recorded, so you can see what changed, where the time went and how much the
reuse saved (always from recorded durations, and labelled as such).

Status: `0.3.0`, pre-1.0. Elixir 1.20, OTP 29.

## Install

With [Igniter](https://hex.pm/packages/igniter) in the project:

```sh
mix igniter.install juggernaut
```

This adds `{:juggernaut, "~> 0.3", only: [:dev, :test], runtime: false}`, writes a
`.juggernaut.exs` (Ecto projects get the Ecto query macros as `raw_calls`), and ignores
`/_build/juggernaut/` unless `_build` is ignored already. Running it again changes
nothing. Options of `mix juggernaut.install`:

- `--agents` writes a marked section into `AGENTS.md` telling coding agents how to use
  Juggernaut (replaced in place on later runs), and the agent skill
  `.claude/skills/juggernaut/SKILL.md`: how to choose a lane, read the agent output,
  kill survivors, tell when a fresh boot or the integration tests are needed, and what an
  agent never does (written again when it differs from the installed version's).
- `--from-mutare` converts the call routes of an existing `.mutare.exs`.

Without Igniter, add the dependency to `mix.exs` by hand:

```elixir
def deps do
  [
    {:juggernaut, "~> 0.3", only: [:dev, :test], runtime: false}
  ]
end
```

Everything else works without Igniter: `.juggernaut.exs` is optional, and
`mix juggernaut.install --agents` writes the agent guidance. The rest of the installer
then says how to add Igniter and exits 2.

### Upgrading

- **0.2 to 0.3:** no configuration changes. Run `mix juggernaut.install --agents` again
  to refresh the agent skill (it works without Igniter now).
- **0.1 to 0.2:** no configuration changes. New keys (`spares`, `test_lanes`) have
  defaults. Run `mix juggernaut.install --agents` again to refresh the agent skill.
- **A path dependency on a read-only checkout** (for example `path: "../juggernaut"`
  mounted read-only into a container): the first compile after an upgrade can fail with
  `could not touch "lib/juggernaut/...": read-only file system`. On an incremental
  build Mix touches the dependency's changed source files, and it cannot do that on a
  read-only mount. Rebuild the dependency whole, once per environment that has a build:

  ```sh
  MIX_ENV=dev  mix deps.compile juggernaut --force
  MIX_ENV=test mix deps.compile juggernaut --force
  ```

  A Hex dependency, or a writable checkout, is not affected.
- **0.2 to 0.2.1:** no configuration changes. The first run rebuilds the sandbox once (its
  dependencies and the project), so it takes longer than the runs after it: sandboxes built
  before 0.2.1 compiled without the project config.

## Configure

`.juggernaut.exs` is optional; every key has a default. The common ones:

```elixir
[
  paths: ["lib"],                                # what to mutate
  core: [MyApp.Billing, "lib/my_app/auth/**"],   # held to the core threshold
  thresholds: [core: 100, changed: 80, per: :file],
  base: "main",                                  # the git ref "changed" is measured against
  workers: :auto,                                # pool size
  timeouts: :killed,                             # :survived counts a kill only by timeout as a survivor
  no_coverage: :count,                           # :fail fails the gate on any mutant no test reaches
  raw_calls: [{Ecto.Query, :from}],              # calls whose arguments are never mutated
  env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}],  # per worker
  cache: true
]
```

The file is validated: a wrong key or value names the key, its path and what was
expected, and exits 2. Each worker gets its own `MIX_TEST_PARTITION`, so a Phoenix or Ecto
project's test database is per worker; the steps of your `test` alias (such as
`ecto.create`, `ecto.migrate`) run once per worker before its first job. A run refuses to
start while credential-like variables (`*_API_KEY`, `*TOKEN*`, `AWS_*`, ...) are set,
printing only their names (`refuse_env`). Every key, with its default, is described in
the [configuration guide](guides/configuration.md).

To keep a mutant out on purpose, say why in a comment:

```elixir
# juggernaut:ignore[string:empty] the empty suffix is covered by the parser tests
def suffix(text), do: text <> "!"

# juggernaut:ignore-start[collection] the order of words does not matter here
...
# juggernaut:ignore-end
```

`mutare:ignore` comments are read too. New ignores are listed in every summary.

## Run

```sh
mix juggernaut                          # gate: functions in files changed vs base
mix juggernaut --full                   # every file under paths
mix juggernaut --files lib/my_app/billing.ex
mix juggernaut --since HEAD~3           # only the clauses changed since a ref
mix juggernaut --lane inner             # fast, advisory: changed clauses, fail fast, no control re-runs
mix juggernaut --lane release --full    # everything, nothing reused
mix juggernaut --dry-run --full         # list the mutants; run nothing
```

Lanes: `inner` for the edit loop (advisory, reads the cache), `gate` (the default: every
operator, kills re-checked without the mutant, core survivors re-checked on a fresh
worker, cache read and written on a clean committed tree), `release` (no reuse).

Other flags: `--fail-fast`, `--max-mutants N` and `--budget 5m` (what is left is reported
as not run, never dropped silently), `--workers N`, `--no-cache`, `--seed N`, `--page N`
and `--per-page N`, `--output PATH`, `--strict-ignores`, `--no-server`. `mix help
juggernaut` lists them all; every task takes `--help`.

Output formats (`--format`, or `JUGGERNAUT_FORMAT`):

| Format | For |
| --- | --- |
| `human` | the terminal: a progress line, each survivor as it is found (diff, tests that ran, the command that re-checks it), then the summary |
| `agent` | one compact JSON document for coding agents (below) |
| `json` | the [mutation-testing-elements](https://github.com/stryker-mutator/mutation-testing-elements) report |
| `markdown` | pull requests and CI step summaries |
| `github` | GitHub Actions annotations on the survivors' lines |

`--stream` writes one JSON event per line as the run goes (with `--format agent` the last
line is the agent document). Machine formats write only their document to stdout.

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | the gate passed, or a read-only task succeeded |
| 1 | the gate failed, or the run is incomplete (mutants left unrun) |
| 2 | usage or configuration error: nothing was scored |
| 3 | infrastructure or harness error: never a verdict |

### Tests that run ExUnit themselves

A test that calls `ExUnit.run/0` (a conformance runner, say) inherits the ExUnit
configuration of the job it runs in, and Juggernaut sets `only_test_ids` and
`max_failures` there to run the job's tests. The nested run then runs only the job's
selection, and stops at its first failure. Give the nested run its own configuration
(`ExUnit.configure/1` before it, and the old configuration put back after it).

## Tasks

| Task | What it does |
| --- | --- |
| `mix juggernaut` | run and gate (above) |
| `mix juggernaut.check ID...` | run the named mutants again now, typically after adding a test; exit 0 when all are killed |
| `mix juggernaut.explain ID` | one mutant in full: diff, source, status and kill kind, the killing test or the tests that passed, why they were chosen, the nearest miss |
| `mix juggernaut.survivors` | a recorded run's survivors, grouped (`--group-by file\|module\|operator`), paged, `--core-only` |
| `mix juggernaut.history` | one line per run, newest first, with trends of score, mutants, wall time and reuse |
| `mix juggernaut.profile [RUN]` | where a run's time went: phases, job time by test selection, fallbacks, slow tests, workers, recycles, reuse |
| `mix juggernaut.compare A B` | two runs mutant by mutant; `--mutare REPORT.json` compares with a Mutare or Stryker report |
| `mix juggernaut.report` | writes the HTML dashboard (below) |
| `mix juggernaut.triage ID --equivalent --reason TEXT` | records that a survivor is equivalent; `--list`, `--revoke ID`, `--ack ID --as NAME` |
| `mix juggernaut.advise [RUN]` | which mutants need a fresh boot or the integration tests, test files that behave unlike their lane, the code seams that would make them cheaper; `--verify` runs boot-set mutants warm and fresh; `--warm-safe`, `--ack`, `--revoke`, `--declarations` manage warm-safe declarations |
| `mix juggernaut.server` | the warm server (below); `--status`, `--stop` |
| `mix juggernaut.install` | the Igniter installer (above) |

A mutant id looks like `Grant.check/2:relational:4be1c09`. Any task accepts the whole id,
its hash (`4be1c09`) or a unique prefix of four or more characters. `--run` takes a run
id, `latest` (the default) or `latest~N`.

Triage claims live in `.juggernaut.triage.json`, which you commit. A claim lapses when the
function it is about changes. A claim on core code needs a human's `--ack`; an
acknowledgement from an actor whose name starts with `agent` is refused.

### Boot set, seams and warm-safe declarations

Code that runs while the app starts (the boot set) is judged on a fresh boot per
mutant, since a warm worker booted with every mutant off. `mix juggernaut.advise` says
where that and other fallbacks come from: each mutant's category (`unit`, `startup`,
`integration`), test files that behave unlike their lane (`test_lanes`), and seams, the
code changes that would let specific tests judge the code on a warm worker. For each
boot-set function it compares the warm and fresh results the runs recorded (a gate
run records both for every boot-set mutant; `--verify` samples more). When every pair
agrees a person may declare the function warm-safe:

```sh
mix juggernaut.advise --warm-safe MyApp.Limits.limit/1 --reason "checked against constants"
```

The declaration goes in `.juggernaut.warm_safe.json` (commit it). The inner and gate
lanes then settle that function's boot-set mutants warm; the release lane always boots
them fresh. It lapses when the function changes, waits for `--ack` on core code, and is
refused, like an ack, to an actor whose name starts with `agent`.

## The warm server and `--watch`

```sh
mix juggernaut.server            # in one terminal; Ctrl-C, --stop or --idle-timeout ends it
mix juggernaut --files lib/a.ex  # elsewhere: attaches, same output and exit code
mix juggernaut --watch           # starts or attaches; the inner lane on every saved change
```

The server keeps one pool of workers between runs. The workers boot with the first run
and afterwards only load the code a later run's compile changed, so a run attached to a
warm server skips the pool boot (measured on the `plain_lib` fixture: 1.7 s cold, 2 ms
warm). Requests queue first in, first out, and a client waiting behind another is told
its position. The server holds the checkout's lock, so there is never a second pool: a
`--no-server` run while it is up exits 3. It listens on 127.0.0.1 only, and every request
carries the token in `_build/juggernaut/server/token`. Each request loads
`.juggernaut.exs` again and checks the client's variable names against `refuse_env`; a
change to `.juggernaut.exs`, `mix.lock`, `mix.exs`, anything under `config/` or a test
file gets a fresh pool, so an attached run always sees the same config as a standalone
one.

## For coding agents

Set `JUGGERNAUT_FORMAT=agent` (and `JUGGERNAUT_ACTOR=agent:<name>`, recorded with each
run). The loop:

1. `mix juggernaut --lane inner` after an edit (or keep `mix juggernaut --watch` open).
2. Read `summary` first: `verdict`, `exit_code`, `counts`, `failures` (each rule that
   failed, with file and threshold), `new_ignores`, `triage_claims`.
3. For each entry of `survivors`: `diff`, `excerpt` (the function's source), `tests_ran`
   (tests that ran with the mutant on and passed, with `file:line`), `nearest_miss`,
   `suggested_test_file`. Write the test that tells the two versions apart.
4. Run the survivor's `verify` command (`mix juggernaut.check <hash> --format agent`):
   exit 0 means the new test kills it. With a server running it answers from the warm
   pool.
5. If `page.more` is not 0, `page.next` is the command for the next page: nothing is cut
   silently. `not_scored` lists the mutants that could not be judged (compile or harness
   errors, mutants left unrun) with the reason.
6. `mix juggernaut.advise --format agent` when runs are slow or survivors sit behind
   `suite`, `file` or `boot` selections: its `seams` and `misclassified` say what to
   change; `next` holds the commands an agent may run, `for_a_person` those it must not.

Exit 3 is never a verdict about your tests: report it rather than change tests for it.
Do not add ignore comments or triage claims to make a gate pass without saying so; both
are listed in every summary for the people who review it.

Every key of the agent documents, the error document and the `--stream` events is
described in the [agent output guide](guides/agent-output.md).

## The dashboard

`mix juggernaut.report` writes `_build/juggernaut/report/index.html` (or `--output`): one
file with its styles, script and data inline that makes no network requests, so it can
be opened anywhere or attached to a CI build. Light and dark themes follow your system
(or the toggle), and it works on a phone.

- **Overview**: the verdict against each gate rule (as the run judged it), counts, kill
  kinds, survivors with the ones new since the previous run first, new ignores, triage
  claims, and trends of score, mutants, wall time and reuse over the history.
- **Code map**: files and their functions coloured by the share of survivors, core
  marked. Click a function to see its mutants.
- **Mutants**: filter by status, operator, file or function; the selected mutant's diff,
  status, kill kind, the tests that ran and its re-check command, and the source with a
  marker on each mutated line, opened at the mutant's line. Link to one with
  `index.html#inspector/<hash>`.
- **Tests**: tests that run in mutant jobs but never kill anything, and slow killers.
- **Performance**: phase clocks for this run and over the history, per-mutant job time by
  how its tests were chosen, fallbacks to a whole file or the suite and their causes,
  worker load, recycles and reuse.

Each figure says whether it was measured by the run or recorded by an earlier one.
Screenshots of every page and format, from real runs of the `genserver_app` fixture, are
in [docs/screenshots](https://github.com/holsee/juggernaut/tree/main/docs/screenshots).

## Data

Everything lives under `_build/juggernaut/`: `history/runs.ndjson` (one line per run:
commit, dirty-tree hash, config fingerprint, actor, phase clocks, counts), `runs/<id>/`
(every mutant and result of a run), `cache/` (reusable results), `coverage/`, `sandbox/`
(the mirror the mutants are compiled in; your working tree is never written) and
`server/`. Runs and phases emit `:telemetry` events under `[:juggernaut, ...]`
(`Juggernaut.Telemetry`).

## Licence

MIT; see [LICENSE](LICENSE). Code adapted from Mutare 0.5.1 keeps its notice in
[NOTICE](NOTICE).

## Development

All work runs in the `juggernaut-dev` image; nothing is installed on the host.

```sh
docker build -t juggernaut-dev -f .devcontainer/Dockerfile .   # once, and after Dockerfile changes
bin/dev mix deps.get
bin/dev mix precommit                  # format, compile --warnings-as-errors, credo --strict, the unit test lane
bin/dev mix gates                      # before a merge: the same with the whole suite under coverage, then the CRAP gate
bin/dev mix test test/acceptance       # end to end on the plain, GenServer and Ecto fixtures
bin/dev sh docs/screenshots/capture.sh # record real fixture runs and regenerate the screenshots
bin/dev bin/check-without-igniter      # release check: builds without igniter; the installer exits 2
```

`bin/dev` gives each checkout its own `_build` and `deps` volumes and its own
`MIX_TEST_PARTITION`, joins the `nbdev` network with `DB_HOST=nbdev-db` (the Ecto
fixture's database), and passes `JUGGERNAUT_ACTOR` through. The CRAP gate (`mix
gates.crap`, under `gates/`, never shipped) fails any function above 12 and reports those
above the ideal of 4.

Dependencies and the behaviour relied on are recorded in
[docs/dependencies](docs/dependencies/README.md); the design every builder follows is
[docs/DESIGN.md](docs/DESIGN.md).
