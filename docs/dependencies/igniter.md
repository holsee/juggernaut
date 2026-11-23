# igniter 0.8.5

Use: `mix juggernaut.install` only (it adds `.juggernaut.exs`, `.gitignore` entries, the
test helper hook if needed, and optionally an AGENTS.md section). Nothing at run time.

Behaviour that matters:

- Declared `{:igniter, "~> 0.8", optional: true}`, as Igniter's README asks of libraries:
  users get Igniter only if they add it (usually as a dev dependency, via
  `mix igniter.install juggernaut`), and it is never part of their production release.
- `mix igniter.install juggernaut` adds the dependency, fetches it, and then runs our
  `juggernaut.install` task; the task must be named `<package>.install`.
- Because Igniter may be absent, the install task module is defined under
  `if Code.ensure_loaded?(Igniter) do ... else ... end`, with a fallback task that says how
  to get Igniter. This is the pattern `mix igniter.gen.task` generates.
- Igniter computes edits and shows them as a diff before writing; agents and CI pass `--yes`.
  Tests use the `Igniter.Test` helpers, which work on an in-memory project.
- It brings rewrite, sourceror, spitfire, glob_ex, owl and req (with finch and mint) for its
  own use. Juggernaut must not rely at run time on modules that are present only through it.
