defmodule Mix.Tasks.JuggernautConfigRunTest do
  @moduledoc """
  `mix juggernaut` on a copy of `test/fixtures/config_app`, whose only module reads the
  application config while it compiles. The sandbox build must load the project config
  as the `mix` command line does, since a worker's boot does not compile again: a build
  without the config gives the workers the default and fails the coverage probe (exit
  3), as notcomputer's `~p` routes did with Phoenix's `sort_verified_routes_query_params`.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs

  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    root = FixtureProject.copy!("config_app", "run_config_app")

    cover = PoolHelpers.cover_root!("run_config_app")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn _line -> :ok end
    }

    argv = ~w(--files lib/config_app.ex --workers 2 --format agent --seed 3 --no-cache)
    code = CLI.run(Mix.Tasks.Juggernaut, argv, ctx)
    {:ok, run} = Runs.load(Store.root(root), {:latest, 0})
    %{code: code, run: run, output: shell_output([])}
  end

  # What the run wrote to the Mix shell, for a failure message.
  defp shell_output(acc) do
    receive do
      {:mix_shell, _kind, [line]} -> shell_output([acc, line, ?\n])
    after
      0 -> IO.iodata_to_binary(acc)
    end
  end

  test "the build compiles with the project config, so the probe and the mutants run",
       %{code: code, run: run, output: output} do
    assert code == 0, output
    assert run.summary.counts.harness_error == 0
    assert run.summary.counts.killed > 0
  end
end
