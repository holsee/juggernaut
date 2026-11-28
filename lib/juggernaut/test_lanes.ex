defmodule Juggernaut.TestLanes do
  @moduledoc """
  The test lanes of a project (`test_lanes` in `.juggernaut.exs`, design notes §10.6):
  which of its tests are integration tests, and the timeouts each lane is held to.

  A test is an integration test when it has one of `test_lanes.integration.tags` set
  (to anything but `false` or `nil`, as `@tag`, `@describetag` or `@moduletag` set it),
  or its file matches one of `test_lanes.integration.paths`; every other test is a unit
  test. The default is the tag `:integration` and the directory `test/integration/`.

  A mutant runs its unit tests first and its integration tests only when they all pass
  (`Juggernaut.Runner.Schedule.stages/3`): a mutant that only an integration test kills
  is still killed, and is reported apart (`test_lane: :integration` in its result), since
  no unit test would have caught it.

  Each lane has its own timeout (E3): the unit lane the top-level `timeout`, the
  integration lane `test_lanes.integration.timeout`, whose keys default to the top-level
  ones.
  """

  alias Juggernaut.Config
  alias Juggernaut.Plan.Glob

  @type lane :: :unit | :integration
  @type test_id :: {module(), atom()}
  @type test_info :: %{required(:file) => String.t(), optional(:tags) => [atom()]}

  @doc """
  The integration tests of `tests` (the boot inventory, `%{test_id => test_info}`, each
  with its `file` and the `tags` it has set), as a set.
  """
  @spec integration(%{test_id() => test_info()}, Config.t()) :: MapSet.t(test_id())
  def integration(tests, %Config{} = config) do
    spec = spec(config)
    for {id, info} <- tests, integration?(info, spec), into: MapSet.new(), do: id
  end

  @doc "Whether a test (`file` and set `tags`) is an integration test under `spec`."
  @spec integration?(test_info(), keyword()) :: boolean()
  def integration?(info, spec) do
    tags = Map.get(info, :tags, [])

    Enum.any?(Keyword.get(spec, :tags, []), &(&1 in tags)) or
      Enum.any?(Keyword.get(spec, :paths, []), &Glob.match?(&1, info.file))
  end

  @doc """
  The timeout config (`[multiplier:, min_ms:]`) of `lane`: the top-level `timeout`, with
  `test_lanes.integration.timeout` over it for the integration lane.
  """
  @spec timeout(Config.t(), lane()) :: [multiplier: number(), min_ms: pos_integer()]
  def timeout(%Config{timeout: timeout}, :unit), do: timeout

  def timeout(%Config{timeout: timeout} = config, :integration),
    do: Keyword.merge(timeout, Keyword.get(spec(config), :timeout, []))

  defp spec(%Config{test_lanes: lanes}), do: Keyword.get(lanes || [], :integration, [])
end
