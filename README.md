# Juggernaut

Fast mutation testing for Elixir.

Juggernaut compiles every mutant of a module once, switches between them at run time, and
runs only the tests that cover each mutant on a warm pool of test nodes. It is built to be
used by people and by agents: stable ids, compact machine-readable output, and a history of
runs, timings and the time saved.

Status: early development; nothing is released yet.

## Licence

MIT; see [LICENSE](LICENSE).

## Development

All work runs in the `juggernaut-dev` image; nothing is installed on the host.

```sh
docker build -t juggernaut-dev -f .devcontainer/Dockerfile .   # once, and after Dockerfile changes
bin/dev mix deps.get
bin/dev mix precommit   # format check, compile --warnings-as-errors, credo --strict, tests with coverage, CRAP gate
bin/dev mix docs
```

`bin/dev` gives each checkout its own `_build` and `deps` volumes and its own
`MIX_TEST_PARTITION`, joins the `nbdev` network with `DB_HOST=nbdev-db`, and passes
`JUGGERNAUT_ACTOR` through. The CRAP gate (`mix gates.crap`, under `gates/`, never shipped)
fails any function above 12 and reports those above the ideal of 4.

Dependencies and the behaviour we rely on are recorded in
[docs/dependencies](docs/dependencies/README.md); the research that motivates the design is
in [docs/research/mutation-plan.md](docs/research/mutation-plan.md), and the design every
builder follows is [docs/DESIGN.md](docs/DESIGN.md).
