# Call-count tracing in a trace session (OTP 29)

Use: `Juggernaut.Peer.Footprint` measures which of the project's functions a mutant job
ran, the footprint a cached kill rests on (`DESIGN.md` §7.3). All of it is OTP (`erts`'s
`trace` module, OTP 27+), in the pinned image (OTP 29).

Sources: <https://www.erlang.org/doc/apps/kernel/trace.html> (`session_create/3`,
`function/4`, `info/3`), <https://www.erlang.org/doc/apps/erts/erlang.html#trace_pattern/3>
(the `call_count` flag), `cprof` (the tool built on the same counters). Experiments run in
`juggernaut-dev` with `bin/dev elixir` (`tmp/cc*.exs`, not kept); [M] marks what was
measured, one run each on a 20-scheduler host.

## What is used

- `:trace.session_create(name, tracer, [])` gives a session of its own. Trace patterns set
  in it do not touch the default (legacy) session, so a test that traces through
  `:erlang.trace_pattern/3` or `:dbg` neither sees ours nor clears it [M:
  `:erlang.trace_info({M, :a, 1}, :call_count)` in the default session gives `false` while
  our session counts].
- `:trace.function(session, {module, :_, :_}, true, [:call_count])` counts every call of
  every function of `module`, local and remote, private included, in every process. No
  process needs trace flags (the counters are per function). Returns the number of
  functions matched.
- `:trace.info(session, mfa, :call_count)` gives `{:call_count, n}`, or `{:call_count,
  false}` when counting is off for that function.
- `:trace.function(session, {:_, :_, :_}, :restart, [:call_count])` sets every counter of
  the session to zero and keeps counting.

## Behaviours that matter

- Only loaded modules are matched. A worker runs Mix in interactive mode, where a module
  loads on its first call, so the first measured job loads every module of the project's
  applications (`Code.ensure_loaded?/1`) before counting.
- A module loaded again (new code) loses its pattern: its functions answer `false`. The
  footprint is then `:incomplete` and the controller records no cache entry.
- The session outlives the process that created it while its handle is referenced [M: a
  session created in a process that then exited kept counting with the handle held in
  `:persistent_term`]. The handle is kept there for the worker's life; the worker's VM
  ending ends it.
- The tracer process is never sent anything for `call_count`.
- Functions that `module_info(:functions)` lists but that are never called answer
  `{:call_count, 0}` (`module_info/0`, `__info__/1`).

## Costs [M]

- Setting the pattern: 243 ms for the 271 modules (9,919 functions) of `:elixir`, about
  0.9 ms per module. Done once per worker, on its first measured job.
- `restart` over `{:_, :_, :_}`: 1.8 ms.
- Reading 9,919 counted functions: 1.4 ms. Reading functions that are *not* counted is far
  slower (137 ms for the same 9,919), so only the project's functions are read.
- Counted code runs slower: a string workload took 752 µs counted against 624 µs not
  counted (about 20%), so counting is only on when the run may write the cache (gate lane,
  cache on, clean tree).
