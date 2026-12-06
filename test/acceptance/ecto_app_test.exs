defmodule Juggernaut.Acceptance.EctoAppTest do
  @moduledoc """
  Acceptance on `test/fixtures/ecto_app` (Ecto SQL and Postgrex on the dev database,
  nbdev-db under `bin/dev`; each worker its own database): a gate run of the query module,
  with `Ecto.Query.from` routed raw, its known kills, survivors and exit code, then the
  analysis tasks, the dashboard and a second run. Its dependencies are fetched once, from
  the Hex cache and offline, into a directory under this project's `_build`.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject

  @moduletag :db
  @moduletag timeout: 900_000
  @moduletag capture_log: true

  # Pinned from a recorded run (ids are stable: DESIGN.md §6): mutant id to its status
  # and kill kind.
  @known %{
    "Items.create/2:return_value:640b193" => {:killed, :assertion},
    "Items.create/2:relational:178a733" => {:survived, nil},
    "Items.stocked/1:arithmetic:8de8266" => {:killed, :assertion},
    "Items.stocked/1:atom:7afcd4d" => {:killed, :exception},
    "Items.stocked/1:integer:c20bb29" => {:survived, nil},
    "Items.low/1:return_value:3bcf1e3" => {:killed, :assertion},
    "Items.total/0:return_value:3706b69" => {:killed, :assertion}
  }

  setup_all do
    root = FixtureProject.copy!("ecto_app", "acceptance_ecto_app")
    deps = FixtureProject.path("fixture_deps/ecto_app")

    {output, status} =
      System.cmd("mix", ["deps.get"],
        cd: root,
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "test"}, {"HEX_OFFLINE", "1"}, {"MIX_DEPS_PATH", deps}]
      )

    if status != 0, do: flunk("deps.get failed in the ecto_app fixture:\n#{output}")
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    ctx = Acceptance.ctx(root, deps_path: deps)
    Acceptance.scenario(ctx, ~w(--files lib/ecto_app/items.ex --workers 2 --seed 7 --no-cache))
  end

  test "the run scores the queries on the database, raw calls left alone", outcome do
    summary = outcome.document["summary"]
    # The known survivors leave the file at 81.2, over the changed threshold of 80.
    assert {0, _out, _err} = outcome.run
    assert summary["exit_code"] == 0 and summary["verdict"] == "pass"
    assert summary["score"]["files"] == %{"lib/ecto_app/items.ex" => 81.2}
    assert summary["counts"]["harness_error"] == 0
    assert summary["counts"]["killed"] > 0
  end

  test "known mutants keep their status", outcome do
    Acceptance.assert_known(outcome, @known)
  end

  test "the query grammar offers no mutant, so none is a compile error (HOL-181)", outcome do
    # The binding list `[i]` of `where/3` was a list mutant (Items.stocked/1:list:0e4e001)
    # that never compiled.
    refute Map.has_key?(outcome.recorded, "Items.stocked/1:list:0e4e001")

    refute Enum.any?(
             Map.values(outcome.recorded),
             &match?({status, _} when status in [:compile_error, :unproven], &1)
           )
  end

  test "records, analysis tasks, the dashboard and the comparison", outcome do
    Acceptance.assert_common(outcome)
  end
end
