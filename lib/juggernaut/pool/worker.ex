defmodule Juggernaut.Pool.Worker do
  @moduledoc """
  One warm worker: a GenServer that owns a `:peer` node booted in the sandbox and runs
  jobs in it, one at a time (design notes §10.5).

  The peer is started with `connection: :standard_io` (no distribution, no epmd) and
  `peer_down: :crash`, so a peer that dies (a mutant calling `System.halt/1`) is an exit
  this process sees, never a silent normal one (`docs/dependencies/peer.md`). Each peer is
  started by a holder: a process of its own, linked to the worker, that starts the peer,
  parks it (`Juggernaut.Peer.Boot.park/1`), tells the worker, and lives as long as the
  peer; a peer that dies takes its holder with it, which is the exit the worker sees.
  Everything the peer prints goes to a `Juggernaut.Pool.Output` kept by the worker, never
  to the controller's stdout. The peer is booted right after `start_link/1` returns;
  calls wait for the boot, so `ready/2` answers once it is done.

  A worker is recycled (its peer stopped, a fresh one started and booted) after a job
  that reports drift, after a job past its deadline (the peer is stopped mid-job), when
  its peer dies, when a canary job fails or drifts, or on `recycle/2`. Each recycle is
  recorded with its reason. A boot that fails leaves the worker failed: every later call
  answers the boot's infrastructure error (exit 3), so a broken setup is never retried
  in a loop.

  ## Spares

  With `:spare`, the worker keeps a spare peer parked beside its own: a fresh VM with the
  project loaded, which has touched no database and started no app (`Boot.park/1`), so it
  holds no database connection and can wait beside a peer that uses the same partition.
  A boot takes the spare, if there is one, and boots it the rest of the way
  (`Boot.resume/1`) once the old peer has stopped, then parks the next spare in the
  background: a recycle skips starting a VM and loading the project, and nothing the
  spare did can differ from what a fresh boot would have done. `:after_recycle` keeps a
  spare once the worker has recycled (a worker that recycles once tends to again);
  `:always` keeps one from the start. A reload (`reload/1`) replaces the spare, which
  loaded the project before the beams changed.

  ## Held workers

  With `hold: true` the worker boots nothing at start: it parks its spare and waits.
  `reboot/2` stops its peer, if any, and boots one with options merged over its `:boot`
  (a boot-lane job's switch and progress file), from the spare; `retire/1` stops the
  peer. A failed boot only fails that boot: the worker stays held, ready for the next.
  A held worker is the boot lane's per-slot worker (`Juggernaut.Runner.BootLane`), which
  boots once per job, so each job finds its VM already started and its project loaded.
  A held worker recycles as a pool worker does, booting again with the same overrides
  (the same mutant on), as a new boot-lane worker per job did.

  Options:

    * `:index` (required) - the worker index, or `:boot`;
    * `:sandbox` (required), `:deps_path` (default the sandbox's dependency mirror);
    * `:env` - rendered `{name, value}` pairs (`Juggernaut.Pool.Env.render/3`);
    * `:schedulers` - `+S` for the peer (default 2);
    * `:boot` - options of `Juggernaut.Peer.Boot.boot/1` other than the sandbox;
    * `:boot_timeout_ms` (default 600 000), `:slack_ms` added to each job deadline (2 000);
    * `:canary` - a job run every `:canary_every` jobs (default 200) to prove the worker
      still passes what passed at baseline; none by default (`set_canary/2`).
    * `:spare` - `:never` (default), `:after_recycle` or `:always` (see Spares);
    * `:hold` - `false` (default) or `true` (see Held workers);
    * `:cover` - a directory: the worker-side modules (`Juggernaut.Peer.*`) are
      cover-compiled in the peer and their coverage is exported there after the boot and
      after each job, for Juggernaut's own test coverage. Off by default.
    * `:vm` - `{module, arg}`: how the worker starts, calls and stops its VM
      (`Juggernaut.Pool.Vm`, the default with `nil`; a test gives a fake).
  """

  use GenServer

  alias Juggernaut.Error
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Peer.Footprint
  alias Juggernaut.Peer.Reload
  alias Juggernaut.Peer.Runner
  alias Juggernaut.Pool.Env
  alias Juggernaut.Pool.Output
  alias Juggernaut.Pool.PeerReports
  alias Juggernaut.Pool.Signal
  alias Juggernaut.Sandbox
  alias Juggernaut.Sandbox.Watch

  # How long a peer past its deadline has to say what it was running.
  @running_ms 2_000

  @opts NimbleOptions.new!(
          index: [type: {:or, [:pos_integer, {:in, [:boot]}]}, required: true],
          sandbox: [type: :string, required: true],
          deps_path: [type: :string],
          env: [type: {:list, {:tuple, [:string, :string]}}, default: []],
          schedulers: [type: :pos_integer, default: 2],
          boot: [type: :map, default: %{}],
          boot_timeout_ms: [type: :pos_integer, default: 600_000],
          slack_ms: [type: :non_neg_integer, default: 2_000],
          canary: [type: {:or, [:map, nil]}, default: nil],
          canary_every: [type: :pos_integer, default: 200],
          spare: [type: {:in, [:never, :after_recycle, :always]}, default: :never],
          hold: [type: :boolean, default: false],
          cover: [type: {:or, [:string, nil]}, default: nil],
          vm: [type: {:tuple, [:atom, :any]}, default: {Juggernaut.Pool.Vm, nil}]
        )

  @type recycle :: %{
          worker: pos_integer() | :boot,
          reason: String.t(),
          after_job: non_neg_integer()
        }

  @doc """
  Loads into the peer the beams that changed under the sandbox since they were loaded
  (`Juggernaut.Peer.Reload`), as the server does before a run on its warm pool. A module
  whose old code is still running, a module whose file ran as the peer started, or a
  load that fails, recycles the worker instead.
  `:ok`, or the error of a worker that failed to boot again.
  """
  @spec reload(GenServer.server()) :: :ok | {:error, Error.t()}
  def reload(worker), do: GenServer.call(worker, :reload, :infinity)

  @doc "Starts a worker; its peer boots right after. Unknown options raise."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, NimbleOptions.validate!(opts, @opts))

  @doc false
  def child_spec(opts),
    do: %{id: {__MODULE__, opts[:index]}, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Waits for the boot: `{:ok, info}` (`Juggernaut.Peer.Boot`) or the boot's error. A boot
  still running after `timeout`, or a worker that is not running, is an infrastructure
  error too: the caller never exits.
  """
  @spec ready(GenServer.server(), timeout()) :: {:ok, map()} | {:error, Error.t()}
  def ready(worker, timeout \\ :infinity) do
    GenServer.call(worker, :ready, timeout)
  catch
    :exit, reason -> {:error, not_ready(reason, timeout)}
  end

  @doc false
  @spec not_ready(term(), timeout()) :: Error.t()
  def not_ready({:timeout, _call}, timeout),
    do:
      Error.infrastructure("a worker did not boot within #{timeout} ms", %{
        category: "pool",
        retry: true,
        phase: "pool"
      })

  def not_ready(reason, _timeout) do
    Error.infrastructure("a worker is not running: #{inspect(reason, limit: 20)}", %{
      category: "pool",
      retry: true,
      phase: "pool"
    })
  end

  @doc """
  Boots a held worker's peer (see Held workers) with `overrides` merged over its `:boot`
  options: its old peer stopped first, its spare taken. `{:ok, info}` or the boot's
  error, as `ready/2` gives them; the worker stays held either way. A worker that is not
  running is an infrastructure error.
  """
  @spec reboot(GenServer.server(), map()) :: {:ok, map()} | {:error, Error.t()}
  def reboot(worker, overrides) do
    GenServer.call(worker, {:reboot, overrides}, :infinity)
  catch
    :exit, reason -> {:error, not_ready(reason, :infinity)}
  end

  @doc "Stops a held worker's peer, keeping its spare. `:ok`."
  @spec retire(GenServer.server()) :: :ok
  def retire(worker), do: GenServer.call(worker, :retire, :infinity)

  @doc """
  Runs `job` (`Juggernaut.Peer.Runner`) with a deadline of `deadline_ms` plus the slack.
  `{:ok, result}` carries the runner's result, or `%{status: :timeout}` past the deadline
  (with `running` and `running_modules`, what the peer was still running, when it said:
  `Juggernaut.Peer.Runner.running/1`), or `%{status: :down, reason: reason, signal:
  signal}` when the peer died during the job: `signal` names the signal it died by
  (`Juggernaut.Pool.Signal`), `nil` when it was none. Each result names its peer (`vm`,
  equal for runs on the same VM) and says whether no job had finished there before
  (`cold`): the runner judges a timeout kill by them (HOL-473, `Juggernaut.Runner.Retime`).
  """
  @spec run(GenServer.server(), map(), pos_integer()) :: {:ok, map()} | {:error, Error.t()}
  def run(worker, job, deadline_ms),
    do: GenServer.call(worker, {:run, job, deadline_ms}, :infinity)

  @doc "Recycles the worker now, recording `reason`."
  @spec recycle(GenServer.server(), String.t()) :: :ok | {:error, Error.t()}
  def recycle(worker, reason), do: GenServer.call(worker, {:recycle, reason}, :infinity)

  @doc "Sets the canary job."
  @spec set_canary(GenServer.server(), map()) :: :ok
  def set_canary(worker, job), do: GenServer.call(worker, {:canary, job}, :infinity)

  @doc """
  The worker's index, job count, recycles, boots (peers booted the whole way),
  `spare_boots` (how many of those boots took a spare), the spare's state (`nil`, `:parking` or `:parked`), boot info and the end of its peer's
  output.
  """
  @spec stats(GenServer.server()) :: map()
  def stats(worker), do: GenServer.call(worker, :stats, :infinity)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    # The peer's own termination report would repeat, with its whole state, what the
    # worker records about its going.
    :ok = PeerReports.install()
    {:ok, output} = Output.start_link()
    # The peer relays its output to the group leader of the process that starts it (its
    # holder, which takes the worker's).
    Process.group_leader(self(), output)

    state = %{
      opts: Map.new(opts),
      output: output,
      peer: nil,
      holder: nil,
      spare: nil,
      status: :booting,
      info: nil,
      overrides: %{},
      jobs: 0,
      warm: nil,
      boots: 0,
      spare_boots: 0,
      recycles: [],
      cover_id: System.unique_integer([:positive])
    }

    {:ok, state, {:continue, :boot}}
  end

  @impl GenServer
  def handle_continue(:boot, %{opts: %{hold: true}} = state),
    do: {:noreply, spared(%{state | status: :held})}

  def handle_continue(:boot, state), do: {:noreply, state |> boot(%{}) |> spared()}

  @impl GenServer
  # A failed worker answers its error, but for its stats; a held one also takes its next
  # boot and its retirement.
  def handle_call(request, from, %{status: {:failed, error}} = state) do
    if answers_failed?(request, state.opts.hold),
      do: request(request, from, state),
      else: {:reply, {:error, error}, state}
  end

  def handle_call(request, from, state), do: request(request, from, state)

  defp answers_failed?(:stats, _hold), do: true
  defp answers_failed?(:retire, hold), do: hold
  defp answers_failed?({:reboot, _overrides}, hold), do: hold
  defp answers_failed?(_request, _hold), do: false

  defp request(:ready, _from, state), do: {:reply, {:ok, state.info}, state}

  defp request({:run, job, deadline_ms}, from, state) do
    {vm, cold?} = {state.peer, state.peer != state.warm}
    {result, state} = job(state, job, deadline_ms + state.opts.slack_ms)
    result = Map.merge(result, %{vm: vm, cold: cold?})
    GenServer.reply(from, {:ok, result})
    {:noreply, after_job(state, result)}
  end

  defp request({:canary, job}, _from, state), do: {:reply, :ok, put_in(state.opts.canary, job)}

  defp request(:stats, _from, state) do
    stats = %{
      index: state.opts.index,
      env: state.opts.env,
      jobs: state.jobs,
      boots: state.boots,
      spare_boots: state.spare_boots,
      recycles: Enum.reverse(state.recycles),
      spare: spare_status(state.spare),
      info: state.info,
      output: Output.tail(state.output)
    }

    {:reply, stats, state}
  end

  defp request(request, _from, state), do: lifecycle(request, state)

  # The requests that stop, load or boot the worker's VM.
  defp lifecycle(:reload, state) do
    state =
      state
      |> discard_spare()
      |> reloaded(
        call(
          state.opts,
          state.peer,
          Reload,
          :run,
          [state.opts.sandbox, started(state.info)],
          60_000
        )
      )
      |> spared()

    {:reply, reply(state), state}
  end

  defp lifecycle({:recycle, reason}, state) do
    state = state |> recycled(reason) |> spared()
    {:reply, reply(state), state}
  end

  defp lifecycle({:reboot, overrides}, state) do
    Output.clear(state.output)
    state = %{stop_peer(state) | overrides: overrides}

    case boot(state, overrides) do
      %{status: {:failed, error}} = failed ->
        {:reply, {:error, error}, spared(%{failed | status: :held})}

      booted ->
        {:reply, {:ok, booted.info}, spared(booted)}
    end
  end

  defp lifecycle(:retire, state),
    do: {:reply, :ok, %{stop_peer(state) | status: :held, info: nil}}

  @impl GenServer
  def handle_info({:EXIT, pid, reason}, state), do: exited(pid, reason, state)
  def handle_info({:parked, holder, result}, state), do: parked(holder, result, state)

  defp exited(holder, reason, %{holder: holder} = state) do
    state = %{state | peer: nil, holder: nil}
    {:noreply, state |> recycled("the peer died between jobs: #{inspect(reason)}") |> spared()}
  end

  defp exited(holder, _reason, %{spare: %{holder: holder}} = state),
    do: {:noreply, %{state | spare: nil}}

  defp exited(_other, _reason, state), do: {:noreply, state}

  # The spare parked while the worker was idle (or failed to: the next boot parks one
  # itself and reports what fails).
  defp parked(holder, {:ok, _peer} = parked, %{spare: %{holder: holder}} = state),
    do: {:noreply, put_in(state.spare.parked, parked)}

  defp parked(holder, {:error, _reason}, %{spare: %{holder: holder}} = state),
    do: {:noreply, %{state | spare: nil}}

  # A spare discarded while it was parking.
  defp parked(_holder, {:ok, peer}, state) do
    stop(state.opts, peer)
    {:noreply, state}
  end

  defp parked(_holder, _failed, state), do: {:noreply, state}

  defp reloaded(state, {:ok, {:recycle, reason}}), do: recycled(state, "hot load: " <> reason)
  defp reloaded(state, {:ok, _modules}), do: cover_export(state)

  defp reloaded(state, other),
    do: recycled(state, "hot load: #{inspect(other, limit: 10)}")

  defp reply(%{status: {:failed, error}}), do: {:error, error}
  defp reply(_ready), do: :ok

  # What ran as the peer started (`Juggernaut.Peer.Boot`), for the hot load to check.
  defp started(%{boot_footprint: boot}), do: boot
  defp started(_info), do: nil

  # A peer for the worker: the parked spare, or one parked now; then booted the rest of
  # the way with `overrides`.
  # The sandbox is checked first (`Juggernaut.Sandbox.Watch`): a job may have damaged it,
  # and a recycle inside that job must not boot on it.
  defp boot(state, overrides, again? \\ true) do
    generation = Watch.check(state.opts.sandbox)
    spare_boots = if state.spare, do: state.spare_boots + 1, else: state.spare_boots
    {parked, state} = take_parked(state)

    case parked do
      {:ok, holder, peer} ->
        state = %{state | peer: peer, holder: holder, spare_boots: spare_boots}
        resume(state, overrides, {generation, again?})

      {:error, reason} ->
        boot_failed(state, overrides, reason, {generation, again?})
    end
  end

  defp resume(state, overrides, attempt) do
    case call(state.opts, state.peer, Boot, :resume, [overrides], state.opts.boot_timeout_ms) do
      {:ok, info} ->
        cover_export(%{state | status: :ready, info: info, boots: state.boots + 1})

      {:error, reason} ->
        boot_failed(state, overrides, reason, attempt)
    end
  end

  # A boot that failed while the sandbox was put back under it (the watch restored files
  # since this boot checked it) boots once more, on the restored sandbox (HOL-166).
  defp boot_failed(state, overrides, reason, {generation, true}) do
    if Watch.check(state.opts.sandbox) != generation,
      do: state |> stop_peer() |> boot(overrides, false),
      else: failed(state, reason)
  end

  defp boot_failed(state, _overrides, reason, {_generation, false}), do: failed(state, reason)

  defp take_parked(%{spare: nil} = state), do: {await_parked(start_holder(state.opts)), state}

  defp take_parked(%{spare: %{holder: holder, parked: nil}} = state),
    do: {await_parked(holder), %{state | spare: nil}}

  defp take_parked(%{spare: %{holder: holder, parked: parked}} = state),
    do: {taken(holder, parked), %{state | spare: nil}}

  defp await_parked(holder) do
    receive do
      {:parked, ^holder, parked} -> taken(holder, parked)
      {:EXIT, ^holder, reason} -> {:error, {:call, {:exit, reason}}}
    end
  end

  defp taken(holder, {:ok, peer}), do: {:ok, holder, peer}
  defp taken(_holder, {:error, reason}), do: {:error, reason}

  # Parks the next spare when the worker keeps one and has none.
  defp spared(%{spare: nil, status: status} = state) when status in [:ready, :held] do
    if spare?(state.opts.spare, state.recycles),
      do: %{state | spare: %{holder: start_holder(state.opts), parked: nil}},
      else: state
  end

  defp spared(state), do: state

  @doc "Whether a worker with the `:spare` option `spare` and its `recycles` keeps a spare."
  @spec spare?(:never | :after_recycle | :always, list()) :: boolean()
  def spare?(:always, _recycles), do: true
  def spare?(:after_recycle, recycles), do: recycles != []
  def spare?(:never, _recycles), do: false

  defp spare_status(nil), do: nil
  defp spare_status(%{parked: nil}), do: :parking
  defp spare_status(%{parked: {:ok, _peer}}), do: :parked

  defp discard_spare(%{spare: nil} = state), do: state

  defp discard_spare(%{spare: %{parked: {:ok, peer}}} = state) do
    stop(state.opts, peer)
    %{state | spare: nil}
  end

  # Still parking: its `{:parked, ...}` message, when it comes, stops the peer.
  defp discard_spare(state), do: %{state | spare: nil}

  # The holder: starts a peer, cover-compiles it when covering, parks it and tells the
  # worker `{:parked, holder, {:ok, peer} | {:error, reason}}`, then lives as long as the
  # peer. Linked both ways: a peer that dies kills it (the worker sees the exit), and a
  # worker that dies kills it, which stops the peer (its parent).
  defp start_holder(opts) do
    worker = self()
    spawn_link(fn -> hold(worker, opts) end)
  end

  defp hold(worker, opts) do
    # Parking loads the project from the sandbox: check it first.
    _generation = Watch.check(opts.sandbox)

    with {:ok, peer} <- start_peer(opts),
         :ok <- cover_compile(peer, opts),
         {:ok, _parked} <- park(peer, opts) do
      send(worker, {:parked, self(), {:ok, peer}})
      watch(peer)
    else
      {:error, reason} -> send(worker, {:parked, self(), {:error, reason}})
    end
  end

  defp park(peer, opts) do
    case call(opts, peer, Boot, :park, [boot_opts(opts)], opts.boot_timeout_ms) do
      {:ok, _clocks} = ok ->
        ok

      error ->
        stop(opts, peer)
        error
    end
  end

  defp watch(peer) do
    ref = Process.monitor(peer)

    receive do
      {:DOWN, ^ref, :process, ^peer, _reason} -> :ok
    end
  end

  defp boot_opts(opts) do
    opts.boot
    |> Map.put(:sandbox, opts.sandbox)
    |> Map.put(:env_names, Enum.map(opts.env, &elem(&1, 0)))
  end

  defp start_peer(opts) do
    deps = Map.get_lazy(opts, :deps_path, fn -> Sandbox.deps_dir(opts.sandbox) end)

    {vm, arg} = opts.vm

    vm.start(arg, %{
      connection: :standard_io,
      peer_down: :crash,
      wait_boot: 60_000,
      args: Env.args(opts.schedulers, Env.code_paths()),
      env: Env.os_env(deps, opts.env)
    })
  end

  defp failed(state, reason) do
    state = stop_peer(state)
    error = boot_error(state.opts.index, reason, Output.tail(state.output))
    %{state | status: {:failed, error}, info: nil}
  end

  @doc false
  @spec boot_error(pos_integer() | :boot, term(), String.t()) :: Error.t()
  def boot_error(index, reason, output) do
    {stage, message} = boot_reason(reason)
    tail = output |> String.split("\n") |> Enum.take(-30) |> Enum.join("\n")
    # The peer that did not start or answer (a loaded host) may next time; a project that
    # fails to start fails again, unless its database ran out of connections (`Error`).
    details = %{
      category: "pool",
      retry: stage == :peer,
      worker: index,
      stage: stage,
      output: tail
    }

    # A boot call lost to a deadline or a dead peer says which (`lost/1`), and the signal
    # a dead peer died by, if any.
    details =
      case reason do
        {:call, lost} -> Map.merge(details, lost_details(lost(lost)))
        _other -> details
      end

    Error.infrastructure("worker #{index} failed to boot (#{stage}): #{message}", details)
  end

  defp lost_details(%{status: :down, signal: signal}), do: %{lost: :down, signal: signal}
  defp lost_details(%{status: status}), do: %{lost: status}

  defp boot_reason(%{stage: stage, message: message}), do: {stage, message}
  defp boot_reason({:start, reason}), do: {:peer, "the peer did not start: #{inspect(reason)}"}
  defp boot_reason({:call, reason}), do: {:peer, "the boot call failed: #{inspect(reason)}"}

  # A VM's call (`:peer.call/5`) raises the peer's exception again and exits on a
  # timeout or a dead peer; all of them come back as `{:error, {:call, reason}}`.
  defp call(opts, peer, module, fun, args, timeout) do
    case vm_call(opts, peer, module, fun, args, timeout) do
      {:ok, _info} = ok -> ok
      {:error, %{stage: _stage}} = error -> error
      result -> {:ok, result}
    end
  catch
    kind, reason -> {:error, {:call, {kind, reason}}}
  end

  defp job(state, job, deadline_ms) do
    with {:ok, _armed} <- arm(state, job),
         {:ok, result} <- call(state.opts, state.peer, Runner, :run_job, [job], deadline_ms) do
      {result, cover_export(%{state | warm: state.peer})}
    else
      {:error, {:call, reason}} ->
        {reason |> lost() |> Map.merge(running(state, reason)), stop_peer(state)}
    end
  end

  # A job past its deadline: the tests and modules the peer was still running
  # (`Runner.running/1`), asked before the peer is stopped; nothing when it cannot say.
  defp running(state, {:exit, {:timeout, _call}}) do
    case call(state.opts, state.peer, Runner, :running, [], @running_ms) do
      {:ok, %{running: _tests} = running} -> running
      _no_answer -> %{}
    end
  end

  defp running(_state, _reason), do: %{}

  # A job that measures its footprint has the worker's call counting armed first, in a
  # call of its own, so arming (once per worker) never counts against the job's deadline.
  defp arm(state, %{footprint: true}),
    do: call(state.opts, state.peer, Footprint, :arm_apps, [], state.opts.boot_timeout_ms)

  defp arm(_state, _job), do: {:ok, :not_measured}

  @doc false
  @spec lost(term()) :: map()
  def lost({:exit, {:timeout, _call}}), do: %{status: :timeout}

  def lost({_kind, reason}),
    do: %{status: :down, reason: inspect(reason, limit: 20), signal: Signal.of(reason)}

  defp after_job(state, result) do
    state = %{state | jobs: state.jobs + 1}

    case recycle_reason(result) do
      nil -> canary(state)
      reason -> state |> recycled(reason) |> spared()
    end
  end

  @doc "Why a job's result recycles its worker, or `nil`."
  @spec recycle_reason(map()) :: String.t() | nil
  def recycle_reason(%{status: :timeout}), do: "the job passed its deadline"

  def recycle_reason(%{status: :down, reason: reason}),
    do: "the peer died during the job: #{reason}"

  def recycle_reason(%{drift: [_ | _] = drift}), do: "drift: " <> Enum.join(drift, "; ")
  def recycle_reason(_healthy), do: nil

  defp canary(state) do
    if canary_due?(state.opts.canary, state.jobs, state.opts.canary_every),
      do: run_canary(state),
      else: state
  end

  @doc "Whether a canary runs after job number `jobs`."
  @spec canary_due?(map() | nil, non_neg_integer(), pos_integer()) :: boolean()
  def canary_due?(nil, _jobs, _every), do: false
  def canary_due?(_canary, jobs, every), do: rem(jobs, every) == 0

  defp run_canary(state) do
    canary = state.opts.canary
    {result, state} = job(state, canary, canary_deadline(canary) + state.opts.slack_ms)

    case canary_reason(result) do
      nil -> state
      reason -> state |> recycled(reason) |> spared()
    end
  end

  @doc """
  The canary's deadline (ms): its per-test `:timeout_ms` (60 000 when unset) for each
  selected test, as the baseline gives a shard.
  """
  @spec canary_deadline(map()) :: pos_integer()
  def canary_deadline(canary) do
    Map.get(canary, :timeout_ms, 60_000) * max(Enum.count(Map.get(canary, :only_test_ids, [])), 1)
  end

  @doc """
  Why a canary's result recycles its worker, or `nil`: a canary proves the worker only
  when it passes and leaves no drift.
  """
  @spec canary_reason(map()) :: String.t() | nil
  def canary_reason(%{status: :ok, counts: %{failed: 0}, drift: []}), do: nil

  def canary_reason(%{status: :ok, counts: %{failed: 0}, drift: drift}),
    do: "the canary job drifted: " <> Enum.join(drift, "; ")

  def canary_reason(result),
    do: "the canary job failed: #{inspect(Map.take(result, [:status, :counts]))}"

  @cover_modules [
    Boot,
    Runner,
    Juggernaut.Peer.Footprint,
    Juggernaut.Peer.Formatter,
    Juggernaut.Peer.Snapshot,
    Juggernaut.Peer.Health,
    Juggernaut.Peer.Recorder,
    Juggernaut.Peer.Reload,
    Juggernaut.Peer.Switch
  ]

  defp cover_compile(_peer, %{cover: nil}), do: :ok

  defp cover_compile(peer, opts) do
    {:ok, _cover} = vm_call(opts, peer, :cover, :start, [])
    _compiled = vm_call(opts, peer, :cover, :compile_beam, [@cover_modules])
    :ok
  end

  # Boot-lane workers share the index `:boot` and can run at once, so each exports to a
  # file of its own.
  defp cover_tag(%{opts: %{index: :boot}, cover_id: id}), do: "boot-#{id}"
  defp cover_tag(state), do: state.opts.index

  defp cover_export(%{opts: %{cover: nil}} = state), do: state

  defp cover_export(state) do
    file = Path.join(state.opts.cover, "worker-#{cover_tag(state)}-#{state.boots}.coverdata")
    :ok = vm_call(state.opts, state.peer, :cover, :export, [String.to_charlist(file)])
    state
  end

  defp recycled(state, reason) do
    state = stop_peer(state)
    record = %{worker: state.opts.index, reason: reason, after_job: state.jobs}
    Output.clear(state.output)
    boot(%{state | status: :booting, recycles: [record | state.recycles]}, state.overrides)
  end

  defp stop_peer(%{peer: nil} = state), do: %{state | holder: nil}

  defp stop_peer(state) do
    stop(state.opts, state.peer)
    %{state | peer: nil, holder: nil}
  end

  defp vm_call(%{vm: {vm, _arg}}, peer, module, fun, args, timeout \\ 60_000),
    do: vm.call(peer, module, fun, args, timeout)

  defp stop(%{vm: {vm, _arg}}, peer), do: vm.stop(peer)
end
