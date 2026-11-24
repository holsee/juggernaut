# Juggernaut

Fast mutation testing for Elixir.

Juggernaut compiles every mutant of a module once, switches between them at run time, and
runs only the tests that cover each mutant on a warm pool of test nodes. It is built to be
used by people and by agents: stable ids, compact machine-readable output, and a history of
runs, timings and the time saved.

Status: early development; nothing is released yet. What works today:

- `mix juggernaut` runs mutation testing end to end (plan, sandbox compile, warm pool,
  coverage probe, baseline, jobs with control and reconfirmation, result cache) and gates
  on the score, in the `human` or `agent` format; `--dry-run` lists the mutants (`human`,
  `agent` or `json`).
- `mix juggernaut.check ID...` re-runs named mutants; `mix juggernaut.survivors` lists and
  pages a recorded run's survivors (`human` or `agent`); `mix juggernaut.triage` manages
  equivalence claims; `mix juggernaut.install` (Igniter) sets a project up.

Not yet available (each says so in `mix help` and exits 2): `juggernaut.explain`,
`juggernaut.history`, `juggernaut.profile`, `juggernaut.compare`, `juggernaut.report` (the
HTML dashboard) and `juggernaut.server`; `mix juggernaut --stream`, `--watch`,
`--format markdown|github` and a run's `--format json` document.

## Installation

```sh
mix igniter.install juggernaut            # add the dependency, .juggernaut.exs, a .gitignore entry
mix juggernaut.install --agents           # also write an AGENTS.md section for coding agents
mix juggernaut.install --from-mutare      # convert the call routes of an existing .mutare.exs
```

`.juggernaut.exs` is optional and every key has a default; `mix help juggernaut` lists the
flags, and an invalid file is reported with the key and its path (exit 2).

## Tasks and exit codes

Built: `mix juggernaut` (run and gate), `juggernaut.check`, `juggernaut.survivors`,
`juggernaut.triage`, `juggernaut.install`. Not yet available: `juggernaut.explain`,
`juggernaut.history`, `juggernaut.profile`, `juggernaut.compare`, `juggernaut.report`,
`juggernaut.server`. Each takes `--help`.

| Code | Meaning |
| --- | --- |
| 0 | Gate passed, or a read-only task succeeded |
| 1 | Gate failed or incomplete |
| 2 | Usage or configuration error; nothing was scored |
| 3 | Infrastructure or harness error; never a verdict |

`--format agent` (or `JUGGERNAUT_FORMAT=agent`) makes errors one JSON document on stdout.
`JUGGERNAUT_ACTOR` is recorded with each run.

## Licence

MIT; see [LICENSE](LICENSE).

## Development

All work runs in the `juggernaut-dev` image; nothing is installed on the host.

```sh
docker build -t juggernaut-dev -f .devcontainer/Dockerfile .   # once, and after Dockerfile changes
bin/dev mix deps.get
bin/dev mix precommit   # format check, compile --warnings-as-errors, credo --strict, tests with coverage, CRAP gate
bin/dev mix docs
bin/dev bin/check-without-igniter   # release check: builds without igniter; the installer exits 2
```

`bin/dev` gives each checkout its own `_build` and `deps` volumes and its own
`MIX_TEST_PARTITION`, joins the `nbdev` network with `DB_HOST=nbdev-db`, and passes
`JUGGERNAUT_ACTOR` through. The CRAP gate (`mix gates.crap`, under `gates/`, never shipped)
fails any function above 12 and reports those above the ideal of 4.

Dependencies and the behaviour we rely on are recorded in
[docs/dependencies](docs/dependencies/README.md); the research that motivates the design is
in [docs/research/mutation-plan.md](docs/research/mutation-plan.md), and the design every
builder follows is [docs/DESIGN.md](docs/DESIGN.md).
