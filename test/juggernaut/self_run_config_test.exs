defmodule Juggernaut.SelfRunConfigTest do
  @moduledoc """
  Juggernaut's own `.juggernaut.exs`, the configuration of its self-run (design notes §16).
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.Peer.Boot
  alias Juggernaut.Plan
  alias Juggernaut.Plan.Glob

  # The modules a worker runs inside its peer: `Juggernaut.Peer.Boot` and the modules it
  # loads from Juggernaut's own beams before the project (`Boot.peer_modules/0`).
  defp peer_files do
    for module <- [Boot | Boot.peer_modules()] do
      "lib/" <> Macro.underscore(module) <> ".ex"
    end
  end

  setup do
    {:ok, config} = Config.load(File.cwd!(), %{})
    %{config: config}
  end

  test "the self-run plans no mutant of the code that runs inside workers", %{config: config} do
    for scope <- [%{kind: :full, ref: nil, files: [], core: true}] do
      {:ok, plan} = Plan.resolve(config, scope)
      paths = Enum.map(plan.files, & &1.path)
      assert paths != []
      assert Enum.filter(paths, &String.starts_with?(&1, "lib/juggernaut/peer/")) == []
    end
  end

  test "every worker-side module's file is excluded, and exists", %{config: config} do
    for file <- peer_files() do
      assert File.regular?(file), file
      assert Enum.any?(config.exclude, &Glob.match?(&1, file)), file
    end
  end

  test "nothing outside the worker-side code is excluded", %{config: config} do
    all = Path.wildcard("lib/**/*.ex")
    excluded = Enum.filter(all, fn file -> Enum.any?(config.exclude, &Glob.match?(&1, file)) end)

    assert Enum.all?(excluded, &String.starts_with?(&1, "lib/juggernaut/peer/")),
           inspect(excluded)
  end
end
