defmodule Juggernaut.Peer.BootAfterSuiteTest do
  # Changes ExUnit's configuration, which every test in this VM shares.
  use Juggernaut.UnitCase, async: false

  @moduletag :harness

  alias Juggernaut.Peer.Boot

  setup do
    saved = Application.fetch_env!(:ex_unit, :after_suite)
    on_exit(fn -> Application.put_env(:ex_unit, :after_suite, saved) end)
  end

  test "drop_after_suite/0 removes the callbacks a helper registered, so no job runs them" do
    ExUnit.after_suite(fn _stats -> raise "an end-of-suite callback ran in a job" end)
    assert [_callback | _] = Application.fetch_env!(:ex_unit, :after_suite)

    assert Boot.drop_after_suite() == :ok
    assert Application.fetch_env!(:ex_unit, :after_suite) == []
  end
end
