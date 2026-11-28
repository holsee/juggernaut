defmodule Mix.Tasks.JuggernautLastingServersRunTest do
  @moduledoc """
  `lasting_servers` end to end, on a copy of `test/fixtures/memo_app` with
  `MemoApp.Cache` listed: the run `Mix.Tasks.JuggernautMemoRunTest` makes, with one
  worker, but the server's state is no longer residue. No probe job recycles its worker
  for it, which is what the setting is for.

  `MemoApp.Cache` is a memo, which the setting's documentation says never to list: this
  run also pins why. Nothing sends a `scale/1` survivor to a fresh worker any more, so a
  mutant that the memo spares survives.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @math "lib/memo_app/math.ex"

  setup_all do
    root = FixtureProject.copy!("memo_app", "run_lasting_servers")

    File.write!(
      Path.join(root, ".juggernaut.exs"),
      ~s([core: ["#{@math}"], lasting_servers: [MemoApp.Cache]])
    )

    cover = PoolHelpers.cover_root!("run_lasting_servers")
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

    argv = ~w(--files #{@math} --workers 1 --no-cache --format agent --seed 7)
    code = CLI.run(Mix.Tasks.Juggernaut, argv, ctx)
    [json] = drain(:info)
    _errors = drain(:error)
    {:ok, recorded} = Runs.load(Store.root(root), {:latest, 0})

    %{code: code, summary: Jason.decode!(json)["summary"], recorded: recorded}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  test "a listed server's state recycles no worker", context do
    assert context.summary["counts"]["harness_error"] == 0
    refute Enum.any?(context.recorded.recycles, &(&1.reason =~ "MemoApp.Cache"))
  end

  test "a listed memo can spare a mutant, so the gate fails", context do
    survivors =
      for mutant <- context.recorded.mutants,
          mutant.file == @math,
          context.recorded.results[mutant.id].status == :survived,
          do: elem(mutant.function, 0)

    assert survivors != []
    assert Enum.all?(survivors, &(&1 == :scale))
    assert context.code == 1
  end
end
