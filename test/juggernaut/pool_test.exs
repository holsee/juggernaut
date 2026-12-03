defmodule Juggernaut.PoolTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Pool
  alias Juggernaut.Pool.Worker

  defp info(env, databases), do: %{env: env, databases: databases}

  describe "check_partitions/2" do
    test "every worker with its own environment and database passes" do
      infos = %{
        1 => info(%{"MIX_TEST_PARTITION" => "_jg1"}, ["app_test_jg1"]),
        2 => info(%{"MIX_TEST_PARTITION" => "_jg2"}, ["app_test_jg2"])
      }

      expected = %{1 => [{"MIX_TEST_PARTITION", "_jg1"}], 2 => [{"MIX_TEST_PARTITION", "_jg2"}]}
      assert Pool.check_partitions(infos, expected) == {:ok, infos}
    end

    test "a worker that did not see its environment is an infrastructure error" do
      infos = %{1 => info(%{"MIX_TEST_PARTITION" => nil}, [])}

      assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
               Pool.check_partitions(infos, %{1 => [{"MIX_TEST_PARTITION", "_jg1"}]})

      assert message == ~s(workers did not get their environment: [{1, "MIX_TEST_PARTITION"}])
    end

    test "two workers on one database is an infrastructure error naming them" do
      infos = %{
        1 => info(%{}, ["app_test", "other_jg1"]),
        2 => info(%{}, ["app_test", "other_jg2"])
      }

      assert {:error, %Juggernaut.Error{message: message} = error} =
               Pool.check_partitions(infos, %{})

      assert message =~ "workers share a database"
      assert message =~ ~s([{"app_test", [1, 2]}])
      assert {error.type, error.category, error.retry} == {:infrastructure, "pool", false}
      assert error.details == %{phase: "pool", partitions: ~s([{"app_test", [1, 2]}])}
    end
  end

  describe "start_link/1 options" do
    test "a size that is not a positive integer is a validation error naming it" do
      for size <- [0, -1, :auto] do
        error =
          assert_raise NimbleOptions.ValidationError, fn ->
            Pool.start_link(size: size, sandbox: "/nowhere")
          end

        assert error.key == :size
        assert error.message =~ "expected positive integer"
      end
    end

    test "size is required; templates and controller_env are type-checked" do
      assert_raise NimbleOptions.ValidationError, ~r/required :size option not found/, fn ->
        Pool.start_link(sandbox: "/nowhere")
      end

      assert %{key: :templates} =
               assert_raise(NimbleOptions.ValidationError, fn ->
                 Pool.start_link(size: 1, templates: [{"A", 1}])
               end)

      assert %{key: :controller_env} =
               assert_raise(NimbleOptions.ValidationError, fn ->
                 Pool.start_link(size: 1, controller_env: [{"A", "b"}])
               end)
    end
  end

  describe "options/2" do
    defp config(opts) do
      defaults = [
        workers: 8,
        worker_schedulers: 3,
        env: [{"MIX_TEST_PARTITION", "_x{worker}"}],
        connections: [budget: :none, per_worker: :auto]
      ]

      struct(Juggernaut.Config, Keyword.merge(defaults, opts))
    end

    test "sizes the pool within the connection budget and passes templates and schedulers" do
      assert Pool.options(config([]), 32) ==
               {:ok,
                [
                  size: 8,
                  templates: [{"MIX_TEST_PARTITION", "_x{worker}"}],
                  schedulers: 3,
                  spare: :never
                ]}

      assert {:ok, [size: 2] ++ _rest} =
               Pool.options(config(connections: [budget: 13, per_worker: 6]), 32)
    end

    test "spares give each worker a spare once it has recycled" do
      assert {:ok, opts} = Pool.options(config(spares: true), 32)
      assert opts[:spare] == :after_recycle
    end

    test "a budget below one worker is a config error" do
      assert {:error, %Juggernaut.Error{type: :config}} =
               Pool.options(config(connections: [budget: 5, per_worker: 6]), 32)
    end
  end

  describe "await/2 and Worker.ready/2 never exit the caller" do
    test "a boot that outlasts the timeout is an infrastructure error" do
      child = %{
        id: {Worker, 1},
        start: {Task, :start_link, [fn -> receive do: (:never -> :ok) end]}
      }

      pool =
        start_supervised!(%{
          id: :silent_pool,
          start: {Supervisor, :start_link, [[child], [strategy: :one_for_one]]},
          type: :supervisor
        })

      assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
               Pool.await(pool, 50)

      assert message == "a worker did not boot within 50 ms"
    end

    test "a worker that is not running is an infrastructure error" do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
               Worker.ready(pid, 50)

      assert message =~ "a worker is not running: "
      assert {:error, %Juggernaut.Error{type: :infrastructure}} = Worker.ready(:undefined)
    end
  end

  describe "Worker decisions" do
    test "canary_reason/1 lets only a clean, drift-free pass prove the worker" do
      ok = %{status: :ok, counts: %{failed: 0}, drift: []}
      assert Worker.canary_reason(ok) == nil

      assert Worker.canary_reason(%{ok | drift: ["a", "b"]}) == "the canary job drifted: a; b"

      assert Worker.canary_reason(%{ok | counts: %{failed: 1}}) ==
               "the canary job failed: %{status: :ok, counts: %{failed: 1}}"

      assert Worker.canary_reason(%{status: :timeout}) ==
               "the canary job failed: %{status: :timeout}"
    end

    test "canary_deadline/1 is the per-test timeout for each selected test" do
      assert Worker.canary_deadline(%{only_test_ids: MapSet.new([:a, :b]), timeout_ms: 500}) ==
               1_000

      assert Worker.canary_deadline(%{only_test_ids: MapSet.new([:a])}) == 60_000
      assert Worker.canary_deadline(%{}) == 60_000
    end

    test "recycle_reason/1 names why a result recycles its worker" do
      assert Worker.recycle_reason(%{status: :timeout}) == "the job passed its deadline"

      assert Worker.recycle_reason(%{status: :down, reason: "{:exit_status, 3}"}) ==
               "the peer died during the job: {:exit_status, 3}"

      assert Worker.recycle_reason(%{status: :ok, drift: ["a", "b"]}) == "drift: a; b"
      assert Worker.recycle_reason(%{status: :ok, drift: []}) == nil
      assert Worker.recycle_reason(%{status: :harness_error, drift: []}) == nil
    end

    test "lost/1 tells a deadline from a dead peer" do
      assert Worker.lost({:exit, {:timeout, {:gen_server, :call, []}}}) == %{status: :timeout}

      assert Worker.lost({:exit, {:exit_status, 3}}) == %{
               status: :down,
               reason: "{:exit_status, 3}",
               signal: nil
             }
    end

    test "lost/1 names the signal a peer died by (exit status 128 + N), as the port reports it" do
      # Measured in the dev image: kill -KILL, -SEGV, erlang:halt(abort), and kill -TERM
      # once the peer's SIGTERM is left to the OS (`:os.set_signal(:sigterm, :default)`).
      for {status, signal} <- [
            {137, "SIGKILL"},
            {143, "SIGTERM"},
            {139, "SIGSEGV"},
            {134, "SIGABRT"},
            {130, "SIGINT"},
            {129, "SIGHUP"},
            {136, "SIGFPE"},
            {135, "signal 7"},
            {159, "signal 31"},
            {191, "signal 63"}
          ] do
        assert %{status: :down, signal: ^signal} =
                 Worker.lost({:exit, {{:exit_status, status}, {:gen_server, :call, []}}})

        assert Worker.lost({:exit, {:exit_status, status}}).signal == signal
      end

      # An exit status of the VM's own (System.halt/1, an atom table abort), or none.
      for reason <- [
            {:exit_status, 1},
            {:exit_status, 0},
            {:exit_status, 128},
            {:exit_status, 192},
            :noconnection
          ],
          do: assert(Worker.lost({:exit, reason}).signal == nil)
    end

    test "lost/1 cuts a long reason at 20 items" do
      long = Enum.to_list(1..30)
      assert Worker.lost({:exit, long}).reason == inspect(long, limit: 20)
      assert Worker.lost({:exit, long}).reason =~ "20, ...]"
    end

    test "boot_error/3 is an infrastructure error with the stage and the output's end" do
      output = Enum.map_join(1..40, "\n", &"line #{&1}")

      error = Worker.boot_error(2, %{stage: :setup, message: "ecto.create failed"}, output)
      assert error.type == :infrastructure
      assert error.message == "worker 2 failed to boot (setup): ecto.create failed"
      assert error.details.stage == :setup
      assert error.details.worker == 2
      # The project failed to start: it fails again until fixed.
      assert {error.category, error.retry} == {"pool", false}
      assert String.starts_with?(error.details.output, "line 11\n")

      assert %{message: "worker 1 failed to boot (peer): the peer did not start: :enoent"} =
               Worker.boot_error(1, {:start, :enoent}, "")

      assert %{message: "worker 1 failed to boot (peer): the boot call failed: " <> _} =
               lost = Worker.boot_error(1, {:call, {:exit, :noconnection}}, "")

      assert lost.details.lost == :down
      # The peer did not answer, as on a loaded host: a retry can help.
      assert {lost.category, lost.retry} == {"pool", true}
      refute Map.has_key?(error.details, :lost)

      hung = Worker.boot_error(1, {:call, {:exit, {:timeout, {:peer, :call, []}}}}, "")
      assert hung.details.lost == :timeout

      # A project whose database ran out of connections may start next time.
      db =
        Worker.boot_error(
          3,
          %{stage: :app, message: "start failed"},
          "FATAL 53300 (too_many_connections)"
        )

      assert {db.category, db.retry} == {"database", true}
    end
  end

  describe "a pool on fake VMs (HOL-151)" do
    alias Juggernaut.FakeVm
    alias Juggernaut.Peer.Boot

    # Each fake VM boots seeing the environment it was started with, and uses the
    # databases `databases.(env)` names.
    defp vm(databases \\ fn _env -> [] end) do
      fn
        {:start, peer_opts} ->
          env = for {name, value} <- peer_opts.env, value, into: %{}, do: {"#{name}", "#{value}"}
          Process.put(:env, env)
          :ok

        {Boot, :park, [_opts]} ->
          {:ok, %{}}

        {Boot, :resume, [_overrides]} ->
          env = Process.get(:env)
          {:ok, %{env: env, databases: databases.(env)}}
      end
    end

    defp pool(opts) do
      opts = Keyword.merge([sandbox: "/nowhere/sandbox", vm: {FakeVm, vm()}], opts)

      start_supervised!(%{
        id: :pool,
        start: {Pool, :start_link, [opts]},
        type: :supervisor,
        restart: :temporary
      })
    end

    defp partition(info), do: info.env["MIX_TEST_PARTITION"]

    test "boots size workers, each with the templates rendered for it, and proves them" do
      pool =
        pool(
          size: 3,
          templates: [{"MIX_TEST_PARTITION", "${BASE}_w{worker}"}, {"FIXED", "f"}],
          controller_env: %{"BASE" => "_t"}
        )

      assert [{1, one}, {2, _two}, {3, _three}] = Pool.workers(pool)
      assert {:ok, infos} = Pool.await(pool)
      assert Map.keys(infos) == [1, 2, 3]
      assert Enum.map(1..3, &partition(infos[&1])) == ["_t_w1", "_t_w2", "_t_w3"]
      assert infos[2].env["FIXED"] == "f"
      assert Worker.stats(one).env == [{"MIX_TEST_PARTITION", "_t_w1"}, {"FIXED", "f"}]
    end

    test "the default template gives each worker its own partition of the controller's" do
      pool = pool(size: 2, controller_env: %{"MIX_TEST_PARTITION" => "_p"})
      assert {:ok, infos} = Pool.await(pool)
      assert {partition(infos[1]), partition(infos[2])} == {"_p_jg1", "_p_jg2"}
    end

    test "without a controller environment, the templates read this VM's" do
      partition = System.get_env("MIX_TEST_PARTITION", "")
      pool = pool(size: 1)
      assert {:ok, %{1 => info}} = Pool.await(pool)
      assert partition(info) == partition <> "_jg1"
    end

    test "workers sharing a database fail the pool's proof" do
      pool = pool(size: 2, vm: {FakeVm, vm(fn _env -> ["app_test"] end)})

      assert {:error, %Juggernaut.Error{message: message}} = Pool.await(pool)
      assert message =~ ~s(workers share a database)
      assert message =~ ~s([{"app_test", [1, 2]}])
    end

    test "a worker that fails to boot fails the pool with its error" do
      failing = fn
        {:start, peer_opts} ->
          if Enum.member?(peer_opts.env, {~c"MIX_TEST_PARTITION", ~c"_jg2"}),
            do: {:error, :no_exec},
            else: vm().({:start, peer_opts})

        call ->
          vm().(call)
      end

      pool = pool(size: 2, controller_env: %{}, vm: {FakeVm, failing})

      assert {:error, %Juggernaut.Error{message: message}} = Pool.await(pool)
      assert message == "worker 2 failed to boot (peer): the peer did not start: :no_exec"
    end

    test "a worker that crashes is restarted, up to size times a minute" do
      pool = pool(size: 2)
      ref = Process.monitor(pool)
      assert {:ok, _infos} = Pool.await(pool)

      for _restart <- 1..2 do
        [{1, worker} | _rest] = Pool.workers(pool)
        Process.exit(worker, :kill)
        assert_restarted(pool, worker)
      end

      [{1, worker} | _rest] = Pool.workers(pool)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pool, :shutdown}, 5_000
    end

    defp assert_restarted(pool, old) do
      case Pool.workers(pool) do
        [{1, ^old} | _rest] -> assert_restarted(pool, old)
        [{1, :restarting} | _rest] -> assert_restarted(pool, old)
        [{1, new} | _rest] when is_pid(new) -> :ok
      end
    end

    test "the options the pool does not take go to each worker" do
      Process.flag(:trap_exit, true)
      opts = [size: 1, sandbox: "/nowhere/sandbox", vm: {FakeVm, vm()}, sizes: 2]

      assert {:error,
              {:shutdown, {:failed_to_start_child, {Worker, 1}, {:EXIT, {error, _stack}}}}} =
               Pool.start_link(opts)

      assert %NimbleOptions.ValidationError{message: "unknown options [:sizes]" <> _} = error
    end
  end
end
