defmodule Juggernaut.Pool.WorkerTest do
  @moduledoc """
  A worker's life on a fake VM (`Juggernaut.FakeVm`, HOL-150): its boot and the boot's
  failures, jobs, deadlines, deaths, canaries, reloads, recycles, spares, held workers
  and the coverage export. The fixture tests run the same worker on real peers.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.FakeVm
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Peer.Footprint
  alias Juggernaut.Peer.Reload
  alias Juggernaut.Peer.Runner
  alias Juggernaut.Pool.Env
  alias Juggernaut.Pool.Worker
  alias Juggernaut.Sandbox

  @sandbox "/nowhere/sandbox"
  @boot [{"lib/app.ex", App, :start, 2}]
  @info %{env: %{"MIX_TEST_PARTITION" => "_jg1"}, databases: [], boot_footprint: @boot}
  @ok %{status: :ok, counts: %{failed: 0}, drift: []}

  # A script for the fake VM: each call is told to the test as `{:vm, vm, call}` and
  # answered by `answers` (a value, or a function of the call) or the healthy default.
  defp script(answers \\ %{}) do
    test = self()

    fn call ->
      send(test, {:vm, self(), call})
      send(test, {:vm_timeout, name(call), FakeVm.timeout()})

      case Map.fetch(answers, name(call)) do
        {:ok, answer} when is_function(answer, 1) -> answer.(call)
        {:ok, answer} -> answer
        :error -> healthy(call)
      end
    end
  end

  defp name({:start, _peer_opts}), do: :start
  defp name({module, fun, _args}), do: {module, fun}

  defp healthy({:start, _peer_opts}), do: :ok
  defp healthy({Boot, :park, [_opts]}), do: {:ok, %{parked_ms: 1}}
  defp healthy({Boot, :resume, [_overrides]}), do: {:ok, @info}
  defp healthy({Runner, :run_job, [_job]}), do: @ok
  defp healthy({Runner, :running, []}), do: %{running: ["test slow"], running_modules: [Slow]}
  defp healthy({Reload, :run, [_sandbox, _boot]}), do: [Reloaded]
  defp healthy({Footprint, :arm_apps, []}), do: :armed
  defp healthy({:cover, :start, []}), do: {:ok, self()}
  defp healthy({:cover, :compile_beam, [modules]}), do: Enum.map(modules, &{:ok, &1})
  defp healthy({:cover, :export, [_file]}), do: :ok

  # Answers that change from one call to the next: `answers` in order, the last kept.
  defp in_turn(answers) do
    {:ok, agent} = Agent.start_link(fn -> answers end)

    fn _call ->
      Agent.get_and_update(agent, fn
        [last] -> {last, [last]}
        [next | rest] -> {next, rest}
      end)
    end
  end

  defp start(script, opts \\ []) do
    opts = Keyword.merge([index: 1, sandbox: @sandbox, vm: {FakeVm, script}], opts)
    start_supervised!({Worker, opts})
  end

  # A result with its VM left out, for the tests that match it whole.
  defp bare({:ok, result}), do: {:ok, Map.delete(result, :vm)}

  defp started(script, opts \\ []) do
    worker = start(script, opts)
    assert {:ok, @info} = Worker.ready(worker)
    worker
  end

  defp vm_started do
    assert_receive {:vm, vm, {:start, _peer_opts}}, 5_000
    vm
  end

  # The message `worker` is next sent that matches `pattern` (traced, so the test waits
  # for the message itself rather than for time to pass).
  defp trace(worker), do: :erlang.trace(worker, true, [:receive])

  # The worker's spare reaching `status` (`Worker.stats/1`). The spare a worker parks as
  # it starts can report before a trace set once `start/2` has returned sees anything, so
  # its first park is awaited by the worker's own state, for up to 5 s.
  defp await_spare(worker, status, tries \\ 500) do
    case Worker.stats(worker).spare do
      ^status ->
        :ok

      _other when tries > 0 ->
        Process.sleep(10)
        await_spare(worker, status, tries - 1)

      other ->
        flunk("the spare is #{inspect(other)}, never #{inspect(status)}")
    end
  end

  defmacrop assert_delivered(worker, pattern) do
    quote do
      assert_receive {:trace, ^unquote(worker), :receive, unquote(pattern)}, 5_000
    end
  end

  describe "a boot" do
    test "starts the VM with the worker's environment, parks it and boots it the rest of the way" do
      worker =
        started(script(),
          env: [{"MIX_TEST_PARTITION", "_jg1"}],
          schedulers: 3,
          boot: %{switch: 7}
        )

      assert_receive {:vm, vm, {:start, peer_opts}}, 5_000
      assert peer_opts.connection == :standard_io
      assert peer_opts.peer_down == :crash
      assert peer_opts.wait_boot == 60_000
      assert peer_opts.args == Env.args(3, Env.code_paths())

      assert peer_opts.env ==
               Env.os_env(Sandbox.deps_dir(@sandbox), [{"MIX_TEST_PARTITION", "_jg1"}])

      assert_receive {:vm, ^vm, {Boot, :park, [park]}}, 5_000
      assert park == %{switch: 7, sandbox: @sandbox, env_names: ["MIX_TEST_PARTITION"]}
      assert_receive {:vm, ^vm, {Boot, :resume, [%{}]}}, 5_000
      assert_receive {:vm_timeout, {Boot, :park}, 600_000}, 5_000
      assert_receive {:vm_timeout, {Boot, :resume}, 600_000}, 5_000

      stats = Worker.stats(worker)
      assert %{index: 1, jobs: 0, boots: 1, spare_boots: 0, recycles: [], spare: nil} = stats
      assert stats.info == @info
      assert stats.env == [{"MIX_TEST_PARTITION", "_jg1"}]
    end

    test "the dependency mirror can be given" do
      started(script(), deps_path: "/deps", env: [])
      assert_receive {:vm, _vm, {:start, peer_opts}}, 5_000
      assert peer_opts.env == Env.os_env("/deps", [])
    end

    test "a VM that does not start fails the worker for good, with a retryable error" do
      worker = start(script(%{start: {:error, :no_exec}}))

      assert {:error, error} = Worker.ready(worker)
      assert error.message == "worker 1 failed to boot (peer): the peer did not start: :no_exec"
      assert {error.category, error.retry} == {"pool", true}
      assert %{stage: :peer, worker: 1} = error.details

      for call <- [&Worker.ready/1, &Worker.reload/1, &Worker.recycle(&1, "again")],
          do: assert(call.(worker) == {:error, error})

      assert Worker.run(worker, %{}, 1_000) == {:error, error}
      assert Worker.set_canary(worker, %{}) == {:error, error}
      assert Worker.retire(worker) == {:error, error}
      assert Worker.reboot(worker, %{}) == {:error, error}
      assert %{info: nil, boots: 0} = Worker.stats(worker)
    end

    test "a project that fails to park fails the worker with the stage, what the VM printed, " <>
           "and the VM stopped" do
      park = fn _call ->
        IO.puts("** (CompileError) lib/broken.ex:1")
        {:error, %{stage: :project, message: "the project did not load"}}
      end

      worker = start(script(%{{Boot, :park} => park}))
      vm = vm_started()
      ref = Process.monitor(vm)

      assert {:error, error} = Worker.ready(worker)
      assert error.message == "worker 1 failed to boot (project): the project did not load"
      assert %{stage: :project} = error.details
      assert error.retry == false
      assert error.details.output =~ "** (CompileError) lib/broken.ex:1"
      refute Map.has_key?(error.details, :lost)
      assert_receive {:DOWN, ^ref, :process, ^vm, _reason}, 5_000
      refute_received {:vm, ^vm, {Boot, :resume, _}}
    end

    test "a boot call that raises or passes its deadline says how it was lost" do
      raised =
        start(script(%{{Boot, :resume} => {:fake_vm, :raise, RuntimeError.exception("x")}}))

      assert {:error, error} = Worker.ready(raised)
      assert error.message =~ "worker 1 failed to boot (peer): the boot call failed: {:error,"
      assert %{stage: :peer, lost: :down} = error.details
      assert error.retry

      hung =
        start(script(%{{Boot, :resume} => {:fake_vm, :hang}}), index: 2, boot_timeout_ms: 20)

      assert {:error, %{details: %{lost: :timeout, worker: 2}}} = Worker.ready(hung)
    end

    test "a boot still running past the caller's timeout is an error, and the caller lives" do
      worker = start(script(%{{Boot, :resume} => {:fake_vm, :hang}}), boot_timeout_ms: 200)

      assert {:error, error} = Worker.ready(worker, 10)
      assert error.message == "a worker did not boot within 10 ms"
      assert {error.category, error.retry, error.details} == {"pool", true, %{phase: "pool"}}
    end

    test "a worker that is not running is an error, not an exit" do
      worker = start(script())
      Worker.ready(worker)
      stop_supervised!({Worker, 1})

      assert {:error, error} = Worker.ready(worker)
      assert error.message =~ "a worker is not running: "
      assert {:error, %{category: "pool", retry: true}} = Worker.reboot(worker, %{})
    end
  end

  describe "a job" do
    test "runs in the VM within its deadline plus the slack, and counts" do
      job = %{only_test_ids: [:a]}
      worker = started(script(), slack_ms: 5)
      vm = vm_started()

      assert bare(Worker.run(worker, job, 1_000)) == {:ok, Map.put(@ok, :cold, true)}
      assert_receive {:vm, ^vm, {Runner, :run_job, [^job]}}, 5_000
      assert_receive {:vm_timeout, {Runner, :run_job}, 1_005}, 5_000
      refute_received {:vm, ^vm, {Footprint, :arm_apps, []}}
      assert %{jobs: 1, boots: 1, recycles: []} = Worker.stats(worker)
    end

    test "that measures its footprint has the call counting armed first" do
      worker = started(script())
      vm = vm_started()

      assert {:ok, @ok} = Worker.run(worker, %{footprint: true}, 1_000)
      assert_receive {:vm, ^vm, {Footprint, :arm_apps, []}}, 5_000
      assert_receive {:vm_timeout, {Footprint, :arm_apps}, 600_000}, 5_000
      assert_receive {:vm, ^vm, {Runner, :run_job, [%{footprint: true}]}}, 5_000
    end

    test "past its deadline is a timeout naming what ran, and the worker boots again" do
      worker = started(script(%{{Runner, :run_job} => {:fake_vm, :hang}}), slack_ms: 0)
      vm = vm_started()
      ref = Process.monitor(vm)

      assert bare(Worker.run(worker, %{}, 20)) ==
               {:ok,
                %{status: :timeout, running: ["test slow"], running_modules: [Slow], cold: true}}

      assert_receive {:vm_timeout, {Runner, :running}, 2_000}, 5_000

      assert_receive {:DOWN, ^ref, :process, ^vm, _reason}, 5_000
      assert_receive {:vm, fresh, {:start, _peer_opts}}, 5_000
      refute fresh == vm

      assert %{jobs: 1, boots: 2, recycles: [recycle]} = Worker.stats(worker)
      assert recycle == %{worker: 1, reason: "the job passed its deadline", after_job: 1}
    end

    test "past its deadline in a VM that cannot say what it ran is a bare timeout" do
      answers = %{
        {Runner, :run_job} => {:fake_vm, :hang},
        {Runner, :running} => {:fake_vm, :raise, RuntimeError.exception("gone")}
      }

      worker = started(script(answers), slack_ms: 0)
      assert bare(Worker.run(worker, %{}, 20)) == {:ok, %{status: :timeout, cold: true}}
    end

    test "in a VM that dies is :down with the reason, and the worker boots again" do
      worker = started(script(%{{Runner, :run_job} => in_turn([{:fake_vm, :die, :halted}, @ok])}))

      assert {:ok, %{status: :down, reason: reason}} = Worker.run(worker, %{}, 1_000)
      assert reason =~ ":halted"
      refute_received {:vm, _vm, {Runner, :running, []}}

      assert %{boots: 2, recycles: [%{reason: "the peer died during the job: " <> ^reason}]} =
               Worker.stats(worker)

      assert bare(Worker.run(worker, %{}, 1_000)) == {:ok, Map.put(@ok, :cold, true)}
    end

    test "that drifts recycles the worker, naming the drift" do
      drifted = %{@ok | drift: ["processes grew", "ports grew"]}
      worker = started(script(%{{Runner, :run_job} => drifted}))

      assert bare(Worker.run(worker, %{}, 1_000)) == {:ok, Map.put(drifted, :cold, true)}

      assert %{recycles: [%{reason: "drift: processes grew; ports grew", after_job: 1}]} =
               Worker.stats(worker)
    end

    # HOL-473: the runner believes a timeout kill only on a test that passed with no
    # mutant on the same VM first, so each result names its VM and whether it was the
    # first job there.
    test "names its VM and says whether it was the first job there (cold)" do
      hang_once = in_turn([@ok, @ok, {:fake_vm, :hang}, @ok, @ok])
      worker = started(script(%{{Runner, :run_job} => hang_once}), slack_ms: 0)

      assert {:ok, %{cold: true, vm: first}} = Worker.run(worker, %{}, 1_000)
      assert {:ok, %{cold: false, vm: ^first}} = Worker.run(worker, %{}, 1_000)
      assert {:ok, %{status: :timeout, cold: false, vm: ^first}} = Worker.run(worker, %{}, 50)
      # Past its deadline the worker booted a fresh VM: its first job is cold again.
      assert {:ok, %{status: :ok, cold: true, vm: second}} = Worker.run(worker, %{}, 1_000)
      refute second == first

      assert Worker.recycle(worker, "asked") == :ok
      assert {:ok, %{cold: true, vm: third}} = Worker.run(worker, %{}, 1_000)
      refute third in [first, second]
    end
  end

  describe "the canary" do
    test "runs after every canary_every jobs with its own deadline; passing, it changes nothing" do
      canary = %{canary: true, only_test_ids: [:a, :b], timeout_ms: 5}
      worker = started(script(), canary_every: 2, canary: canary)
      vm = vm_started()

      assert {:ok, @ok} = Worker.run(worker, %{n: 1}, 1_000)
      assert_receive {:vm, ^vm, {Runner, :run_job, [%{n: 1}]}}, 5_000
      refute_received {:vm, ^vm, {Runner, :run_job, [^canary]}}

      assert {:ok, @ok} = Worker.run(worker, %{n: 2}, 1_000)
      assert_receive {:vm, ^vm, {Runner, :run_job, [%{n: 2}]}}, 5_000
      assert_receive {:vm, ^vm, {Runner, :run_job, [^canary]}}, 5_000
      # Its deadline: 5 ms for each of its two tests, and the default slack.
      assert_receive {:vm_timeout, {Runner, :run_job}, 2_010}, 5_000
      assert %{jobs: 2, recycles: []} = Worker.stats(worker)
    end

    test "set later, it is the one that runs" do
      worker = started(script(), canary_every: 1)
      vm = vm_started()

      assert {:ok, @ok} = Worker.run(worker, %{n: 1}, 1_000)
      assert Worker.set_canary(worker, %{canary: 2}) == :ok
      assert {:ok, @ok} = Worker.run(worker, %{n: 2}, 1_000)

      assert_receive {:vm, ^vm, {Runner, :run_job, [%{canary: 2}]}}, 5_000
      refute_received {:vm, ^vm, {Runner, :run_job, [%{canary: 2}]}}
    end

    test "that fails or drifts recycles the worker" do
      failing = fn
        {Runner, :run_job, [%{canary: true}]} -> %{@ok | counts: %{failed: 1}}
        _job -> @ok
      end

      worker =
        started(script(%{{Runner, :run_job} => failing}),
          canary_every: 1,
          canary: %{canary: true}
        )

      assert {:ok, @ok} = Worker.run(worker, %{}, 1_000)

      assert %{recycles: [%{reason: "the canary job failed: " <> _}], boots: 2} =
               Worker.stats(worker)

      drifting = fn
        {Runner, :run_job, [%{canary: true}]} -> %{@ok | drift: ["ets grew"]}
        _job -> @ok
      end

      other =
        started(script(%{{Runner, :run_job} => drifting}),
          index: 2,
          canary_every: 1,
          canary: %{canary: true}
        )

      assert {:ok, @ok} = Worker.run(other, %{}, 1_000)

      assert %{recycles: [%{reason: "the canary job drifted: ets grew", worker: 2}]} =
               Worker.stats(other)
    end
  end

  describe "a recycle" do
    test "on request records the reason and the job count, and forgets the VM's output" do
      worker = started(script(%{{Runner, :run_job} => fn _ -> IO.puts("noise") && @ok end}))
      vm = vm_started()
      assert {:ok, @ok} = Worker.run(worker, %{}, 1_000)
      assert Worker.stats(worker).output =~ "noise"
      ref = Process.monitor(vm)

      assert Worker.recycle(worker, "asked") == :ok
      assert_receive {:DOWN, ^ref, :process, ^vm, _reason}, 5_000

      assert %{recycles: [%{worker: 1, reason: "asked", after_job: 1}], boots: 2, output: ""} =
               Worker.stats(worker)
    end

    test "when the VM dies between jobs, the worker boots again" do
      worker = started(script())
      vm = vm_started()
      Process.exit(vm, :kill)

      assert_receive {:vm, _fresh, {:start, _peer_opts}}, 5_000

      assert %{recycles: [%{reason: "the peer died between jobs: :killed"}], boots: 2} =
               Worker.stats(worker)

      assert {:ok, @ok} = Worker.run(worker, %{}, 1_000)
    end

    test "whose boot fails leaves the worker failed" do
      worker =
        started(
          script(%{
            {Boot, :resume} => in_turn([{:ok, @info}, {:error, %{stage: :app, message: "down"}}])
          })
        )

      assert {:error, error} = Worker.recycle(worker, "asked")
      assert error.message == "worker 1 failed to boot (app): down"
      assert Worker.ready(worker) == {:error, error}
      assert %{recycles: [%{reason: "asked"}]} = Worker.stats(worker)
    end
  end

  describe "a reload" do
    test "loads the changed beams in the VM and keeps it" do
      worker = started(script())
      vm = vm_started()

      assert Worker.reload(worker) == :ok
      assert_receive {:vm, ^vm, {Reload, :run, [@sandbox, @boot]}}, 5_000
      assert_receive {:vm_timeout, {Reload, :run}, 60_000}, 5_000
      assert %{boots: 1, recycles: []} = Worker.stats(worker)
    end

    test "that cannot load in place, or fails, recycles the worker" do
      worker = started(script(%{{Reload, :run} => {:recycle, "A is still running"}}))
      assert Worker.reload(worker) == :ok

      assert %{recycles: [%{reason: "hot load: A is still running"}], boots: 2} =
               Worker.stats(worker)

      raising =
        started(script(%{{Reload, :run} => {:fake_vm, :raise, RuntimeError.exception("no")}}),
          index: 2
        )

      assert Worker.reload(raising) == :ok

      assert %{recycles: [%{reason: "hot load: {:error, {:call, {:error," <> _}]} =
               Worker.stats(raising)
    end
  end

  describe "spares" do
    test ":always parks a spare from the start, and a recycle boots it instead of a new VM" do
      worker = start(script(), spare: :always)
      trace(worker)
      assert {:ok, @info} = Worker.ready(worker)
      _first = vm_started()
      spare = vm_started()
      await_spare(worker, :parked)
      assert %{spare: :parked, spare_boots: 0} = Worker.stats(worker)

      assert Worker.recycle(worker, "asked") == :ok
      assert_receive {:vm, ^spare, {Boot, :resume, [%{}]}}, 5_000
      assert %{boots: 2, spare_boots: 1} = Worker.stats(worker)

      # The next spare parks behind it.
      next = vm_started()
      assert_delivered(worker, {:parked, _holder, {:ok, ^next}})
      assert %{spare: :parked} = Worker.stats(worker)
    end

    test "a recycle with the spare still parking waits for it" do
      gate = self()

      park =
        in_turn([
          {:ok, %{}},
          fn ->
            send(gate, {:parking, self()})
            receive(do: (:go -> {:ok, %{}}))
          end
        ])

      worker =
        started(script(%{{Boot, :park} => fn call -> run(park.(call)) end}), spare: :always)

      assert_receive {:parking, spare}, 5_000
      assert %{spare: :parking} = Worker.stats(worker)

      task = Task.async(fn -> Worker.recycle(worker, "asked") end)
      send(spare, :go)
      assert Task.await(task) == :ok
      assert %{spare_boots: 1, boots: 2} = Worker.stats(worker)
    end

    test ":after_recycle keeps a spare only once the worker has recycled; :never none" do
      worker = started(script(), spare: :after_recycle)
      assert %{spare: nil} = Worker.stats(worker)
      trace(worker)

      assert Worker.recycle(worker, "asked") == :ok
      _first = vm_started()
      _booted = vm_started()
      spare = vm_started()
      assert_delivered(worker, {:parked, _holder, {:ok, ^spare}})
      assert %{spare: :parked, spare_boots: 0} = Worker.stats(worker)

      never = started(script(), index: 2)
      assert Worker.recycle(never, "asked") == :ok
      assert %{spare: nil} = Worker.stats(never)
    end

    test "a reload stops the parked spare and parks a new one" do
      worker = start(script(), spare: :always)
      trace(worker)
      assert {:ok, @info} = Worker.ready(worker)
      _first = vm_started()
      spare = vm_started()
      await_spare(worker, :parked)
      ref = Process.monitor(spare)

      assert Worker.reload(worker) == :ok
      assert_receive {:DOWN, ^ref, :process, ^spare, _reason}, 5_000
      next = vm_started()
      assert_delivered(worker, {:parked, _holder, {:ok, ^next}})
    end

    test "a spare discarded while it parks is stopped once it has parked" do
      gate = self()

      park =
        in_turn([
          {:ok, %{}},
          fn ->
            send(gate, {:parking, self()})
            receive(do: (:go -> {:ok, %{}}))
          end,
          {:ok, %{}}
        ])

      worker =
        started(script(%{{Boot, :park} => fn call -> run(park.(call)) end}), spare: :always)

      assert_receive {:parking, spare}, 5_000
      ref = Process.monitor(spare)

      assert Worker.reload(worker) == :ok
      send(spare, :go)
      assert_receive {:DOWN, ^ref, :process, ^spare, _reason}, 5_000
      assert {:ok, @ok} = Worker.run(worker, %{}, 1_000)
    end

    test "a spare that fails to park, or dies parked, is forgotten" do
      park = in_turn([{:ok, %{}}, {:error, %{stage: :project, message: "no"}}, {:ok, %{}}])
      worker = start(script(%{{Boot, :park} => park}), spare: :always)
      trace(worker)
      assert {:ok, @info} = Worker.ready(worker)
      await_spare(worker, nil)
      assert %{spare: nil} = Worker.stats(worker)

      # The next recycle parks one again; once parked, its death is forgotten too.
      assert Worker.recycle(worker, "asked") == :ok
      _booted = vm_started()
      _failed = vm_started()
      _resumed = vm_started()
      spare = vm_started()
      assert_delivered(worker, {:parked, _holder, {:ok, ^spare}})
      Process.exit(spare, :kill)
      assert_delivered(worker, {:EXIT, _holder, :killed})
      assert %{spare: nil, recycles: [%{reason: "asked"}]} = Worker.stats(worker)
    end
  end

  defp run(fun) when is_function(fun, 0), do: fun.()
  defp run(value), do: value

  describe "a held worker" do
    test "boots nothing until rebooted, with the overrides over its boot options" do
      worker = start(script(), hold: true, boot: %{base: 1})
      assert Worker.ready(worker) == {:ok, nil}
      refute_received {:vm, _vm, {:start, _peer_opts}}

      assert Worker.reboot(worker, %{switch: 3}) == {:ok, @info}
      vm = vm_started()
      assert_receive {:vm, ^vm, {Boot, :park, [%{base: 1}]}}, 5_000
      assert_receive {:vm, ^vm, {Boot, :resume, [%{switch: 3}]}}, 5_000

      # A recycle boots again with the same overrides.
      assert Worker.recycle(worker, "asked") == :ok
      fresh = vm_started()
      assert_receive {:vm, ^fresh, {Boot, :resume, [%{switch: 3}]}}, 5_000
      assert %{boots: 2} = Worker.stats(worker)

      # Rebooting stops the old VM first.
      ref = Process.monitor(fresh)
      assert Worker.reboot(worker, %{switch: 4}) == {:ok, @info}
      assert_receive {:DOWN, ^ref, :process, ^fresh, _reason}, 5_000
      assert_receive {:vm, _next, {Boot, :resume, [%{switch: 4}]}}, 5_000
    end

    test "a failed reboot fails only that boot; retire stops the VM" do
      resume =
        in_turn([{:error, %{stage: :app, message: "mutant crashed the app"}}, {:ok, @info}])

      worker = start(script(%{{Boot, :resume} => resume}), hold: true)

      assert {:error, error} = Worker.reboot(worker, %{switch: 1})
      assert error.message == "worker 1 failed to boot (app): mutant crashed the app"
      assert Worker.ready(worker) == {:ok, nil}

      assert Worker.reboot(worker, %{switch: 2}) == {:ok, @info}
      _failed = vm_started()
      vm = vm_started()
      ref = Process.monitor(vm)

      assert Worker.retire(worker) == :ok
      assert_receive {:DOWN, ^ref, :process, ^vm, _reason}, 5_000
      assert %{info: nil} = Worker.stats(worker)
      assert Worker.ready(worker) == {:ok, nil}
    end

    test "a held worker that keeps a spare parks it while it waits" do
      worker = start(script(), hold: true, spare: :always)
      trace(worker)
      assert Worker.ready(worker) == {:ok, nil}
      spare = vm_started()
      await_spare(worker, :parked)

      assert Worker.reboot(worker, %{}) == {:ok, @info}
      assert_receive {:vm, ^spare, {Boot, :resume, [%{}]}}, 5_000
      assert %{spare_boots: 1} = Worker.stats(worker)
    end
  end

  describe "coverage" do
    test "cover-compiles the worker-side modules in the VM and exports after the boot and each job" do
      worker = started(script(), cover: "/cover", index: 3)
      vm = vm_started()

      assert_receive {:vm, ^vm, {:cover, :start, []}}, 5_000
      assert_receive {:vm, ^vm, {:cover, :compile_beam, [modules]}}, 5_000
      assert Boot in modules and Runner in modules and Juggernaut.Peer.Switch in modules
      assert length(modules) == 9
      assert_receive {:vm, ^vm, {:cover, :export, [~c"/cover/worker-3-1.coverdata"]}}, 5_000

      assert {:ok, @ok} = Worker.run(worker, %{}, 1_000)
      assert_receive {:vm, ^vm, {:cover, :export, [~c"/cover/worker-3-1.coverdata"]}}, 5_000
      assert Worker.reload(worker) == :ok
      assert_receive {:vm, ^vm, {:cover, :export, [~c"/cover/worker-3-1.coverdata"]}}, 5_000
    end

    test "boot-lane workers export to files of their own" do
      started(script(), cover: "/cover", index: :boot)
      assert_receive {:vm, _vm, {:cover, :export, [file]}}, 5_000
      assert to_string(file) =~ ~r{\A/cover/worker-boot-\d+-1\.coverdata\z}
    end

    test "without a directory nothing is compiled or exported" do
      worker = started(script())
      assert {:ok, @ok} = Worker.run(worker, %{}, 1_000)
      refute_received {:vm, _vm, {:cover, _fun, _args}}
    end
  end

  test "unknown options raise" do
    assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:vms\]/, fn ->
      Worker.start_link(index: 1, sandbox: @sandbox, vms: nil)
    end
  end
end
