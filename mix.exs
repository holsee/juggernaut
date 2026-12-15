defmodule Juggernaut.MixProject do
  use Mix.Project

  @version "0.6.0"
  @source_url "https://github.com/holsee/juggernaut"

  def project do
    [
      app: :juggernaut,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      # Mix and ExUnit, which Juggernaut drives, :tools for :cover, Igniter for the optional
      # installer, and the gate tools its own gates call.
      dialyzer: [plt_add_apps: [:mix, :ex_unit, :tools, :igniter, :credo, :ex_crap]],
      aliases: aliases(),
      # Fixture projects under test/fixtures/ carry their own tests; they run inside
      # those projects, never as part of this suite.
      test_load_filters: [&test_file?/1],
      test_ignore_filters: [&String.starts_with?(&1, "test/fixtures/")],
      test_coverage: [
        # The gate task is orchestration exercised by every run of `mix gates`.
        ignore_modules: [Mix.Tasks.Gates.Crap]
      ],
      name: "Juggernaut",
      description: "Fast mutation testing for Elixir, built for people and agents.",
      source_url: @source_url,
      package: package(),
      docs: docs()
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  def cli do
    [
      preferred_envs: [
        precommit: :test,
        gates: :test,
        "gates.crap": :test,
        "gates.test": :test,
        credo: :test,
        "test.unit": :test,
        "test.integration": :test,
        "test.examples": :test,
        "test.all": :test
      ]
    ]
  end

  defp test_file?(path),
    do: String.ends_with?(path, "_test.exs") and not String.starts_with?(path, "test/fixtures/")

  # The gates are development tooling: compiled in dev and test, never shipped in the package.
  defp elixirc_paths(:test), do: ["lib", "gates", "test/support"]
  defp elixirc_paths(:dev), do: ["lib", "gates"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # 1.12.3 has the range fixes the mutators rely on (docs/dependencies/sourceror.md).
      {:sourceror, ">= 1.12.3 and < 2.0.0"},
      {:nimble_options, "~> 1.1"},
      {:telemetry, "~> 1.3"},
      {:jason, "~> 1.4"},
      {:igniter, "~> 0.8", optional: true},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_crap, "~> 0.1.1", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  # The test lanes (DESIGN.md §16): the unit lane leaves out the :fixture tests (the
  # integration modules, Juggernaut.IntegrationCase), which build and run fixture projects.
  # The precommit runs the unit lane, without coverage. `mix gates` runs before a merge: the
  # whole suite with coverage, and the CRAP gate on it, since code that only the :fixture
  # tests run would read as uncovered from the unit lane alone. The integration lane and
  # the gates' suite run in parallel partitions (`mix gates.test`).
  defp aliases do
    [
      "test.unit": ["test --exclude fixture"],
      "test.integration": ["gates.test --only fixture"],
      # The example projects (test/fixtures/examples), end to end: a lane of its own, which
      # CI runs; the integration lane and the gates run them too.
      "test.examples": ["test --only example"],
      "test.all": ["test"],
      precommit: [
        "format --check-formatted",
        "compile --warnings-as-errors --force",
        "credo --strict",
        "test --exclude fixture"
      ],
      gates: [
        "format --check-formatted",
        "compile --warnings-as-errors --force",
        "credo --strict",
        # In dev, as CI runs it: the gates run in test, which builds and analyses more.
        "cmd env MIX_ENV=dev mix dialyzer",
        # In dev, where ex_doc is: a broken reference fails the gates, as it fails CI.
        "cmd env MIX_ENV=dev mix docs --warnings-as-errors",
        "gates.test --cover",
        "gates.crap"
      ]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "https://hexdocs.pm/juggernaut/changelog.html"
      },
      files: ~w(lib skills .formatter.exs mix.exs README.md LICENSE NOTICE CHANGELOG.md)
    ]
  end

  # The gates under gates/ compile in dev, so `mix docs` sees them, but they are never
  # shipped: their modules are left out of the docs too.
  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      logo: "assets/juggernaut-square.png",
      favicon: "assets/juggernaut-favicon.png",
      extras: [
        "README.md",
        "guides/configuration.md",
        "guides/agent-output.md",
        "guides/boot-set.md",
        "guides/upgrading.md",
        "CHANGELOG.md",
        "LICENSE",
        "NOTICE"
      ],
      groups_for_extras: [
        Guides: ~r{^guides/},
        Project: ["CHANGELOG.md", "LICENSE", "NOTICE"]
      ],
      filter_modules: fn module, _metadata -> not gate_module?(module) end,
      groups_for_modules: groups_for_modules(),
      nest_modules_by_prefix: [
        Juggernaut.Operators,
        Juggernaut.View,
        Juggernaut.Report,
        Juggernaut.Engine,
        Juggernaut.Runner,
        Juggernaut.Pool,
        Juggernaut.Peer,
        Juggernaut.Schemata,
        Juggernaut.Sandbox,
        Juggernaut.Coverage,
        Juggernaut.Cache,
        Juggernaut.Store,
        Juggernaut.Server,
        Juggernaut.Mutator,
        Juggernaut.Plan,
        Juggernaut.Config,
        Juggernaut.CLI
      ]
    ]
  end

  defp gate_module?(module),
    do: String.starts_with?(inspect(module), ["Juggernaut.Gates.", "Mix.Tasks.Gates."])

  defp groups_for_modules do
    [
      "Mix tasks": [~r/^Mix\.Tasks\./],
      API: [
        Juggernaut,
        Juggernaut.Run,
        Juggernaut.Mutant,
        Juggernaut.MutantId,
        Juggernaut.Result,
        Juggernaut.Summary,
        Juggernaut.TestRef,
        Juggernaut.Phase,
        Juggernaut.Error,
        Juggernaut.Telemetry
      ],
      Configuration: [
        Juggernaut.Config,
        Juggernaut.Config.Loader,
        Juggernaut.Config.Schema,
        Juggernaut.Config.Mutare,
        Juggernaut.TestLanes,
        Juggernaut.Routing,
        Juggernaut.Ignore,
        Juggernaut.Ignore.Directive,
        Juggernaut.Triage,
        Juggernaut.WarmSafe
      ],
      "Output formats": [Juggernaut.View, ~r/^Juggernaut\.View\./],
      Dashboard: [Juggernaut.Report, ~r/^Juggernaut\.Report\./],
      Operators: [Juggernaut.Operator, ~r/^Juggernaut\.Operators\./],
      Internals: [~r/^Juggernaut\./]
    ]
  end
end
