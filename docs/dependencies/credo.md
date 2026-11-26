# credo 1.7.19

Use: `mix credo --strict` in `mix precommit` (dev and test only, `runtime: false`).

Behaviour that matters:

- `.credo.exs` was generated with `mix credo gen.config` and set to `strict: true`, with the
  included paths `lib/`, `gates/`, `test/` and `mix.exs`.
- `--strict` also reports low-priority issues (for example a missing `@moduledoc`), and any
  issue makes the task exit non-zero, which fails `mix precommit`.
- Credo parses files itself and does not need the project compiled, so it does not catch
  compile errors; the `compile --warnings-as-errors` step does.
