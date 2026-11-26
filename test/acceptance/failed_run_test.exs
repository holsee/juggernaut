defmodule Juggernaut.Acceptance.FailedRunTest do
  @moduledoc """
  A run that ends in an infrastructure error (exit 3) is still recorded: `plain_lib` with
  a test that fails in every worker (`JG_POOL_MODE=fail`), so the coverage probe stops
  the run. Its history line and run file carry the error and the phases it got through,
  so `profile` and `report` can show where its time went.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.History

  @moduletag timeout: 600_000
  @moduletag capture_log: true

  setup_all do
    root = FixtureProject.copy!("plain_lib", "acceptance_failed_run")
    extras = Path.expand("../fixtures/pool_extras/test/plain_lib", __DIR__)
    File.cp!(Path.join(extras, "pool_mode_test.exs"), Path.join(root, "test/plain_lib/pool_mode_test.exs"))

    File.write!(Path.join(root, ".juggernaut.exs"), """
    [
      core: ["lib/plain_lib/core.ex"],
      env: [
        {"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"},
        {"JG_POOL_MODE", "fail"}
      ]
    ]
    """)

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    ctx = Acceptance.ctx(root)
    run = Acceptance.run(Mix.Tasks.Juggernaut, ~w(--full --workers 1 --no-server --no-cache), ctx)
    profile = Acceptance.run(Mix.Tasks.Juggernaut.Profile, ~w(--format json), ctx)
    %{root: root, run: run, profile: profile}
  end

  test "the run exits 3 and its history line says why and how far it got", context do
    assert {3, _out, err} = context.run
    assert Enum.any?(err, &(&1 =~ "the coverage probe failed"))

    assert [record] = History.read(Store.root(context.root)).records
    assert record["verdict"] == "error"
    assert record["exit_code"] == 3
    assert record["error"] =~ "the coverage probe failed"

    names = Enum.map(record["phases"], & &1["name"])
    assert Enum.take(names, 6) == ["prepare", "plan", "mutate", "compile", "pool_boot", "probe"]
  end

  test "profile reads the failed run's phases", context do
    assert {0, [json], _err} = context.profile
    profile = Jason.decode!(json)
    assert profile["run_id"] =~ ~r/\A\d{8}T\d{6}Z-[0-9a-f]{4}\z/
    assert Enum.any?(profile["phases"], &(&1["name"] == "probe"))
  end
end
