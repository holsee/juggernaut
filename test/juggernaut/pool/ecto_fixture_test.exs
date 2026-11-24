defmodule Juggernaut.Pool.EctoFixtureTest do
  @moduledoc """
  The warm pool on an Ecto project (`test/fixtures/ecto_app`) against the dev Postgres
  (`DB_HOST`, nbdev-db under `bin/dev`): each worker creates and migrates its own
  database once at boot, runs many jobs through the SQL sandbox, and a leftover sandbox
  owner or an unreachable database is caught. Its dependencies are fetched once (from the
  Hex cache, offline) into a directory under this project's `_build`.
  """
  use ExUnit.Case, async: false

  alias Juggernaut.Pool
  alias Juggernaut.Pool.Baseline
  alias Juggernaut.Pool.Worker
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag :fixture
  @moduletag :db
  @moduletag timeout: 900_000

  @files ~w(lib/ecto_app/items.ex)
  @config [raw_calls: [{Ecto.Query, :from}]]
  @items [
    {EctoApp.ItemsTest, :"test total sums the stock"},
    {EctoApp.ItemsTest, :"test low lists items under the limit, by name"},
    {EctoApp.ItemsTest, :"test restock? below five"}
  ]
  @shared {EctoApp.SharedItemsTest, :"test a process the test starts sees the test's rows"}
  @owner_leak {EctoApp.OwnerLeakTest, :"test leaves a sandbox owner alive"}

  setup_all do
    cover = PoolHelpers.cover_root!("ecto_app")
    on_exit(fn -> PoolHelpers.import_cover(cover) end)
    repo = Path.expand("../../..", __DIR__)
    root = Path.join(Mix.Project.build_path(), "fixture_ecto_root")
    deps = Path.join(Mix.Project.build_path(), "fixture_deps/ecto_app")
    File.rm_rf!(root)
    File.cp_r!(Path.expand("../../fixtures/ecto_app", __DIR__), root)
    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))

    {output, status} =
      System.cmd("mix", ["deps.get"],
        cd: root,
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "test"}, {"HEX_OFFLINE", "1"}, {"MIX_DEPS_PATH", deps}]
      )

    if status != 0, do: flunk("deps.get failed in the ecto_app fixture:\n#{output}")

    sandbox = Path.join(Mix.Project.build_path(), "fixture_sandbox/ecto_app")
    inputs = SchemataHelpers.inputs(root, @files, @config)
    {:ok, build} = Schemata.build(root, inputs, sandbox: sandbox, deps_path: deps)
    switches = for %{switch: switch} <- build.mutants, do: switch
    %{sandbox: sandbox, switches: switches, cover: cover}
  end

  defp pool(context, opts \\ []) do
    opts =
      Keyword.merge(
        [size: 2, sandbox: context.sandbox] ++ PoolHelpers.cover_opts(context.cover),
        opts
      )

    pool = start_supervised!({Pool, opts}, id: make_ref())
    {pool, Pool.await(pool)}
  end

  defp job(ids, opts \\ []), do: Map.merge(%{only_test_ids: MapSet.new(ids)}, Map.new(opts))

  defp run!(worker, job) do
    {:ok, result} = Worker.run(worker, job, 30_000)
    result
  end

  test "each worker creates and migrates its own database once, and 100 alternating jobs " <>
         "leave no sandbox owner behind",
       context do
    partition = System.get_env("MIX_TEST_PARTITION", "")
    {pool, {:ok, infos}} = pool(context)

    for index <- [1, 2] do
      assert infos[index].databases == ["jg_fixture_ecto_test#{partition}_jg#{index}"]
      assert infos[index].clocks.setup > 0
    end

    workers = Pool.workers(pool)
    assert {:ok, %{shards: shards}} = Baseline.run(workers, [@shared | @items])
    assert Enum.all?(shards, &(&1.counts.failed == 0 and &1.drift == []))

    [{_, first} | _] = workers

    killer =
      Enum.find(context.switches, fn switch ->
        run!(first, job(@items, switch: switch)).counts.failed > 0
      end)

    assert is_integer(killer)

    results =
      workers
      |> Task.async_stream(
        fn {_index, worker} ->
          for n <- 1..100 do
            switch = if rem(n, 2) == 1, do: killer, else: 0
            {switch, run!(worker, job([@shared | @items], switch: switch, seed: n))}
          end
        end,
        timeout: :infinity
      )
      |> Enum.flat_map(fn {:ok, runs} -> runs end)

    for {switch, result} <- results do
      assert result.status == :ok
      assert result.drift == []
      # Ecto's pool queue (a protected table of DBConnection in the app's tree) changes
      # with every checkout: it is no memo, so it never makes a job cold.
      assert result.residue == []
      assert result.counts.failed > 0 == (switch != 0)
    end

    # Booted once: no worker was recycled, so setup (create and migrate) ran once each.
    for {_index, worker} <- workers, do: assert(Worker.stats(worker).recycles == [])
  end

  test "a sandbox owner left alive recycles the worker", context do
    {pool, {:ok, _infos}} = pool(context, size: 1)
    [{_, worker}] = Pool.workers(pool)

    leaked = run!(worker, job([@owner_leak]))
    assert leaked.counts.failed == 0
    assert Enum.any?(leaked.drift, &(&1 =~ "Ecto sandbox owners grew: 0 after boot, 1 now"))
    assert [%{reason: "drift: " <> _}] = Worker.stats(worker).recycles
    assert run!(worker, job(@items)).counts.failed == 0
  end

  test "a database that cannot be reached fails the boot after the retries", context do
    {_pool, result} =
      pool(context,
        size: 1,
        templates: [{"MIX_TEST_PARTITION", "_unreachable"}, {"DB_PORT", "1"}],
        boot: %{retries: 4, backoff_ms: 1}
      )

    assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} = result
    assert message =~ "worker 1 failed to boot (setup)"
    # retries: 4 is the first attempt and 4 more.
    assert message =~ "ecto.create --quiet failed after 5 attempts"
  end
end
