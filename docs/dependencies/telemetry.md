# telemetry 1.4.2

Use: `[:juggernaut, :run | :phase | :mutant, :start | :stop | :exception]` events, so runs
can be observed by the user's own tooling.

Behaviour that matters:

- `:telemetry.execute/3` calls every attached handler synchronously, in the caller's process.
  A slow handler slows the run, so Juggernaut's own handlers must be cheap.
- A handler that raises is detached from every event it was attached to, and a
  `[:telemetry, :handler, :failure]` event is emitted; it is not re-attached. A user handler
  can never crash a run, but it can silently stop receiving events.
- `:telemetry.span/3` emits `start` and `stop` (or `exception`, then re-raises) with
  `monotonic_time` and `duration` in native units; convert them with
  `System.convert_time_unit/3`.
- Handlers live in an ETS table owned by the `:telemetry` application, which must be started
  in every node that emits, including peer nodes.
- Version note: 1.4.3 was 7 days old on 2026-11-23, so 1.4.2 is locked. The requirement is
  `~> 1.3`, so consumers on 1.4.3 (notbot) resolve without conflict.
