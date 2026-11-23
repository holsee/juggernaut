# telemetry 1.4.2

Use: `:telemetry` events for runs, phases and mutants, so the user's own tooling (and our
own history writer) can observe a run.

Locked 1.4.2; requirement `~> 1.3`. 1.4.3 was 7 days old on 2026-11-23, so 1.4.2 is locked.
Consumers on 1.4.3, such as notbot, resolve without conflict.

Sources: <https://hexdocs.pm/telemetry/1.4.2/telemetry.html>,
<https://github.com/beam-telemetry/telemetry/tree/v1.4.2>. A `file:line` reference is to
`deps/telemetry/` at 1.4.2. OTP's `persistent_term` docs were read from the OTP 29.1.2
docs chunk in the dev image (`Code.fetch_docs(:persistent_term)`).

## Event naming

- An event name is a non-empty list of atoms, prefixed with the emitting library:
  `[:juggernaut, :run, :start]`. A span uses the `start`, `stop` and `exception` suffixes
  that `:telemetry.span/3` appends.
- Our events: `[:juggernaut, :run | :phase | :mutant, :start | :stop | :exception]`.
  Metadata always carries `run_id`. A phase also carries `phase`, and a mutant carries
  `mutant_id`, `operator` and `status` (on stop). Names and keys are a public API: a
  rename is a breaking change.

## `:telemetry.span/3` (`src/telemetry.erl:349-390`)

- Emits `prefix ++ [:start]` with `%{monotonic_time, system_time}`, then
  `prefix ++ [:stop]` with `%{duration, monotonic_time}`. If the function raises,
  `prefix ++ [:exception]` is emitted with `duration` and the metadata gains `kind`,
  `reason` and `stacktrace`; the exception is then re-raised.
- The span function must return `{result, stop_metadata}`, or
  `{result, extra_measurements, stop_metadata}`. `duration` and `monotonic_time` cannot be
  overridden (`:250`).
- Start and stop metadata are separate. Put the start metadata into the stop metadata too,
  so a handler can rely on `stop` alone (`:236-240`).
- A `telemetry_span_context` (a fresh ref) is added to the metadata unless one is given
  (`:242`, `:447-448`). This is how a handler pairs a start with its stop.
- Durations are in native time units. Convert with
  `System.convert_time_unit(d, :native, :millisecond)` before storing or showing them.
- If the process is killed by an exit signal from another process, none or only part of
  the events are emitted (`:232-234`). A peer node that dies mid-mutant emits no `stop`.
  The pool must emit the mutant's outcome (`crash`) from the controller, not rely on the
  peer's span.

## `:telemetry.execute/3` (`src/telemetry.erl:184-220`)

- Handlers run **synchronously, in the caller's process**, in no guaranteed order. A slow
  handler slows the run, so our own handlers must be cheap. A handler that writes files
  should send a message to a writer process instead of writing inline.
- **A handler that raises, throws or exits is detached** from every event it was attached
  to. Then `[:telemetry, :handler, :failure]` is emitted and an error is logged. The
  handler is never re-attached. A user handler can never crash a run, but it can silently
  stop receiving events.
- Passing a number instead of a measurement map is deprecated, and logs a warning
  (`:188-191`).
- Attach handlers with remote function captures (`&Mod.fun/4`). An anonymous function or a
  local capture works, but is slower, and telemetry logs a warning about it
  (`src/telemetry.erl:60-67`, `:456`).

## Where handlers live, and the peer nodes

- The handler table is owned by the `:telemetry` application's `telemetry_handler_table`
  process (an ETS table). Its implementation is looked up through the
  **`persistent_term` key `telemetry`** (`src/telemetry_handler_table.erl:58-75`).
- `:telemetry` must be started in every node that emits. Each `:peer` node has its own
  handler table, so handlers attached in the controlling node do not see events emitted
  in a peer. Either emit mutant events in the controller from the peer's results (simpler),
  or attach a forwarding handler in each peer. Under `runtime: false` (see igniter.md) the
  application is not started for the user, so the test helper hook must call
  `Application.ensure_all_started(:telemetry)`.
- Since 1.4.1, calling telemetry before it is started (for example at compile time) no
  longer crashes. Events emitted then reach no handler.
- `:telemetry.persist/0` (1.4.0+) moves the handlers into `persistent_term` for faster
  dispatch, and makes later attach and detach expensive (`src/telemetry.erl:155-157`). The
  user's application may call it. Juggernaut must not.

## Interaction with Juggernaut's `persistent_term` use

- Juggernaut restores "app-owned" `persistent_term` entries between jobs. The `telemetry`
  key is telemetry's, not the app's. Erasing it makes `list_for_event` fall back to an
  empty default (`src/telemetry_handler_table.erl:58-59`, `:112-114`), so every handler
  stops firing with no error. Snapshot and restore must exclude it, along with the keys of
  other libraries. (Telemetry erases the key itself when its table process terminates,
  `:106-108`, so a peer that stops `:telemetry` between jobs loses its handlers the same
  way.)
- OTP `persistent_term` docs: replacing or erasing a term that does not fit in one machine
  word triggers a **global GC** that schedules every process to scan its heap. Atoms and
  small integers are optimised and avoid it, though the key hash table is still copied on
  each update. Updating N keys triggers N global GCs. So:
  - the metamutant switch stays a small integer;
  - restoring complex app-owned terms on every job has a cost that grows with the number
    of processes in the peer, so restore only the keys whose value changed;
  - several updates should be grouped into one term where we control the keys.
