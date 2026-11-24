defmodule Juggernaut.EngineTest do
  @moduledoc """
  The engine's pure steps: the previous killers read back from the recorded run. The
  whole pipeline runs end to end in `Mix.Tasks.JuggernautRunTest`.
  """
  use ExUnit.Case, async: true

  alias Juggernaut.Engine
  alias Juggernaut.Fixtures
  alias Juggernaut.Mutant
  alias Juggernaut.Runner.Schedule
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

  @moduletag :tmp_dir

  describe "killers/1" do
    test "no recorded run has no killers", %{tmp_dir: dir} do
      assert Engine.killers(dir) == %{}
      {:ok, :created} = Layout.ensure(dir)
      assert Engine.killers(dir) == %{}
    end

    test "each killed mutant's key maps to its killing test, read back from the store", %{
      tmp_dir: dir
    } do
      {:ok, :created} = Layout.ensure(dir)
      run = Fixtures.run()
      :ok = Runs.write(dir, run)

      keys = Map.new(run.mutants, &{&1.id, &1.key})
      killer = {Demo.GrantTest, :"test case at line 12"}

      assert Engine.killers(dir) == %{
               keys["Grant.check/2:relational:4be1c09"] => killer,
               keys["Grant.check/2:boolean:91aa0e2"] => killer
             }
    end

    test "the recorded killer becomes the strike of the mutant's next job", %{tmp_dir: dir} do
      {:ok, :created} = Layout.ensure(dir)
      run = Fixtures.run()
      :ok = Runs.write(dir, run)

      [%Mutant{} = mutant | _] = run.mutants
      killer = {Demo.GrantTest, :"test case at line 12"}
      other = {Demo.ClientTest, :"test case at line 88"}

      opts = [
        selections: %{},
        tests: [other, killer],
        durations: %{other => 10, killer => 5_000},
        killers: Engine.killers(dir),
        timeout: [multiplier: 2, min_ms: 1_000]
      ]

      job = Schedule.job(mutant, %{selection: :file, tests: [other, killer]}, opts)
      assert job.tests == [killer, other] and job.strike == [killer]

      unknown = %Mutant{mutant | key: "never-killed"}
      job = Schedule.job(unknown, %{selection: :file, tests: [other, killer]}, opts)
      assert job.tests == [other, killer] and job.strike == nil
    end
  end
end
