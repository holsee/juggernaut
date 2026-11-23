# Juggernaut

Fast mutation testing for Elixir.

Juggernaut compiles every mutant of a module once, switches between them at run time, and
runs only the tests that cover each mutant on a warm pool of test nodes. It is built to be
used by people and by agents: stable ids, compact machine-readable output, and a history of
runs, timings and the time saved.

Status: early development; nothing is released yet.

## Licence

MIT; see [LICENSE](LICENSE).
