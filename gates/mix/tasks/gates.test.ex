defmodule Mix.Tasks.Gates.Test do
  @partitions 4

  @shortdoc "Runs the test suite in parallel partitions"

  @moduledoc """
  Runs the test suite as parallel `mix test` processes, so the integration modules,
  which run one at a time within a VM (`async: false`), run several at once.

      mix gates.test [--partitions N] [--cover] [--only fixture]

  - The unit lane (`--exclude fixture`) runs in one process.
  - The integration modules (those that `use Juggernaut.IntegrationCase`) are spread over
    `--partitions` processes (default #{@partitions}), longest first onto the least
    loaded, by the weight table in this task's source; the modules that use the dev
    database (`@moduletag :db`) stay in one partition, so they never compete for its
    connections. The split depends only on the files and the weights, so each module
    lands in the same partition every run and finds the fixture copies and sandboxes it
    kept last time.
  - `--only fixture` runs only the integration partitions (the integration lane).
  - With `--cover` each process exports its coverage and the exports are merged into
    `cover/default.coverdata`, which `mix gates.crap` scores.

  Each process gets its own `MIX_TEST_PARTITION` (this one's with `_u` or `_p<k>`
  appended), so its temporary directories, fixture copies (`Juggernaut.FixtureProject`)
  and databases are its own, and writes its output to `_build/test/partitions/<name>.log`.
  Every process's last lines are printed when all have finished; a failed one's whole
  output. Each also records its modules' times (`Juggernaut.Gates.ModuleTimes`) next to
  its log: the slowest are printed, to refresh the weights from.
  """

  use Mix.Task

  @switches [partitions: :integer, cover: :boolean, only: :string]

  # Seconds per integration module (module start to end, setup_all included), from the
  # times the partitions record; only their ratios matter. A module not listed weighs
  # @default. Measured 2026-11-26 with three partitions on a loaded host.
  @weights %{
    "test/acceptance/ecto_app_test.exs" => 93,
    "test/acceptance/failed_run_test.exs" => 36,
    "test/acceptance/genserver_app_test.exs" => 234,
    "test/acceptance/plain_lib_test.exs" => 65,
    "test/juggernaut/coverage/fixture_test.exs" => 29,
    "test/juggernaut/pool/ecto_fixture_test.exs" => 49,
    "test/juggernaut/pool/fixture_test.exs" => 160,
    "test/juggernaut/runner/kill_kinds_fixture_test.exs" => 59,
    "test/juggernaut/schemata/build_test.exs" => 50,
    "test/juggernaut/schemata/ecto_build_test.exs" => 88,
    "test/juggernaut/schemata/fixture_suites_test.exs" => 40,
    "test/juggernaut/server_test.exs" => 159,
    "test/mix/tasks/juggernaut_boot_lane_run_test.exs" => 164,
    "test/mix/tasks/juggernaut_cache_run_test.exs" => 215,
    "test/mix/tasks/juggernaut_memo_run_test.exs" => 132,
    "test/mix/tasks/juggernaut_rerun_run_test.exs" => 200,
    "test/mix/tasks/juggernaut_run_test.exs" => 123
  }
  @default 60

  @impl Mix.Task
  def run(argv) do
    opts = options(argv)
    jobs = jobs(integration_files("."), opts.partitions, opts.only_fixture?)
    dir = Path.join(Mix.Project.build_path(), "partitions")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    results =
      jobs
      |> Task.async_stream(&run_job(&1, dir, opts.cover?), timeout: :infinity, ordered: true)
      |> Enum.map(fn {:ok, result} -> result end)

    Enum.each(results, &report/1)
    merge_cover(opts.cover?, Enum.map(jobs, & &1.name))
    fail_on(failed(results))
  end

  @doc false
  # The command line: `--partitions` (default #{@partitions}), `--only fixture`, `--cover`.
  def options(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: @switches)

    %{
      partitions: Keyword.get(opts, :partitions, @partitions),
      only_fixture?: Keyword.get(opts, :only) == "fixture",
      cover?: Keyword.get(opts, :cover, false)
    }
  end

  @doc false
  # The names of the partitions that did not exit 0.
  def failed(results), do: for(%{status: status, job: job} <- results, status != 0, do: job.name)

  defp fail_on([]), do: :ok
  defp fail_on(failed), do: Mix.raise("gates.test: partitions #{Enum.join(failed, ", ")} failed")

  @doc false
  # The processes to run: the unit lane unless only the integration lane is asked for,
  # then the integration partitions that have files.
  def jobs(files, partitions, only_fixture?) do
    unit = if only_fixture?, do: [], else: [%{name: "u", args: ["--exclude", "fixture"]}]

    integration =
      files
      |> split(partitions)
      |> Enum.with_index(1)
      |> Enum.reject(fn {group, _k} -> group == [] end)
      |> Enum.map(fn {group, k} -> %{name: "p#{k}", args: ["--only", "fixture" | group]} end)

    unit ++ integration
  end

  @doc false
  # Longest first onto the least loaded partition; the database modules count as one.
  def split(files, partitions) do
    {db, other} = Enum.split_with(files, &(&1.db? == true))
    items = Enum.map(other, &[&1]) ++ if(db == [], do: [], else: [db])
    empty = List.duplicate({0, []}, partitions)

    items
    |> Enum.sort_by(&{-weight(&1), Enum.map(&1, fn f -> f.path end)})
    |> Enum.reduce(empty, fn item, loads ->
      {load, group} = Enum.min_by(loads, &elem(&1, 0))
      index = Enum.find_index(loads, &(&1 == {load, group}))
      List.replace_at(loads, index, {load + weight(item), group ++ Enum.map(item, & &1.path)})
    end)
    |> Enum.map(fn {_load, group} -> Enum.sort(group) end)
  end

  defp weight(item), do: Enum.sum(Enum.map(item, &Map.get(@weights, &1.path, @default)))

  @doc false
  # The integration modules' test files under `root`, each with whether it uses the
  # database (`@moduletag :db`).
  def integration_files(root) do
    root
    |> Path.join("test/**/*_test.exs")
    |> Path.wildcard()
    |> Enum.map(&{Path.relative_to(&1, root), File.read!(&1)})
    |> Enum.filter(fn {path, source} -> integration?(path, source) end)
    |> Enum.map(fn {path, source} -> %{path: path, db?: source =~ ~r/@moduletag :db\b/} end)
  end

  defp integration?("test/fixtures/" <> _, _source), do: false
  defp integration?(_path, source), do: source =~ "use Juggernaut.IntegrationCase"

  defp run_job(job, dir, cover?) do
    log = Path.join(dir, job.name <> ".log")
    times = Path.join(dir, job.name <> ".times")
    cover = if cover?, do: ["--cover", "--export-coverage", job.name], else: []

    formatters =
      ~w(--formatter ExUnit.CLIFormatter --formatter Juggernaut.Gates.ModuleTimes)

    started = System.monotonic_time(:millisecond)

    {_out, status} =
      System.cmd("mix", ["test" | cover ++ formatters ++ job.args],
        into: File.stream!(log),
        stderr_to_stdout: true,
        env: [
          {"MIX_ENV", "test"},
          {"MIX_TEST_PARTITION", System.get_env("MIX_TEST_PARTITION", "") <> "_" <> job.name},
          {"JUGGERNAUT_MODULE_TIMES", times}
        ]
      )

    ms = System.monotonic_time(:millisecond) - started
    %{job: job, status: status, log: log, times: times, ms: ms}
  end

  defp report(%{job: job, status: status, log: log, times: times, ms: ms}) do
    lines = log |> File.read!() |> String.split("\n")
    shown = if status == 0, do: Enum.take(lines, -6), else: lines

    Mix.shell().info(
      "== partition #{job.name}: exit #{status}, #{Float.round(ms / 1000, 1)} s (#{log})"
    )

    Enum.each(shown, &Mix.shell().info(&1))

    with {:ok, text} <- File.read(times) do
      slowest = text |> String.split("\n", trim: true) |> Enum.take(8)
      Enum.each(slowest, &Mix.shell().info("  module ms\t" <> &1))
    end
  end

  defp merge_cover(false, _names), do: :ok

  defp merge_cover(true, names) do
    {:ok, _pid} = :cover.start()
    Enum.each(coverdata(names, "cover"), &(:ok = :cover.import(String.to_charlist(&1))))
    :ok = :cover.export(~c"cover/default.coverdata")
    :cover.stop()
  end

  @doc false
  # The coverage exports of the partitions `names` that wrote one.
  def coverdata(names, dir),
    do: names |> Enum.map(&Path.join(dir, &1 <> ".coverdata")) |> Enum.filter(&File.exists?/1)
end
