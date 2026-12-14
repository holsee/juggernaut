defmodule Juggernaut.Examples.UmbrellaTest do
  @moduledoc """
  The example `umbrella` (`test/fixtures/examples/umbrella`): two plain apps, run from the
  umbrella root with `paths` naming their `lib/` and the root `mix.exs` naming their tests
  (`test_paths`). Umbrella projects are not supported, but such a run worked on 0.5.2, so it
  must go on working (HOL-594): of both apps, and of one.
  """
  use Juggernaut.IntegrationCase, async: false

  alias Juggernaut.Example

  @moduletag :e2e
  @moduletag :example
  @moduletag timeout: 600_000
  @moduletag capture_log: true

  @flags ~w(--full --workers 2 --seed 7 --no-cache)

  setup_all do
    both = Example.copy!("umbrella", as: "umbrella_both")
    one = Example.copy!("umbrella", as: "umbrella_one")
    mix = File.read!(Path.join(one, "mix.exs"))
    Example.write!(one, "mix.exs", String.replace(mix, ~s(, "apps/two/test"), ""))
    Example.write!(one, ".juggernaut.exs", ~s([paths: ["apps/one/lib"]]\n))
    Example.commit!(one, "one app")

    runs = %{both: run(:umbrella_both, both), one: run(:umbrella_one, one)}

    # Leaving a project marks Juggernaut's own as unprinted, so the first shell line of the
    # next module would be `==> juggernaut`, which is no JSON: print it here.
    Mix.shell().print_app()
    runs
  end

  # With the umbrella as the current Mix project, as under `mix juggernaut`: what
  # `Juggernaut.Config.load/2` asks Mix is asked of it.
  defp run(name, root) do
    ctx = Example.ctx(root)
    Mix.Project.in_project(name, root, fn _module -> Example.run(ctx, @flags) end)
  end

  defp assert_all_killed(run, files) do
    summary = run.document["summary"]
    assert {run.code, summary["verdict"]} == {0, "pass"}
    assert %{"mutants" => mutants, "killed" => mutants} = summary["counts"]
    assert mutants == 7 * length(files)
    assert summary["score"]["files"] |> Map.keys() |> Enum.sort() == files
  end

  test "both apps of an umbrella run from its root", %{both: run} do
    assert_all_killed(run, ["apps/one/lib/one.ex", "apps/two/lib/two.ex"])
  end

  test "one app of an umbrella runs from its root", %{one: run} do
    assert_all_killed(run, ["apps/one/lib/one.ex"])
  end
end
