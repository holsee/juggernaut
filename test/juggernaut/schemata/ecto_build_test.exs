defmodule Juggernaut.Schemata.EctoBuildTest do
  @moduledoc """
  The schemata of an Ecto project (`test/fixtures/ecto_app`) built and compiled by Mix,
  with `from` raw and `where/3`, `select/3` and `order_by/3` mutated, as in notbot:
  a mutant that drops a query binding (`[i]` to `[]`) is a compile error and never
  blocks the build, the mutants inside a value pinned with `^(case ...)` are switched,
  and the fixture's suite passes in the sandbox with every mutant off. Shares the
  sandbox (and its compiled dependencies) with `Juggernaut.Pool.EctoFixtureTest`.
  """
  use ExUnit.Case, async: false

  alias Juggernaut.Pool
  alias Juggernaut.Pool.Worker
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Sandbox
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag :fixture
  @moduletag :db
  @moduletag timeout: 900_000

  @files ~w(lib/ecto_app/items.ex)
  @config [raw_calls: [{Ecto.Query, :from}]]
  @stocked {EctoApp.ItemsTest,
            :"test stocked lists items over the minimum, or every item for :any, by name"}

  setup_all do
    cover = PoolHelpers.cover_root!("ecto_build")
    on_exit(fn -> PoolHelpers.import_cover(cover) end)
    repo = Path.expand("../../..", __DIR__)
    root = Path.join(Mix.Project.build_path(), "fixture_ecto_build_root")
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
    source = root |> Path.join("lib/ecto_app/items.ex") |> File.read!()
    %{root: root, sandbox: sandbox, build: build, inputs: inputs, source: source, cover: cover}
  end

  # The 1-based line of the first line of `source` that contains `text`.
  defp line_of(source, text) do
    source
    |> String.split("\n")
    |> Enum.find_index(&String.contains?(&1, text))
    |> Kernel.+(1)
  end

  defp sandbox_test(sandbox) do
    partition = System.get_env("MIX_TEST_PARTITION", "") <> "_jgschemata"

    System.cmd("mix", ["test"],
      cd: sandbox,
      stderr_to_stdout: true,
      env: [
        {"MIX_ENV", "test"},
        {"MIX_DEPS_PATH", Sandbox.deps_dir(sandbox)},
        {"MIX_TEST_PARTITION", partition}
      ]
    )
  end

  # The switched mutant of `operator` from `original` to `replacement`.
  defp switch_of(build, operator, original, replacement) do
    [%{switch: switch}] =
      for %{operator: ^operator, original: ^original, replacement: ^replacement} = mutant <-
            build.mutants,
          do: mutant

    switch
  end

  test "a mutant that drops a query binding is a compile error, and only those are",
       %{build: build} do
    assert [_, _, _] = build.excluded

    for %{mutant: mutant, status: status, reason: reason} <- build.excluded do
      assert {mutant.operator, mutant.original, mutant.replacement} == {:list, "[i]", "[]"}
      assert status == :compile_error
      assert reason =~ ~r/^compile error: lib\/ecto_app\/items.ex:\d+: .*unbound variable `i`/
    end

    assert Enum.all?(build.mutants, &is_integer(&1.switch))
    assert List.last(build.compiles).status == :ok
    assert build.files == @files
  end

  test "the mutants inside a value pinned with ^(case ...) are switched",
       %{build: build, source: source} do
    first = line_of(source, "^(case min do")
    last = line_of(source, "n -> n + 1")

    pinned =
      for %{location: %{start: {line, _column}}} = mutant <- build.mutants,
          line > first and line <= last,
          do: {mutant.operator, mutant.original, mutant.replacement}

    assert Enum.sort(pinned) ==
             Enum.sort([
               {:atom, ":any", ":juggernaut"},
               {:integer, "0", "1"},
               {:integer, "0", "-1"},
               {:arithmetic, "n + 1", "n - 1"},
               {:integer, "1", "2"},
               {:integer, "1", "0"}
             ])
  end

  test "with every mutant off the fixture's suite passes in the sandbox",
       %{sandbox: sandbox} do
    assert {output, 0} = sandbox_test(sandbox)
    # Every test of the fixture: items (4), shared items (1) and the owner leak (1).
    assert output =~ "Result: 6 passed"
    assert File.read!(Path.join(sandbox, "lib/ecto_app/items.ex")) =~ "Juggernaut.Peer.Switch"
  end

  test "a pinned mutant turned on fails the test of its query, and only while on",
       %{build: build, sandbox: sandbox, cover: cover} do
    pool = start_supervised!({Pool, [size: 1, sandbox: sandbox] ++ PoolHelpers.cover_opts(cover)})
    {:ok, _infos} = Pool.await(pool)
    [{_index, worker}] = Pool.workers(pool)

    run = fn switch ->
      {:ok, result} =
        Worker.run(worker, %{only_test_ids: MapSet.new([@stocked]), switch: switch}, 30_000)

      assert result.status == :ok
      result.counts.failed
    end

    assert run.(0) == 0
    assert run.(switch_of(build, :arithmetic, "n + 1", "n - 1")) == 1
    assert run.(switch_of(build, :atom, ":any", ":juggernaut")) == 1
    assert run.(0) == 0
  end
end
