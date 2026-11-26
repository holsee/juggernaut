defmodule Juggernaut.Runner.ClassifyTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.Runner.Classify

  @golden Path.expand("../../golden/status_table.md", __DIR__)
  @test {MyTest, :"test it works"}

  defp ran(outcomes), do: %{status: :ok, outcomes: outcomes, counts: %{}}

  defp failed(kind, exception, message \\ "boom"),
    do: %{
      id: @test,
      state: :failed,
      time_us: 10,
      failure: %{kind: kind, exception: exception, message: message}
    }

  defp passed(name \\ :"test passes"),
    do: %{id: {MyTest, name}, state: :passed, time_us: 5, failure: nil}

  # Each row of the golden table: its label and one or more inputs that must all give it.
  defp rows do
    [
      {"ran, every test passed", [job: ran([passed(), passed(:"test b")])]},
      {"ran, first failure `ExUnit.AssertionError`",
       [job: ran([passed(), failed(:error, ExUnit.AssertionError)])]},
      {"ran, first failure `ExUnit.TimeoutError`",
       [job: ran([failed(:error, ExUnit.TimeoutError)])]},
      {"ran, first failure a linked process's exit (`{:EXIT, pid}`)",
       [job: ran([failed(:EXIT, nil)])]},
      {"ran, first failure another exception, a throw or an exit",
       [
         job: ran([failed(:error, ArgumentError)]),
         job: ran([failed(:throw, nil)]),
         job: ran([failed(:exit, nil)])
       ]},
      {"ran, `setup_all` failed (the test is invalid)",
       [job: ran([%{id: @test, state: :invalid, time_us: 0, failure: nil}])]},
      {"past the job deadline (worker recycled)", [job: %{status: :timeout}]},
      {"worker died with the mutant on (`System.halt/1`, VM abort)",
       [job: %{status: :down, reason: "{:shutdown, 1}"}]},
      {"harness error (raised outside the tests, count mismatch)",
       [job: %{status: :harness_error, message: "selected 2 tests, ExUnit reported 1"}]},
      {"boot lane: app did not start, or test files did not load",
       [boot: {:killed, :boot, "worker boot failed to boot (start)"}]},
      {"boot lane: worker died while starting with the mutant on",
       [boot: {:killed, :crash, "worker boot failed to boot (peer)"}]},
      {"boot lane: worker hung while starting with the mutant on",
       [boot: {:killed, :timeout, "worker boot failed to boot (peer)"}]},
      {"boot lane: the suite ran", [boot: {:ran, ran([passed()])}]},
      {"boot lane: failed before the mutant was on",
       [boot: {:error, Error.infrastructure("worker boot failed to boot (setup)")}]}
    ]
  end

  defp classify({:job, input}), do: Classify.job(input)
  defp classify({:boot, input}), do: Classify.boot(input)

  # A boot-lane suite run is classified as a job; the row says so instead of one status.
  defp cell(classified, {:boot, {:ran, result}}) do
    assert classified == Classify.job(result)
    "as a job result |"
  end

  defp cell(%{status: status, kill_kind: kind}, _input),
    do: String.trim_trailing("#{status} | #{kind}")

  defp render do
    header = "| Job result | Status | Kill kind |\n| --- | --- | --- |\n"

    lines =
      for {label, inputs} <- rows() do
        [cell | _] = cells = Enum.map(inputs, &cell(classify(&1), &1))
        assert Enum.uniq(cells) == [cell], "row #{inspect(label)} has inputs that disagree"
        "| #{label} | #{cell} |"
      end

    header <> Enum.join(lines, "\n") <> "\n"
  end

  test "the status table matches the golden file" do
    assert render() == File.read!(@golden)
  end

  test "the module doc shows the golden table" do
    {:docs_v1, _, _, _, %{"en" => doc}, _, _} = Code.fetch_docs(Classify)
    indented = @golden |> File.read!() |> String.trim_trailing()
    assert doc =~ indented
  end

  test "a kill names the first failing test and its message" do
    other = {MyTest, :"test other"}

    result =
      ran([
        passed(),
        failed(:error, ExUnit.AssertionError, "Assertion with == failed"),
        %{failed(:error, ArgumentError) | id: other}
      ])

    assert Classify.job(result) == %{
             status: :killed,
             kill_kind: :assertion,
             killed_by: @test,
             reason: "Assertion with == failed"
           }
  end

  test "an invalid test is a kill whose reason names setup_all" do
    assert %{killed_by: @test, reason: "the module's setup_all failed"} =
             Classify.job(ran([%{id: @test, state: :invalid, time_us: 0, failure: nil}]))
  end

  test "survivors, deadlines, dead workers and harness errors carry their reasons" do
    assert Classify.job(ran([])) == %{
             status: :survived,
             kill_kind: nil,
             killed_by: nil,
             reason: nil
           }

    assert %{reason: "the job passed its deadline; the worker was recycled"} =
             Classify.job(%{status: :timeout})

    assert %{reason: "the worker died: :killed"} =
             Classify.job(%{status: :down, reason: ":killed"})

    assert %{reason: "the worker died: unknown"} = Classify.job(%{status: :down})
    assert %{reason: "harness error"} = Classify.job(%{status: :harness_error, message: nil})
    assert %{reason: "bad"} = Classify.boot({:error, Error.infrastructure("bad")})
    assert %{reason: "no start"} = Classify.boot({:killed, :boot, "no start"})
  end
end
