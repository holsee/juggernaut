defmodule Juggernaut.Schemata.FixtureSuitesTest do
  @moduledoc """
  With every mutant off (switch 0, the `persistent_term` key unset), each fixture's own
  suite passes in its sandbox, run by `mix test` over the metamutants: the
  `genserver_app` singletons, timers and boot-time values, and the `kill_kinds` tests
  that crash, halt or hang once their value is mutated. `plain_lib` is covered by
  `Juggernaut.Schemata.BuildTest` and `ecto_app` (which needs the database) by
  `Juggernaut.Schemata.EctoBuildTest`. Each fixture's sandbox (and its file set) is the
  one its pool tests use, so the builds are shared.
  """
  use ExUnit.Case, async: false

  alias Juggernaut.Sandbox
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag :fixture
  @moduletag timeout: 600_000

  @fixtures [
    {"genserver_app", ~w(lib/genserver_app/counter.ex lib/genserver_app/greeter.ex
        lib/genserver_app/format.ex lib/genserver_app/listener.ex)},
    {"kill_kinds", ~w(lib/kill_kinds.ex)}
  ]

  defp root!(name) do
    repo = Path.expand("../../..", __DIR__)
    root = Path.join(Mix.Project.build_path(), "fixture_suites_root/#{name}")
    File.rm_rf!(root)
    File.mkdir_p!(root)
    SchemataHelpers.copy_fixture(name, root)
    mix = root |> Path.join("mix.exs") |> File.read!()
    File.write!(Path.join(root, "mix.exs"), String.replace(mix, ~s("../../.."), inspect(repo)))
    File.cp!(Path.join(repo, "mix.lock"), Path.join(root, "mix.lock"))
    root
  end

  # The number of tests the fixture's own test files define.
  defp test_count(root) do
    root
    |> Path.join("test/**/*_test.exs")
    |> Path.wildcard()
    |> Enum.map(&length(Regex.scan(~r/^\s+test "/m, File.read!(&1))))
    |> Enum.sum()
  end

  for {name, files} <- @fixtures do
    @name name
    @files files

    test "with every mutant off the #{name} suite passes over its metamutants" do
      root = root!(@name)
      sandbox = Path.join(Mix.Project.build_path(), "fixture_sandbox/#{@name}")
      inputs = SchemataHelpers.inputs(root, @files)

      assert {:ok, build} =
               Schemata.build(root, inputs, sandbox: sandbox, deps_path: Mix.Project.deps_path())

      assert build.mutants != []
      assert build.excluded == []
      assert build.files == @files

      for file <- @files,
          do: assert(File.read!(Path.join(sandbox, file)) =~ "Juggernaut.Peer.Switch.site(")

      {output, status} =
        System.cmd("mix", ["test"],
          cd: sandbox,
          stderr_to_stdout: true,
          env: [{"MIX_ENV", "test"}, {"MIX_DEPS_PATH", Sandbox.deps_dir(sandbox)}]
        )

      assert status == 0, output
      assert output =~ "Result: #{test_count(root)} passed\n"
    end
  end
end
