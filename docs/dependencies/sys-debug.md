# `:sys` debug functions and process provenance (OTP 29)

Use: the coverage probe (`Juggernaut.Peer.Recorder`, `DESIGN.md` §10.5) learns which test a
singleton GenServer is serving from a `:sys` debug function, and which test or job any
process belongs to from its process dictionary and its spawning parent. All of it is OTP
(`stdlib`'s `sys`, `erts`'s `process_info`), in the pinned image (OTP 29).

Sources: <https://www.erlang.org/doc/apps/stdlib/sys.html>,
<https://www.erlang.org/doc/apps/erts/erlang.html#process_info/2>; notcomputer's
`NotcomputerMutare.ServerCalls` (the same debug-function approach, in production use there).
Experiments run in `juggernaut-dev` with `bin/dev elixir`; [M] marks what was measured.

## `:sys.install/3`

- `:sys.install(pid, {id, fun, fun_state}, timeout)` adds a debug function; `fun.(fun_state,
  event, proc_state)` runs in the server's own process for each system event, and returns
  the next `fun_state` (or `:done` to remove itself). `:sys.remove(pid, id, timeout)` removes
  it; installing under the same `id` again replaces it.
- Both are system messages: the server handles them between messages. A process that is not
  `sys`-compliant (a `Task`, a plain `spawn`) never answers, so the call waits its timeout
  and exits [M: `:sys.install` on a `Task` exits `{:timeout, ...}` after the 200 ms given].
  The recorder installs only on processes whose `current_function` is in `:gen_server` or
  `:gen_statem` (an idle GenServer or Agent is in `{:gen_server, :loop, 5}` [M]), with a
  1 s timeout, and catches the exit.
- A debug function that raises is dropped by `sys` (the server keeps running without it).
  `Recorder.debug/3` only pattern-matches and writes two dictionary keys, so it cannot.
- Events [M]: a call arrives as `{:in, {:"$gen_call", {caller_pid, tag}, request}}` (the tag
  may be `[:alias | ref]`), a cast as `{:in, {:"$gen_cast", request}}`, any other message
  (a timer, a broadcast) as `{:in, message}`; replies are `{:out, ...}`. `gen_statem` sends
  `{:in, {{:call, from}, msg}}`, `{:in, {:cast, msg}}`, `{:in, {:info, msg}}`.
- A server that restarts is a new process without the function: its hits are unattributed
  (the whole suite), never misattributed.
- The served caller the function records describes only the message the server handles
  now. A process the server spawned (a helper, a `Task`) may run later, while the server
  serves another caller, so the recorder follows `$juggernaut_from` only in the server's
  own process; a spawned process reaches a test only through its own `$callers`, else it
  is unattributed.
- Cost: the function runs on every message while installed; it is installed only for a
  probe job and removed after.

## Process provenance

- `Process.info(pid, :parent)` (OTP 25+) gives the pid that spawned `pid`, for any spawn,
  or `:undefined` for the first processes. It is `nil` once `pid` is dead: a walk through a
  dead process stops there.
- `Process.info(pid, {:dictionary, key})` (OTP 26.2+) reads one key of another process's
  dictionary without copying the rest; `:undefined` when the key is absent, `nil` when the
  process is dead.
- `:proc_lib.get_label(pid)` reads a process's `Process.set_label/1` label from another
  process; `:undefined` when it has none or is dead.
- `$ancestors` (set by `proc_lib`) may hold registered names (atoms) as well as pids; the
  walk follows pids only.
- `:proc_lib.initial_call(pid)` gives `{module, function, args}` (args as placeholders) or
  `false`; the recorder uses it to name an unregistered process in a reason.
