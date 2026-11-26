defmodule Juggernaut.Acceptance do
  @moduledoc """
  The end-to-end scenario the acceptance tests run on each fixture project
  (`test/acceptance/`): a gate run in the agent format, the analysis tasks over the
  recorded run (explain, survivors, history, profile), the HTML dashboard, then a second
  run and a comparison of the two. Every step goes through `Juggernaut.CLI.run/3`, as
  `mix` would, and its exit code and output are kept for the tests to read.
  """

  import ExUnit.Assertions

  alias Juggernaut.CLI
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Runs

  @doc "The task context for a fixture copy at `root` (`deps` defaults to this project's)."
  @spec ctx(Path.t(), keyword()) :: map()
  def ctx(root, opts \\ []) do
    %{
      env: %{"MIX_TEST_PARTITION" => System.get_env("MIX_TEST_PARTITION", "")},
      root: root,
      deps_path: Keyword.get(opts, :deps_path, Mix.Project.deps_path()),
      worker_opts: Keyword.get(opts, :worker_opts, []),
      progress: fn _line -> :ok end
    }
  end

  @doc """
  Runs the scenario with `argv` (the scope and run flags); returns every outcome. With
  `second: false` the second run and the comparison are left out (`assert_common/1` then
  skips them): each is a whole run again, and one fixture's scenario covers them.
  """
  @spec scenario(map(), [String.t()], keyword()) :: map()
  def scenario(ctx, argv, opts \\ []) do
    Mix.shell(Mix.Shell.Process)
    first = run(Mix.Tasks.Juggernaut, argv ++ ~w(--format agent --no-server), ctx)
    document = json(first)
    survivor = Enum.find(document["survivors"], &(&1["status"] == "survived"))
    report = Path.join(ctx.root, "_build/juggernaut/report/index.html")

    outcome = %{
      run: first,
      document: document,
      history: History.read(Store.root(ctx.root)).records,
      recorded: recorded(ctx.root),
      explain:
        survivor && run(Mix.Tasks.Juggernaut.Explain, [survivor["id"], "--format", "agent"], ctx),
      survivors: run(Mix.Tasks.Juggernaut.Survivors, ~w(--format markdown), ctx),
      history_json: run(Mix.Tasks.Juggernaut.History, ~w(--format json), ctx),
      profile: run(Mix.Tasks.Juggernaut.Profile, ~w(--format json), ctx),
      report: {run(Mix.Tasks.Juggernaut.Report, [], ctx), report}
    }

    if Keyword.get(opts, :second, true) do
      second = run(Mix.Tasks.Juggernaut, argv ++ ~w(--format agent --no-server), ctx)
      compare = run(Mix.Tasks.Juggernaut.Compare, ~w(latest~1 latest --format json), ctx)
      Map.merge(outcome, %{second: second, compare: compare})
    else
      outcome
    end
  end

  @doc "Runs one task: `{exit code, stdout lines, stderr lines}`."
  @spec run(module(), [String.t()], map()) :: {0..3, [String.t()], [String.t()]}
  def run(task, argv, ctx) do
    code = CLI.run(task, argv, ctx)
    {code, drain(:info), drain(:error)}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  @doc "The one JSON document an outcome printed."
  @spec json({integer(), [String.t()], [String.t()]}) :: map()
  def json({_code, [text], _err}), do: Jason.decode!(text)

  def json({code, out, err}),
    do: flunk("expected one document, got exit #{code}, #{inspect(out)}, #{inspect(err)}")

  # Every mutant of the latest recorded run: id to `{status, kill kind}`.
  defp recorded(root) do
    {:ok, run} = Runs.load(Store.root(root), {:latest, 0})
    Map.new(run.results, fn {id, result} -> {id, {result.status, result.kill_kind}} end)
  end

  @doc """
  Asserts that each mutant of `known` (id to `{status, kill kind}`) has that outcome in
  the recorded run; the failure lists every outcome observed, so a new pin can be read off.
  """
  @spec assert_known(map(), map()) :: :ok
  def assert_known(outcome, known) do
    for {id, expected} <- known do
      assert outcome.recorded[id] == expected,
             "#{id}: expected #{inspect(expected)}; observed #{inspect(outcome.recorded, limit: :infinity)}"
    end

    assert map_size(known) > 0, "observed: #{inspect(outcome.recorded, limit: :infinity)}"
    :ok
  end

  @doc "Asserts the common outcomes of a scenario: records, analysis tasks and report."
  @spec assert_common(map()) :: :ok
  def assert_common(outcome) do
    %{"summary" => summary} = outcome.document
    {code, _out, _err} = outcome.run
    assert code == summary["exit_code"]

    # The run is recorded, with its verdict, phases and commit facts.
    assert [record | _] = Enum.filter(outcome.history, &(&1["run_id"] == summary["run_id"]))
    assert record["verdict"] == summary["verdict"] and record["exit_code"] == code
    assert record["counts"]["mutants"] == summary["counts"]["mutants"]

    {0, [markdown], _} = outcome.survivors
    assert markdown =~ summary["run_id"]

    history = json(outcome.history_json)
    assert summary["run_id"] in Enum.map(history["runs"], & &1["run_id"])

    profile = json(outcome.profile)
    assert profile["run_id"] == summary["run_id"]

    {{0, [path], _}, report} = outcome.report
    assert path == report
    html = File.read!(report)
    assert html =~ summary["run_id"]
    refute html =~ ~r{https?://}

    assert_second(outcome, code)
  end

  # The second run of the same code ends the same way, and the comparison blocks nothing.
  defp assert_second(%{second: {second_code, _, _}, compare: compare}, code) do
    assert second_code == code
    assert json(compare)["blocking"] == 0
    :ok
  end

  defp assert_second(_outcome, _code), do: :ok
end
