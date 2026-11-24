# :peer (OTP 29, stdlib 8.1.1)

Use: the warm pool. Each worker is a `:peer` node with its own environment (test partition)
and code paths. It is booted once, loads the app and the tests, and runs many jobs. `:peer`
ships with OTP, so it is not a Hex dependency.

Sources:

- Docs: <https://www.erlang.org/doc/apps/stdlib/peer.html>.
- Source: `lib/stdlib/src/peer.erl` in <https://github.com/erlang/otp> (OTP-29 tag).
- Experiments: run in `juggernaut-dev` with `bin/dev elixir`, on a 20-scheduler host. [M]
  marks a measured value, from one run each.

## Start options that matter

- `connection`:
  - `:standard_io` runs control traffic over the peer's stdin and stdout, so no
    distribution and no epmd are needed.
  - A port number or `{ip, port}` uses a TCP control connection (`0` picks a port).
  - Without `connection`, the peer is controlled over Erlang distribution, which needs the
    origin to be distributed.
  - With an alternative connection, call `:peer.call/4,5` and `:peer.cast/4`. Distribution
    calls use `:erpc`. Calling `:peer.call` without an alternative connection raises
    `noconnection`.
- `env: [{~c"NAME", ~c"value"}]` is set in the OS environment of the started `erl`.
  - [M] `System.get_env("MIX_TEST_PARTITION")` in the peer returns the value we set.
  - The value is in place before any config is evaluated, which is what notbot's
    `config/test.exs` needs (its database name comes from `MIX_TEST_PARTITION`).
  - `env` applies only to a locally started executable. A remote peer needs `-env` in
    `args`.
- `args`:
  - Passed to `erl` as is, with no quoting.
  - Code paths are **not** inherited. [M] A peer started with no `-pa` cannot load Elixir.
    Pass `-pa` for every path of `:code.get_path()` the job needs: the Elixir ebins, `deps`
    and the sandbox `_build`. Alternatively, call `:code.add_paths/1` after boot.
  - Pass `+S N` to cap schedulers ([M] `+S 2` gives `schedulers_online` = 2). This also caps
    notbot's `pool_size` (`schedulers_online * 2`).
- `exec`: defaults to `erl` from the origin's `progname`. [M] In the image it resolved to
  `/usr/local/lib/erlang/erts-17.1.1/bin/erl`.
- `wait_boot`: defaults to 15 000 ms. `false` or `{pid, tag}` boots asynchronously.
- `shutdown`: defaults to `:halt`, which is `{:halt, 5000}`. `:close` closes the connection,
  and an integer means `init:stop()` with that timeout.
- `peer_down`: defaults to `:stop`. The control process then **exits `:normal` when the peer
  dies**, whatever the cause.
  - [M] A peer that called `halt(3)` gave the origin `{:EXIT, pid, :normal}`, whether it was
    connected over distribution or over stdio.
  - With `peer_down: :crash`, the same halt gave `{:EXIT, pid, {:exit_status, 3}}` over stdio
    (and logged a GenServer termination report).
  - **Use `peer_down: :crash`** so that a worker that dies (for example a mutant that calls
    `System.halt` or brings down the VM) is seen as a crash and can be scored as
    `crash` or `boot`, not lost as a normal exit.
- `name`, `host`, `longnames`: these apply only with distribution. `:peer.random_name/0`
  gives unique names.

## Distribution

- [M] `Node.start/2` in a VM that was started without a name failed with `econnrefused` and
  `:nodistribution`, because no epmd was running in the container.
  - After `epmd -daemon` it worked.
  - `elixir --sname`/`--name` starts epmd itself. `Node.start/2` does not.
- The stdio connection avoids that dependency. **Prefer `connection: :standard_io`** for pool
  workers. Use distribution only if a feature needs it (for example the `juggernaut.server`
  clients). With distribution, every peer shares the origin cookie, and its failure modes
  include `nodedown` on a busy network.

## Calls

- `:peer.call/4` has a **5000 ms default timeout**. [M] A timeout raises
  `exit({:timeout, {:gen_server, :call, ...}})` in the caller. ExUnit jobs must use
  `:peer.call/5` with an explicit timeout derived from the job budget, or `:infinity` plus
  our own watchdog.
- [M] An exception in the peer is raised again in the caller, with the remote stacktrace
  (`peer.erl:1560 do_call/4`). Wrap each job call and report an exception as
  infrastructure (exit 3), never as a verdict.
- [M] Output: `IO.puts` inside a stdio peer call was printed on the origin's stdout. Test
  output must be captured inside the peer (with our formatter, with no CLI formatter), or it
  will mix with the agent's JSON or NDJSON on stdout.
- [M] Round trip of `:peer.call(p, :erlang, :node, [])`: **mean 47 µs** over stdio (n=1000)
  and 39 µs for `:erpc.call` over distribution (n=1000).

## Lifecycle

- With `start_link`, the peer stops when the linked origin process exits, and it stops when
  it loses the control connection. Workers never outlive the run, even if the runner is
  killed.
- `:peer.stop/1` returned in under 1 ms [M], followed by `{:EXIT, pid, :normal}` to a
  trapping owner.
- [M] Boot time, without the app:
  - 81-87 ms for one stdio peer with the Elixir `-pa` paths.
  - 120 ms for one distributed peer.
  - 244 ms for 8 distributed peers booted in parallel.
  - `Application.ensure_all_started(:elixir)` in a peer took a few ms, and `:logger` 21 ms.
  - Not measured yet: the warm boot of notbot itself (app start, DB create and migrate).
    That is the number that matters, and the plan lists it as unmeasured.
- Each worker sets its partition (for example `MIX_TEST_PARTITION=_jg3`) through `env` at
  boot, then creates and migrates its database once, before any job. A mutant must never
  run in a peer whose app was started under a different partition.

## Found while building the pool (E4)

- [M] `:peer.start_link/1` returns `{:ok, pid, node}` (the node is `:nonode@nohost` over
  stdio), not `{:ok, pid}`.
- [M] Over `:standard_io` the peer relays **all** of its output (any process, the `user`
  device, Logger's default handler, Mix's shell) as IO requests to the group leader of
  the process that called `:peer.start_link/1`. Setting that process's group leader to a
  device of our own before the start captures everything. The device must answer
  `:getopts` (the peer's `elixir` application asks at start): a `StringIO` answers
  `{:error, :enotsup}` and the peer's `Mix.start/0` then fails.
- [M] `peer_down: :continue`: a peer that halts during `:peer.call/5` is noticed only when
  the call times out (the call waited its full 5,000 ms); `:peer.get_state/1` then says
  `{:down, {:exit_status, 3}}` and no message is sent. With `peer_down: :crash` the call
  fails at once, and the dying control process logs a GenServer termination report
  (`** (stop) {:exit_status, 3}`) through the controller's Logger. The pool keeps
  `:crash`; tests that halt a peer use `@tag :capture_log`.
- [M] A stdio peer started with only Elixir's own ebins and Juggernaut's ebin on `-pa`
  boots a Mix project; Mix adds the project's paths at `app.config`. Worker modules must
  be loaded before Mix runs (`Code.ensure_loaded!/1`), as Mix prunes code paths it does
  not know.
- [M] Warm boot of the `plain_lib` sandbox (Mix, config, a no-op compile, app start,
  tests required) about 1.1 s per peer, with 2 peers booting at once; `ecto_app` about
  1.2 s including `ecto.create` and `ecto.migrate` on existing databases. notbot not
  measured yet.

## Termination reports in the controller (F0)

- With `peer_down: :crash`, the `:peer` control process is a `gen_server` that traps exits.
  [M] When the process that started it with `start_link` is killed (a pool's worker that
  did not answer its shutdown in time, because it was booting again), the control process
  gets `{:EXIT, worker, :killed}`, stops with reason `killed` and logs a GenServer
  termination report whose `State:` is the whole `{:peer_state, ...}` record: the `erl`
  command line, the environment given to the peer and its port (notbot trial,
  `attempt3-run-human.log`).
- The report is an OTP `logger` event with
  `msg: {:report, %{label: {:gen_server, :terminate}, state: state}}`. A primary filter
  (`:logger.add_primary_filter/2`, a remote fun) sees it in the logging process before
  any handler; returning `:stop` drops it, `:ignore` passes it on. Adding a filter id
  twice returns `{:error, {:already_exist, id}}`.
- `Juggernaut.Pool.PeerReports` drops exactly the reports whose state is a `:peer_state`
  record; the worker records why its peer went (recycle reason, `:down` status, boot
  error). [M] `test/juggernaut/pool/peer_reports_test.exs` reproduces the report without
  the filter and shows it gone with it.
