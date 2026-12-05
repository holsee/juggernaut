# Contributing

All work runs in the `juggernaut-dev` image (`.devcontainer/`); nothing is installed on
the host.

```sh
docker build -t juggernaut-dev -f .devcontainer/Dockerfile .   # once, and after Dockerfile changes
bin/dev mix deps.get
bin/dev mix precommit                  # format, compile --warnings-as-errors, credo --strict, the unit test lane
bin/dev mix gates                      # before a merge: the same with dialyzer, the docs with warnings as errors, the whole suite under coverage, then the CRAP gate
bin/dev mix test test/acceptance       # end to end on the plain, GenServer and Ecto fixtures
bin/dev mix test.examples              # the example projects end to end, as CI runs them (test/fixtures/examples)
bin/dev sh docs/screenshots/capture.sh # record real fixture runs and regenerate the screenshots
bin/dev bin/check-without-igniter      # release check: builds without igniter; the installer exits 2
bin/dev mix docs                       # the HexDocs pages, under doc/
```

`bin/dev` gives each checkout its own `_build` and `deps` volumes and its own
`MIX_TEST_PARTITION`, joins the `nbdev` network with `DB_HOST=nbdev-db` (the Ecto
fixture's database), and passes `JUGGERNAUT_ACTOR` through. The CRAP gate (`mix
gates.crap`, under `gates/`, never shipped) fails any function above 12 and reports those
above the ideal of 4.

The `:db` fixture tests and their workers create databases in `nbdev-db` named after the
checkout (`jg_fixture_ecto_test_<checkout>_*`), kept for the next run. A worktree you
remove leaves them behind; drop them with the command in the configuration guide
([worker databases](guides/configuration.md#worker-databases-outlast-the-run)), prefix
`jg_fixture_ecto_test_<checkout>`.

Dependencies and the behaviour relied on are recorded in
[docs/dependencies](docs/dependencies/README.md); the design every builder follows is
[docs/DESIGN.md](docs/DESIGN.md).

Commits follow [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/),
and every user-facing change adds to the `[Unreleased]` section of `CHANGELOG.md` in the
same commit.
