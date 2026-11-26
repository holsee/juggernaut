defmodule Juggernaut.IntegrationCase do
  @moduledoc """
  The template of an integration test module: `use Juggernaut.IntegrationCase, async:
  false` (the options go to `ExUnit.Case`), and `@moduletag :e2e` as well for a module
  that runs `mix juggernaut` or its server end to end.

  An integration test builds or runs a fixture project, a pool of peers or a sandbox
  compile. The template tags its module `:fixture`, so `mix test.unit` and the precommit
  leave it out and `mix test.integration` and `mix test.all` run it. The module is
  checked against the tag registry when it compiles (`Juggernaut.TestTags`). Tag a test
  `:tmp` for a fresh directory as `tmp_dir` (`Juggernaut.TestPaths.tmp_context/1`).
  """

  use ExUnit.CaseTemplate

  alias Juggernaut.TestCategory
  alias Juggernaut.TestPaths
  alias Juggernaut.TestTags

  using do
    quote do
      @moduletag :fixture
      @after_compile Juggernaut.IntegrationCase
    end
  end

  @doc false
  def __after_compile__(env, _bytecode), do: TestTags.check_module!(env.module, :integration)

  setup_all do
    TestCategory.enter(:integration)
  end

  setup context do
    TestCategory.enter(:integration)
    TestPaths.tmp_context(context)
  end
end
