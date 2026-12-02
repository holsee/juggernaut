defmodule Juggernaut.Runner.KillKindsFixtureTest do
  @moduledoc """
  Kill kinds on real workers: `test/fixtures/kill_kinds`, whose tests each fail in their
  own way (an assertion, an exception, a throw, a test timeout, a linked process's exit,
  `System.halt/1`, an abort, a SIGKILL or a SIGTERM) once `KillKinds.value/0` is
  mutated. Each test is one job of the runner, with control on, so every kill is also
  re-run with the mutant off.
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.FixtureProject
  alias Juggernaut.Pool
  alias Juggernaut.Pool.Worker
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Runner
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    repo = Path.expand("../../..", __DIR__)
    root = FixtureProject.path("fixture_kill_kinds_root")
    File.rm_rf!(root)
    File.mkdir_p!(root)
    SchemataHelpers.copy_fixture("kill_kinds", root)
    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))
    File.cp!(Path.join(repo, "mix.lock"), Path.join(root, "mix.lock"))

    cover = PoolHelpers.cover_root!("kill_kinds")
    on_exit(fn -> PoolHelpers.import_cover(cover) end)

    sandbox = FixtureProject.path("fixture_sandbox/kill_kinds")
    inputs = SchemataHelpers.inputs(root, ["lib/kill_kinds.ex"])

    {:ok, build} =
      Schemata.build(root, inputs, sandbox: sandbox, deps_path: Mix.Project.deps_path())

    [zero] = for %{replacement: "0"} = mutant <- build.mutants, do: mutant
    pool = start_supervised!({Pool, [size: 1, sandbox: sandbox] ++ PoolHelpers.cover_opts(cover)})
    {:ok, %{1 => info}} = Pool.await(pool)

    %{mutant: zero, workers: Pool.workers(pool), info: info}
  end

  defp job(context, name, opts \\ []) do
    Map.merge(
      %{
        mutant: %{context.mutant | id: name},
        selection: :tests,
        reason: nil,
        tests: [{KillKindsTest, :"test #{name}"}],
        strike: nil,
        cost_ms: 1,
        timeout_ms: 500,
        deadline_ms: 10_000
      },
      Map.new(opts)
    )
  end

  test "each way a test fails gives its kill kind, and every control passes", context do
    names = ["assertion", "exception", "throw", "timeout", "linked exit", "halt", "abort"]
    jobs = Enum.map(names, &job(context, &1))
    # A job whose deadline passes before the test's own timeout: the worker is stopped.
    deadline = job(context, "timeout", mutant: %{context.mutant | id: "deadline"})
    deadline = %{deadline | timeout_ms: 60_000, deadline_ms: 300}

    %{results: results, stopped: nil} =
      Runner.run(jobs ++ [deadline], context.workers,
        inventory: context.info.tests,
        control?: true
      )

    kinds = Map.new(results, fn {id, result} -> {id, {result.status, result.kill_kind}} end)

    assert kinds == %{
             "assertion" => {:killed, :assertion},
             "exception" => {:killed, :exception},
             "throw" => {:killed, :exception},
             "timeout" => {:killed, :timeout},
             "linked exit" => {:killed, :crash},
             "halt" => {:killed, :crash},
             "abort" => {:killed, :crash},
             "deadline" => {:killed, :timeout}
           }

    assert Enum.all?(results, fn {_id, result} -> result.control == :passed end)
    assert results["assertion"].killed_by.id == "test/kill_kinds_test.exs:5"
    assert results["halt"].reason =~ "the worker died"
    assert results["halt"].signals == []

    # A VM that aborts itself does so again on a fresh worker: a crash kill naming SIGABRT.
    assert results["abort"].signals == ["SIGABRT", "SIGABRT"]
    assert results["abort"].reason =~ "SIGABRT twice"
    assert results["deadline"].reason =~ "passed its deadline"

    [{_index, pid}] = context.workers
    reasons = Enum.map(Worker.stats(pid).recycles, & &1.reason)
    assert Enum.any?(reasons, &(&1 =~ "the peer died during the job"))
    assert Enum.any?(reasons, &(&1 == "the job passed its deadline"))
  end

  # F6 (HOL-175): a worker killed by a signal from outside the tests (here the test kills
  # its own VM, as the OOM killer, CI or pkill would) is tried once more on a fresh
  # worker; killed again, the mutant is unproven, not a kill. SIGTERM reads as a signal
  # only because the worker leaves it to the OS (`Juggernaut.Peer.Boot`): the VM's own
  # handler would stop it cleanly with status 0, as `System.halt(0)` does.
  test "a worker killed by SIGKILL or SIGTERM twice leaves its mutant unproven", context do
    jobs = Enum.map(["sigkill", "sigterm"], &job(context, &1))

    %{results: results, stopped: nil} =
      Runner.run(jobs, context.workers, inventory: context.info.tests, control?: true)

    for {name, signal} <- [{"sigkill", "SIGKILL"}, {"sigterm", "SIGTERM"}] do
      assert %{status: :unproven, kill_kind: nil, control: nil} = results[name]
      assert results[name].signals == [signal, signal]
      assert results[name].reason =~ "the worker died by #{signal} twice"
    end

    # The worker recycled itself after each death and still takes jobs.
    %{results: %{"assertion" => after_deaths}} =
      Runner.run([job(context, "assertion")], context.workers,
        inventory: context.info.tests,
        control?: true
      )

    assert %{status: :killed, kill_kind: :assertion, control: :passed} = after_deaths
  end
end
