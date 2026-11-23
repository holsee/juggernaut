# Code loading and :persistent_term (OTP 29)

Use: loading metamutant modules into warm workers, swapping them out, and switching the
active mutant through `:persistent_term`. These are built into OTP and are not Hex
dependencies.

Sources:

- <https://www.erlang.org/doc/apps/kernel/code.html>
- <https://www.erlang.org/doc/apps/erts/persistent_term.html>
- Experiments: run in `juggernaut-dev` with `bin/dev elixir`, on a 20-scheduler host. [M]
  marks a measured value, from one run each.

## Two versions per module

- A module can have a *current* and an *old* version. Loading a new version makes the
  current one old.
  - Processes already running the old code carry on.
  - External (fully qualified) calls go to the new code. [M] `M.v()` returned the new value
    right after the load.
- **A third load purges the oldest version and kills processes still running it.**
  - The docs say `load_binary/3` can return `{:error, :not_purged}`.
  - [M] In practice, loading v3 while a process waited in v1 code (with v2 current) returned
    `{:module, M}`, and **the waiting process was killed**.
  - The rule: before loading a module again, call `:code.soft_purge/1`. If it returns
    `false`, something is still running the old code. Recycle the worker, or kill that code
    on purpose with `:code.purge/1`, and never load blindly. A long-lived process inside the
    app (a GenServer) that was started under an earlier version would otherwise be killed
    silently, and the next test would fail for a reason that has nothing to do with the
    mutant.
- `:code.soft_purge/1` removes old code only if no process lingers in it. It returns `true`
  or `false`. [M] It was `false` while a process waited in old code, and `true` otherwise.
- `:code.purge/1` removes old code and **kills** lingering processes. It returns `true` if
  it had to kill any. [M] It returned `true`, and the process was dead.
- `:code.delete/1` makes the current code old without loading anything new.
- [M] `:code.purge/1` plus `:code.load_binary/3` of a tiny module took a **mean of 1240 µs**
  (n=200). Metamutant schemata exist so that this happens once per worker, not once per
  mutant.
- Atomic batches: `:code.atomic_load/1`, or `prepare_loading/1` followed by
  `finish_loading/1`, load several modules all or nothing. They can fail with `not_purged`,
  `sticky_directory` or `pending_on_load`. Use them to swap in the metamutant set for a
  compile unit together.
- Sticky directories (kernel, stdlib, compiler) refuse a reload with a warning, unless the
  VM runs with `-nostick`. Juggernaut never mutates OTP or Elixir itself.
- `load_binary/3`'s filename is recorded only as the origin. It is not read.
  `:code.which/1` and `module_info(:compile)[:source]` then point at that filename, so pass
  the sandbox beam path, or a stack trace will name the wrong file.
- Mix-compiled beams embed absolute source paths (see mix-compile.md). Code loaded from the
  sandbox reports sandbox paths, which must be mapped back to the working tree for output.

## :persistent_term for the active mutant id

- `get/1` takes constant time, takes no locks, and does not copy the value.
  - [M] A mean of 73 ns per `:persistent_term.get/1` in a loop (n=1,000,000), including the
    cost of the loop.
  - [M] `:atomics.get(:persistent_term.get(ref), 1)` took 89 ns, and `:atomics.put/3` 57 ns.
- **Updating is expensive and grows with the number of processes.**
  - The docs: replacing or deleting a complex term starts a **global GC**. Every process
    scans its heap, at most two at a time. One-word terms (atoms, small integers) "are
    specially optimized to avoid doing a global GC", but updating them is "still much more
    expensive than reading them".
  - [M] Mean cost of `put/2` (n=500 each):

    | Processes | tuple | small int | atom |
    | --- | --- | --- | --- |
    | 53 | 107 µs | 115 µs | 114 µs |
    | 1 053 | 220 µs | 225 µs | 195 µs |
    | 20 053 | 530 µs | 394 µs | 419 µs |
    | 100 053 | 883 µs | 621 µs | 454 µs |

  - In one earlier run, int-to-int updates with 53 processes measured 0 µs. That was not
    repeated, so treat it as noise or an ordering effect.
- What this means for the design:
  - Switching once per job costs well under 1 ms at notbot's process counts. That is
    acceptable, so `:persistent_term` holding a **small integer** mutant id is fine for the
    schemata switch.
  - Never store maps or other complex terms that get updated per job.
  - Never update per test.
  - If switching ever shows up in the profile, the alternative is an `:atomics` array whose
    ref lives in `:persistent_term`, written once at worker boot. It costs about 89 ns per
    read and has no global GC on switch.
  - Follow the docs' best practices: a few large terms rather than many small ones, update
    one key at a time, and never cache a value read from `:persistent_term` in a process
    when that value can change.
- A persistent term is node-local. Each peer has its own switch, so workers do not interfere
  with one another.
- Restoring between jobs: the app-owned keys must be snapshotted at boot and compared after
  each job (`:persistent_term.get/0` lists every term). Erasing keys the app wrote during a
  job also triggers global GCs.
