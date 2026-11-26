# :cover in peers (OTP 29, tools)

Use: Juggernaut's own test coverage of the modules that run inside workers
(`Juggernaut.Peer.*`), which the CRAP gate scores. Not used when Juggernaut runs for a user.

Sources: <https://www.erlang.org/doc/apps/tools/cover.html>. [M] marks a measured value
from one run in `juggernaut-dev`.

- `mix test --cover` cover-compiles the project's modules in the test VM only. Code that
  runs in a `:peer` runs the plain beams, so it counts as uncovered.
- Remote nodes (`:cover.start/1` with nodes) need distribution; the pool's peers use a
  `:standard_io` connection, so instead each peer runs its own cover server:
  `:cover.start/0`, then `:cover.compile_beam/1` of the worker modules before the boot
  call (code already running stays uncounted; remote calls go to the new code), and
  `:cover.export/1` after the boot and after each job.
- [M] `:cover.import/1` of those exports in the test VM, while its own cover server runs
  with the same modules cover-compiled, merges the counts: `cover/default.coverdata` then
  counts the peers' runs (`Juggernaut.Peer.Runner` went from no lines covered to 42 of 56).
- An export is written after each job, so a peer that halts keeps the counts up to its
  last finished job.
