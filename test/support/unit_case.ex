defmodule Juggernaut.UnitCase do
  @moduledoc """
  The template of a unit test module: `use Juggernaut.UnitCase, async: true` (the
  options go to `ExUnit.Case`).

  A unit test runs in the test VM only: no fixture project, no pool of peers, no `mix`
  in another OS process, no database. (The `:child_vm` tests are the exception: what they
  test is how a whole VM ends, so each starts a small one.) It runs
  in every lane (`mix test.unit`, the precommit). The module is checked against the tag registry when it compiles
  (`Juggernaut.TestTags`), and the integration helpers refuse it at run time
  (`Juggernaut.TestCategory`). Tag a test `:tmp` for a fresh directory as `tmp_dir`
  (`Juggernaut.TestPaths.tmp_context/1`).
  """

  use ExUnit.CaseTemplate

  alias Juggernaut.TestCategory
  alias Juggernaut.TestPaths
  alias Juggernaut.TestTags

  using do
    quote do
      @after_compile Juggernaut.UnitCase
    end
  end

  @doc false
  def __after_compile__(env, _bytecode), do: TestTags.check_module!(env.module, :unit)

  setup_all do
    TestCategory.enter(:unit)
  end

  setup context do
    TestCategory.enter(:unit)
    TestPaths.tmp_context(context)
  end
end
