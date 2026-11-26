# ExUnit 1.20.5 (re-entered in a long-lived VM)

Use: each warm worker loads the test files once and then runs only the tests chosen for each
mutant again and again in the same VM. It does not start a new `mix test` for every mutant
(plan D1). ExUnit ships with Elixir, so it is not a Hex dependency. Its version is the one in
the pinned image (Elixir 1.20.5, OTP 29).

Sources:

- Docs: <https://ex-unit.hexdocs.pm/1.20.5/ExUnit.html>.
- Source: <https://github.com/elixir-lang/elixir/tree/v1.20.5/lib/ex_unit/lib/ex_unit>
  (`ex_unit.ex`, `server.ex`, `runner.ex`, `runner_stats.ex`).
- Decompiled code: the image has no Elixir sources, so the runtime claims below come from the
  shipped beams, decompiled with `:beam_lib.chunks(:code.which(mod), [:debug_info])`.
  Functions are named as `Module.fun/arity`.
- Experiments: run in `juggernaut-dev` with `bin/dev elixir`, on a 20-scheduler host.
  Numbers are measured [M] from one run each, unless they are marked otherwise.

## How a run is wired

- `ExUnit.start/1` starts the `:ex_unit` app (`ExUnit.Server` and `ExUnit.CaptureServer`
  under `ExUnit.Supervisor`) and calls `configure(opts)`.
  - Only when `autorun` is true does it register a `System.at_exit` hook that runs the suite.
  - It then sets `autorun` to false, so a second `ExUnit.start/0` never registers a second
    hook.
  - [M] Call `ExUnit.start(autorun: false, ...)` before a project's `test_helper.exs` runs
    `ExUnit.start()`. `autorun` then stays `false`: `configure([])` does not reset it.
- `ExUnit.configure/1` is plain `Application.put_env(:ex_unit, k, v)` for each key.
  - Every setting persists across runs until it is overwritten. That includes `exclude`,
    `include`, `only_test_ids`, `max_failures`, `seed` and `formatters`.
  - Every job must therefore set every key it relies on.
- `ExUnit.configuration/0` is `get_all_env(:ex_unit)` with a seed, `max_cases` and `slowest`
  filled in.
- `persist_defaults/1` writes `seed`, `max_cases` and `trace` back to the app env.
  - So the first run fixes the seed for every later run, unless the seed is set again.
  - `seed: 0` disables shuffling.
- `ExUnit.run/1` (the module list has been accepted since 1.14):
  1. For each module in the list, it checks `__ex_unit__/1` and calls
     `ExUnit.Server.add_module/2`. A module without it raises `ArgumentError`.
  2. It calls `ExUnit.Server.modules_loaded(list != [])`. Passing `true` de-duplicates the
     modules.
  3. It runs `ExUnit.Runner.run/2`.
  - The call blocks the caller until the suite has finished, and returns
    `%{total:, failures:, excluded:, skipped:}`.
- `ExUnit.Runner.run_with_trap/2` starts a **new** `ExUnit.EventManager` and a **new**
  `ExUnit.RunnerStats` for every run.
  - The formatters from the config are added to that manager on each run.
  - The max-failures counter lives in `RunnerStats`, so it starts at 0 on every run [M].
  - The `after_suite` callbacks are read from the app env and **accumulate**:
    `ExUnit.after_suite/1` prepends to the list. Never register one per job.

## Running again in the same VM (verified)

`ExUnit.Server` state is `%{loaded, waiting, groups, async_groups, async_modules,
sync_modules}`:

- `add_module` succeeds only while `loaded` is an integer. If `loaded` is `:done`, the server
  replies `:already_running` and `add_module/2` raises `"cannot add module named X to test
  suite after the suite starts running"`.
- `modules_loaded/1` sets `loaded: :done`.
- At the end of the async phase, `take_sync_modules` hands the sync modules over and sets
  `loaded` back to `monotonic_time()`. This is what allows the next `ExUnit.run/1` to add
  modules again.
  - Do not call `ExUnit.run/1` while another run is in progress in the same VM: the jobs on a
    worker must be serial.
- Test modules register themselves when they are compiled while ExUnit is running. The first
  `ExUnit.run/0` (with no list) runs them all.
  - The server is then empty, so a second `ExUnit.run()` runs 0 tests [M].
  - Every later job must pass its modules explicitly with `ExUnit.run([ModA, ModB])` [M].
- Passing the same module twice runs it once: the list is de-duplicated [M].

[M] Experiment (two modules, one async, with the "mutant" switched through
`:persistent_term`):

- Run 1 (auto-registered): 3 tests.
- Run 2 (no list): 0 tests.
- Run 3 (`only_test_ids` = one test, mutant 1): 1 test, 1 failure.
- Run 4 (`max_failures: 1`, mutant 2): 3 tests, 1 failure.
- Run 5 (mutant 0, `max_failures` still 1): 3 tests, 0 failures. The counter does not carry
  over between runs.
- 200 back-to-back runs of one trivial selected test: **mean 97 µs per run** of ExUnit
  overhead. Setup, DB and app costs are not included.

## Selecting tests

- `only_test_ids`:
  - In `ExUnit.Runner.include_test?/2` the value must be a **`MapSet`** of
    `{module, test_name_atom}`. A test whose id is not in the set is dropped without a
    "skipped" event. It does not count toward `total`.
  - The docs call it "a list", but [M] passing a plain list does not raise. It **selects 0
    tests silently** (`total: 0, failures: 0`).
  - The harness must therefore check that the number of tests run equals the number
    selected. If it does not, the result is an infrastructure error (exit 3), never
    "survived".
- `include`/`exclude` tag filters (`ExUnit.Filters.eval/4`) are applied **after**
  `only_test_ids`.
  - An `exclude` set by `test_helper.exs` (for example `:integration`) still applies to a
    selected test, and that test is reported as excluded or skipped.
  - Do not select an excluded test, or treat the case as "not run".
- Order under a selection (decompiled `ExUnit.Runner.prepare_tests/4`): a module's
  **whole** test list is shuffled with the seed (`shuffle/2`, `:rand.seed(alg, {seed,
  seed, seed})` then `Enum.shuffle/1`), and only then are the tests outside
  `only_test_ids` dropped. So, with the same seed, selecting fewer of a module's tests
  never reorders the rest.
  - [M] `Pool.FixtureTest`, 20 seeds: each module's tests without the one it ran first
    run in the full run's order, and the seeds do give different orders.
  - Modules: sync modules run one at a time, in exactly the order `ExUnit.run/1` is given
    them [M: 3 orders]; async modules run at once (up to `max_cases`), so their relative
    order is not fixed.
  - A `MapSet` iterates in sorted order only up to 32 elements (a flatmap); above that it
    follows the hash (a HAMT). A module list built from the selection set is therefore
    sorted only for small selections [M: 48 tests in 8 modules]. Workers name the modules
    in the job's order instead, the rest sorted (`Juggernaut.Peer.Runner.modules/2`).
  - A kill's control relies on this (`DESIGN.md` §10.8, E5-1): it replays only the tests
    the kill's run reached, in the same order [M: `Pool.FixtureTest`, 48 tests in 8 sync
    modules, prefixes of 12, 25 and 40].
- When none of a module's tests are selected, `run_module_tests/4` returns without running
  `setup_all`, so the module is cheap. `module_started` and `module_finished` events still
  fire.
- Test names are the `:"test <description>"` atoms (`%ExUnit.Test{name:}`).
  - `tags.file` and `tags.line` give file:line for agent output [M].
  - `describe` blocks prefix the name.
  - `__ex_unit__/0` returns `%ExUnit.TestModule{tests: [...]}`, which lists every test
    without running any.

## max_failures

- The check is `ExUnit.Runner.max_failures_reached?/1`. Once it is reached:
  - `spawn_modules/4` spawns no more modules.
  - The async loop still drains the server, so the next run starts from an empty queue.
  - `run_module_tests` skips the tests that are left.
  - A `:max_failures_reached` event is sent.
- With `max_failures: 1`, async modules that were already spawned keep running until they
  finish. "Stop at the first kill" is therefore approximate under async; set `max_cases: 1`
  if strict ordering matters.
- A test that finishes once the limit is reached (`process_max_failures/2` answers
  `:surpassed`) gets no `test_finished` event: it ran, but only its `test_started` event
  shows it [M: `Pool.FixtureTest`, an async test in flight at the stop]. Workers report
  such tests as `unfinished`, and a kill's control replays them.
- The counter is per run (a new `RunnerStats` each time) [M].

## Per-test results: formatter callbacks

- A formatter is a module started as a `GenServer` handler by the EventManager. It needs
  `init(opts)`, and it receives **casts**:
  - `{:suite_started, opts}`
  - `{:suite_finished, %{run:, async:, load:}}`, with times in µs
  - `{:module_started, %ExUnit.TestModule{}}` and `{:module_finished, ...}`
  - `{:test_started, %ExUnit.Test{}}` and `{:test_finished, %ExUnit.Test{}}`
  - `:max_failures_reached`, and the `sigquit` handling
- `%ExUnit.Test{state:, time:}`:
  - `time` is in µs.
  - `state: nil` means the test passed.
  - `{:failed, [{kind, reason, stacktrace} | _]}` means it failed.
  - Excluded or skipped tests have `{:excluded, msg}` or `{:skipped, msg}`.
- [M] What the failure shapes map to, for Juggernaut's kill kinds:

  | Test body | `state` | Kill kind |
  | --- | --- | --- |
  | `assert 1 == 2` | `{:failed, [{:error, %ExUnit.AssertionError{}, _}]}` | assertion |
  | `raise ArgumentError` | `{:failed, [{:error, %ArgumentError{}, _}]}` | exception |
  | `Process.sleep(:infinity)` (timeout 300 ms) | `{:failed, [{:error, %ExUnit.TimeoutError{}, _}]}` | timeout |
  | `throw(:t)` | `{:failed, [{:throw, :t, _}]}` | exception |
  | linked process exits `:boom` | `{:failed, [{{:EXIT, pid}, :boom, _}]}` | crash |
  | `on_exit` raises | `{:failed, [{:error, %RuntimeError{}, _}]}` | exception |

- `timeout` (default 60 000 ms) is a per-test setting from `configure/1`. It is read when each
  run starts, so it can be set per job from the measured duration of the killing test times
  the multiplier.

## Async tests and seed

- `max_cases` defaults to `2 * schedulers_online`, and is `1` when `trace` is on. Only
  different async modules run in parallel. Tests inside one module are serial.
- Async groups (`async: true, group: ...`) are serialized within a group.
- The order of tests in a module comes from `shuffle(config, tests)`, driven by `seed` and
  `rand_algorithm`. Set `seed` on every job, and record it, so that a kill can be replayed.

## Loading test files

- `mix test` requires `test_helper.exs` and then the test files in parallel. In our own VM,
  `Kernel.ParallelCompiler.require(files, return_diagnostics: true)` does the same [M].
  Without that option it prints a deprecation warning.
- `Code.require_file/1` returns `[{module, binary}]`. It is how the worker maps files to
  modules.
- Test files are loaded once per worker. If a test file changes, recycle the worker or
  require the file again (expect "redefining module" warnings).

## Ecto SQL Sandbox across repeated runs (from source, not yet run here)

These are notbot's deps (ecto_sql 3.14.0, db_connection 2.10.2, postgrex 0.22.4), read from
the `nb-notbot-deps` volume: `deps/ecto_sql/lib/ecto/adapters/sql/sandbox.ex` and
`deps/db_connection/lib/db_connection/ownership.ex`.

- notbot's `test_helper.exs:8` calls `Sandbox.mode(Repo, :manual)` once.
  - `DataCase` calls `start_owner!(Repo, shared: not tags[:async])` and, in `on_exit`,
    `stop_owner/1` (`test/support/data_case.ex:39-40`).
  - Each test therefore checks out a connection and gives it back. The sandbox keeps no
    state between ExUnit runs except the pool, so repeated runs are safe in principle.
- `mode/2` to `:manual` or `:auto` "checks in all existing connections" (sandbox.ex:498).
  Never change the mode while a job is running.
- `{:shared, pid}` may return `:already_shared` while another owner process is alive
  (sandbox.ex:505). If a job leaves a shared owner behind (for example a test killed by
  max_failures), the next sync test fails. The worker should check after each job that no
  `:sql_sandbox_owner` processes are left (they are labelled; sandbox.ex:453).
- An owner crash returns the connection to the pool. `ownership_timeout` defaults to
  120 000 ms (ownership.ex:24-25). A mutant that hangs while it holds a connection is ended
  by the test timeout first, which kills the owner.
- **Partition and pool:**
  - notbot's database name is built when `config/test.exs` is evaluated:
    `"notbot_test#{System.get_env("MIX_TEST_PARTITION")}"`. The env var must be set before
    the peer loads the config, which means through `:peer` `env:` (see peer.md).
  - `pool_size: System.schedulers_online() * 2` gives 40 connections per VM on a
    20-scheduler host. Eight warm peers would want 320 connections.
  - [E] Postgres's default `max_connections` is 100 (not checked on nbdev-db).
  - Start peers with `+S N` (Mutare used `+S 2`, which gives pool 4) or override `pool_size`
    in the peer's repo env before the app starts.
- **Still to check by experiment:** repeated runs against a real Repo in one VM, and an
  owner left behind after a test is killed by `max_failures`. That needs a test database
  for a partition on nbdev-db. It was not run here, so that it could not collide with a
  mutation job.

## Found while building the pool (E4)

- [M] After the test files are required, one `ExUnit.run/0` with `only_test_ids:
  MapSet.new()` and no formatters runs 0 tests and takes every module that queued itself
  while loading; later `ExUnit.run(modules)` calls run only the modules named.
- Custom keys passed to `ExUnit.configure/1` reach a formatter's `init/1` in its options
  (the configuration is the whole `:ex_unit` env), which is how a job hands the formatter
  the pid to report to and a reference that tags its messages.
- [M] `ExUnit.run/1` returns only after its formatters have handled every event: the
  `{:suite_finished, _}` message from our formatter is already in the mailbox.
- [M] With `max_failures: 1` the tests left after the first failure are not reported at
  all (neither finished nor skipped), so the job checks `reported <= selected` when the
  run stopped there and `reported == selected` otherwise.
- [M] Repeated runs against a real repo in one VM (`ecto_app`, async and shared-mode
  DataCase tests, 2 workers × 100 jobs, half of them failing) leave no sandbox owner and
  no other drift. A test that never stops its `start_owner!` owner leaves one alive, which
  the health check sees.
- `Mix.Task.run("loadconfig")` is run by the `mix` command line before any task; a VM that
  drives Mix itself (a peer) must run it, or the project's `config/` is never read [M].

## Which process runs what (coverage probe, E5)

[M] One run of a test module with `setup_all`, `setup`, `on_exit` in all three, a `Task`, an
`Agent` started by the test, a `start_supervised!` Agent and a bare `spawn`, printing each
process's `$process_label`, `$callers`, `$ancestors`, `Process.info(pid, :parent)` chain and
`current_stacktrace`:

- The test process, and its `setup` callbacks, carry the label `{module, :"test name"}`.
  No other process is labelled.
- `setup_all` runs in a process of its own, unlabelled, whose parent is the module's process;
  the module's process's parent is the process that called `ExUnit.run/1`. Its stack holds
  `module.__ex_unit__/2` and `__ex_unit_setup_all_0/1` frames.
- `on_exit` callbacks, of a test, of a `setup` and of `setup_all` alike, run in an
  `ExUnit.OnExitHandler.on_exit_runner_loop/0` process spawned (plain `spawn_monitor`) by the
  module's process: unlabelled, no `$callers`, no `$ancestors`. A closure that tail-calls
  leaves no frame of the test module on the stack, so a stack cannot name its module.
- A `Task` has `$callers` and `$ancestors` = `[test pid]`; an `Agent` started by the test
  has `$ancestors` = `[test pid]` and no `$callers`; a `start_supervised!` child has
  `$ancestors` = `[test supervisor, test pid]`; a bare `spawn` has neither, but its parent
  is the test process.
- So every process of a job descends, by `:parent` (or `$callers`/`$ancestors`), from the
  process in `ExUnit.run/1`, and is either a test's or the module's: the recorder's
  provenance walk (`Juggernaut.Peer.Recorder`) relies on this.
- `:erlang.system_flag(:backtrace_depth, _)` is 20 in the image (not used: the walk needs
  no stacks).
