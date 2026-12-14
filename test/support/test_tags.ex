defmodule Juggernaut.TestTags do
  @moduledoc """
  The registry of the tags Juggernaut's own tests may carry, and the checks that hold
  them to it (`DESIGN.md` §16).

  A test module is either a unit module (`Juggernaut.UnitCase`) or an integration module
  (`Juggernaut.IntegrationCase`, which tags it `:fixture`). Each template checks its
  module when it is compiled: a tag outside the registry, ExUnit's `:tmp_dir`, or an
  integration tag on a unit module stops the compile, so the run fails rather than a
  test landing in the wrong lane unseen. `test_helper.exs` checks the `--include`,
  `--exclude` and `--only` filters the same way, so a misspelt lane runs nothing by
  mistake no more than it runs everything.
  """

  @registry %{
    fixture:
      "integration: builds or runs a fixture project, a pool of peers or a sandbox compile " <>
        "(Juggernaut.IntegrationCase sets it; `mix test.unit` leaves it out)",
    e2e: "integration, end to end: runs `mix juggernaut` or its server on a fixture project",
    example:
      "integration: an example project of test/fixtures/examples run end to end, its verdict " <>
        "and counts pinned (`mix test.examples`, in CI)",
    db: "needs the dev Postgres, which bin/dev names in DB_HOST",
    harness: "sets the switch, recorder or environment a mutation worker runs on",
    chromium: "drives headless chromium (in the dev image)",
    source_corpus: "reads lib/, which a mutation sandbox fills with metamutants",
    compile_corpus:
      "compiles every mutant of a fixture file, one by one, which takes seconds: too slow to " <>
        "run for each mutant of a self-run",
    child_vm:
      "starts a VM of its own and ends it with a signal; left out of a self-run, where each " <>
        "mutant would start them again",
    jg_boot_inventory: "a tag Juggernaut.Peer.Boot.inventory/2 is asserted to list",
    tmp: "a fresh directory under the system temp directory, as tmp_dir in the context",
    capture_log: "ExUnit: capture the log",
    timeout: "ExUnit: the test's timeout",
    skip: "ExUnit: skip the test"
  }

  # Keys ExUnit puts in every test's tags, and the ones it filters on besides tags.
  @exunit_keys [:file, :line, :test_type, :registered, :describe, :describe_line, :module] ++
                 [:test, :async, :doctest, :doctest_line, :doctest_data]
  @filter_keys [:test, :location, :line, :file, :describe, :module, :doctest, :test_type]
  @integration [:fixture, :e2e, :db, :example]

  @doc "The registered tags and what each means."
  @spec registry() :: %{atom() => String.t()}
  def registry, do: @registry

  @doc """
  Checks every test of `test_module` (an `ExUnit.TestModule`) against the registry and
  `category` (`:unit` or `:integration`); returns every problem found, in test order.
  """
  @spec check(:unit | :integration, ExUnit.TestModule.t()) :: :ok | {:error, [String.t()]}
  def check(category, %ExUnit.TestModule{tests: tests}) do
    case Enum.flat_map(tests, &problems(category, &1)) do
      [] -> :ok
      problems -> {:error, problems}
    end
  end

  defp problems(category, %ExUnit.Test{name: name, tags: tags}) do
    where = "#{name} (#{Path.relative_to_cwd(tags.file)}:#{tags.line})"
    keys = tags |> Map.keys() |> Kernel.--(@exunit_keys) |> Enum.sort()
    Enum.flat_map(keys, &tag_problem(&1, keys, category, where))
  end

  defp tag_problem(:tmp_dir, _keys, _category, where),
    do: ["#{where}: ExUnit's :tmp_dir makes its directory under the checkout; tag :tmp"]

  defp tag_problem(tag, _keys, :unit, where) when tag in @integration,
    do: ["#{where}: #{inspect(tag)} is an integration tag; use Juggernaut.IntegrationCase"]

  defp tag_problem(tag, keys, :integration, where) when tag in [:e2e, :db] do
    if :fixture in keys,
      do: [],
      else: ["#{where}: #{inspect(tag)} is an integration tag, which goes with :fixture"]
  end

  defp tag_problem(tag, _keys, _category, where) do
    if Map.has_key?(@registry, tag),
      do: [],
      else: ["#{where}: #{inspect(tag)} is not in the tag registry (Juggernaut.TestTags)"]
  end

  @doc """
  The template's `@after_compile` check: raises `ArgumentError` with every problem of
  `module`, which stops its compile.
  """
  @spec check_module!(module(), :unit | :integration) :: :ok
  def check_module!(module, category) do
    case check(category, module.__ex_unit__()) do
      :ok -> :ok
      {:error, problems} -> raise ArgumentError, Enum.join([inspect(module) | problems], "\n  ")
    end
  end

  @doc """
  Checks the `:include` and `:exclude` filters of an ExUnit configuration: each names a
  registered tag or one of ExUnit's own filters, or the run fails.
  """
  @spec check_filters!(keyword()) :: :ok
  def check_filters!(config) do
    filters = Keyword.get(config, :include, []) ++ Keyword.get(config, :exclude, [])

    case Enum.reject(filters, &known_filter?/1) do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "unknown test tags in the filters: #{inspect(unknown)}; " <>
                "registered: #{inspect(Map.keys(@registry))} (Juggernaut.TestTags)"
    end
  end

  defp known_filter?({key, _value}), do: known_filter?(key)
  defp known_filter?(key), do: key in @filter_keys or Map.has_key?(@registry, key)
end
