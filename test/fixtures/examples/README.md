# Example projects

Small real projects in the shapes users have, each run end to end by a module under
`test/examples/` that pins its verdict and counts (HOL-203). CI runs them
(`mix test.examples`); so do the integration lane and `mix gates`.

The worst bugs of 0.5 were found by users, in shapes our own tests did not have. Every
future wrong PASS gets an example here, pinning the right result, in the same change as
its fix.

| Example | Shape | What it pins |
| --- | --- | --- |
| `library` | a plain library, a fully tested core and a weakly tested file | exit 0 on the core, 1 on the whole project, 2 on a bad flag and on a `--core` pattern that names no file, the warning when a `--files` run's core pattern names none (F8), 3 when a test fails with no mutant on |
| `shop` | a Phoenix-style app: an Ecto context, a web layer, `config/`, `test/support`, the installer's `raw_calls` | no mutant lost to the query grammar (F1); values piped into a raw call still mutated (F2) |
| `monorepo` | the project in `app/`, a subdirectory of its repository, with a path dependency `shared/` beside it, its code in `src/` | `--since` plans only the changed file; every file of the in-repository path dependency is keyed, so a commit changing only `shared/src/` reuses no result (F5) |
| `roots` | source under `lib/` and `gates/`, tests mirroring each | a test-only commit plans the source it tests, outside `lib/` (HOL-193) |
| `signal` | a mutant whose test kills its VM with SIGKILL | `unproven`, never a kill; the run is incomplete (F6) |
| `files` | async tests writing files, each in its worker's own directory, and one `@tag :tmp_dir` test, on one worker and on three | three workers decide every mutant as one does, with the per-partition directories the configuration guide shows (F7); the run on three warns of the `:tmp_dir` test (HOL-177) |
| `data` | code reading a data file under `lib/` at run time | a commit changing only the data file reuses no cached result (F4) |
| `characters` | conditions after a name in Devanagari and after an emoji on the same line | with every mutant off the code does what is written, and every mutant is made in its place and killed (HOL-601) |
| `umbrella` | two plain apps run from the umbrella root, their tests named in the root `mix.exs` | both apps run, and one alone, as on 0.5.2 (HOL-594) |

Each `mix.exs` depends on Juggernaut by a relative path to this checkout, which
`Juggernaut.Example.copy!/2` rewrites to an absolute one in the copy it runs. A project
without a `mix.lock` gets this checkout's. `shop` has its own (Ecto), fetched into a
directory of its own: from the Hex cache in the dev image, which has no network, else
from Hex.

`Juggernaut.Example.run/2` runs the task in the test VM, with `--stream --format agent`,
and checks the document and every event line it writes against the schema in
`guides/agent-output.md` (HOL-205), so each example run is a contract test too. Running
in the test VM, the task cannot read an example's own `mix.exs` for its path
dependencies, so an example that has one names it in `Juggernaut.Example.ctx/2`
(`path_deps:`), as `monorepo` does.
