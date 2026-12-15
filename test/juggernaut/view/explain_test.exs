defmodule Juggernaut.View.ExplainTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.View
  alias Juggernaut.View.Explain

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  defp mutant(run, id) do
    {:ok, mutant} = View.find_mutant(run, id)
    mutant
  end

  defp human(run, id, opts \\ @opts),
    do: :human |> Explain.render(run, mutant(run, id), opts) |> IO.iodata_to_binary()

  defp agent(run, id) do
    run
    |> then(&Explain.render(:agent, &1, mutant(&1, id), @opts))
    |> IO.iodata_to_binary()
    |> Jason.decode!(objects: :ordered_objects)
  end

  describe "human" do
    test "a killed mutant names its killing test with file:line and its kill kind" do
      output = human(Fixtures.run(), "4be1c09")

      assert output =~
               "Grant.check/2:relational:4be1c09  KILLED (assertion)  core  (run 20261123T150102Z-7f3a)"

      assert output =~ "where      lib/demo/grant.ex:41:5 in Demo.Grant.check/2\n"
      assert output =~ "operator   relational:>= (operator, runtime)\n"
      assert output =~ "killed by  test/demo/grant_test.exs:12  test case at line 12\n"
      assert output =~ "lane       integration only: every unit test passed with the mutant on\n"
      assert output =~ "duration   31 ms (measured)\n"
      assert human(Fixtures.run(), "91aa0e2") =~ "lane       unit\n"
      assert output =~ "selection  tests: the tests that ran the mutated code"
      assert output =~ "control    passed (killing tests rerun without the mutant)"
      refute output =~ "\e["
    end

    test "a survivor shows the source excerpt, tests that passed and the nearest miss" do
      output = human(Fixtures.run(), "0a91c3e")
      assert output =~ "SURVIVED"
      assert output =~ "source     lib/demo/client.ex:104 (as the file reads now)\n"
      assert output =~ "     104 |   defp backoff(attempt) do\n"
      assert output =~ "  >  106 |     10\n"
      assert output =~ "    -10\n    +9\n"

      assert output =~
               "tests ran  1, 1 passed\n    test/demo/client_test.exs:88  test case at line 88  14 ms\n"

      assert output =~
               "nearest    test/demo/client_test.exs:88 ran the mutated code 3 times and passed"

      assert output =~ "verify     mix juggernaut.check 0a91c3e\n"
    end

    test "a reused result, an ignore comment, a triage claim and a missing source" do
      run = Fixtures.run()
      claim = %{"id" => "Client.log/1:string:e3f40b2", "core" => true, "acked" => false}
      run = %{run | summary: %{run.summary | triage_claims: [claim]}}

      reused = human(run, "91aa0e2")
      assert reused =~ "KILLED (timeout)"
      assert reused =~ "reused     result cached from run 20261122T090000Z-0001"
      assert reused =~ "3.0 s (recorded by the run it was reused from)"
      # B8b: a file selection also runs the tests of other files that ran the code.
      assert reused =~ "selection  file: every test of the test file"
      refute reused =~ "the whole test file"

      ignored = human(run, "e3f40b2", [])
      assert ignored =~ "IGNORED"
      assert ignored =~ "ignore     mutare:ignore[string] (line, line 130): log text"
      assert ignored =~ "reason     log text"
      assert ignored =~ "triage     equivalent claim on core, not acknowledged"
      assert ignored =~ "source     lib/demo/client.ex could not be read"
      assert ignored =~ "tests ran  none"

      assert human(run, "5c2d7e1") =~ "NO COVERAGE"
      assert human(%{run | results: %{}}, "5c2d7e1") =~ "PENDING"
    end

    test "HOL-610: a verified cached kill says so; a verification's harness error explains" do
      run = Fixtures.run()

      [{id, result} | _] =
        for {id, %{reused_from: r} = res} <- run.results, r != nil, do: {id, res}

      error = %{result | status: :harness_error, selection: :verify, reason: "worker died"}

      verified = %{run | results: Map.put(run.results, id, %{result | verified: true})}
      assert human(verified, id) =~ "killed again in this run's build"

      broken = %{run | results: Map.put(run.results, id, error)}
      text = human(broken, id)
      assert text =~ "selection  verify: a cached kill run again on its killing test"
      assert Jason.encode!(agent(broken, id)) =~ ~s("selection":"verify")
    end

    test "colours only with ansi" do
      assert human(Fixtures.run(), "4be1c09", Keyword.put(@opts, :ansi, true)) =~ "\e["
    end
  end

  describe "agent" do
    test "the survivor object followed by the explanation keys, in order" do
      doc = agent(Fixtures.run(), "4be1c09")
      assert Enum.map(doc.values, &elem(&1, 0)) == ~w(format kind run_id mutant)
      assert doc["kind"] == "explain"
      mutant = doc["mutant"]

      assert Enum.map(mutant.values, &elem(&1, 0)) ==
               ~w(id status core file line column function operator variant diff excerpt
                  selection selection_reason tests_ran nearest_miss suggested_test_file verify key kill_kind
                  test_lane killed_by duration_ms reused_from control reason origin
                  control_failure ignore triage)

      assert mutant["status"] == "killed"
      assert mutant["kill_kind"] == "assertion"
      assert mutant["killed_by"]["id"] == "test/demo/grant_test.exs:12"
      assert mutant["verify"] == "mix juggernaut.check 4be1c09 --format agent"
      assert mutant["origin"] == nil
    end

    # Review-0.6.0-d R2-1: an agent asks explain why one mutant is unproven.
    test "an unproven mutant names its origin, in both formats" do
      run = Fixtures.unproven_run()
      [id | _] = for {id, %{status: :unproven}} <- run.results, do: View.hash(id)
      assert agent(run, id)["mutant"]["origin"] == "build"
      assert human(run, id) =~ "\norigin     build\n"
      refute human(Fixtures.run(), "4be1c09") =~ "\norigin "
    end

    test "an ignored mutant carries its ignore and triage entries" do
      run = Fixtures.run()
      claim = %{"id" => "Client.log/1:string:e3f40b2", "core" => false, "acked" => true}
      run = %{run | summary: %{run.summary | triage_claims: [claim]}}
      mutant = agent(run, "e3f40b2")["mutant"]
      assert mutant["ignore"]["prefix"] == "mutare:ignore"
      assert mutant["ignore"]["scope"] == "line"

      assert [%{"id" => "Client.log/1:string:e3f40b2"}] =
               Enum.map(mutant["triage"], &Map.new(&1.values))

      assert mutant["killed_by"] == nil
    end

    test "a run without a summary has no triage entries" do
      assert agent(Fixtures.run(summary: nil), "0a91c3e")["mutant"]["triage"] == []
    end
  end
end
