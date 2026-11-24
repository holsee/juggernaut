defmodule Juggernaut.Schemata.BuildTest do
  @moduledoc """
  The schemata built and compiled by Mix in a real sandbox of the `plain_lib` fixture:
  the fixture's own suite passes with every mutant off, a poisoned mutant is isolated,
  and a second build recompiles only what changed. The sandbox lives under this
  project's `_build`, so its dependencies compile once.
  """
  # One sandbox directory is shared by the tests of this module.
  use ExUnit.Case, async: false

  alias Juggernaut.Sandbox
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag :fixture
  @moduletag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()
  @moduletag timeout: 300_000

  @files ~w(lib/plain_lib/query.ex lib/plain_lib/core.ex lib/plain_lib/text.ex lib/plain_lib/lookup.ex)
  @config [raw_calls: [{PlainLib.Query, :where}]]

  setup %{tmp_dir: dir} do
    repo = Path.expand("../../..", __DIR__)
    SchemataHelpers.copy_fixture("plain_lib", dir)
    relative = Path.relative_to(repo, dir, force: true)

    mix =
      dir
      |> Path.join("mix.exs")
      |> File.read!()
      |> String.replace(~s("../../.."), inspect(relative))

    File.write!(Path.join(dir, "mix.exs"), mix)
    # Stands for `mix deps.get`: the fixture's dependencies are this project's.
    File.cp!(Path.join(repo, "mix.lock"), Path.join(dir, "mix.lock"))

    sandbox = Path.join(Mix.Project.build_path(), "fixture_sandbox/plain_lib")
    opts = [sandbox: sandbox, deps_path: Mix.Project.deps_path()]
    %{root: dir, opts: opts, sandbox: sandbox}
  end

  defp snapshot(root) do
    for path <- Path.wildcard(Path.join(root, "**/*"), match_dot: true),
        File.regular?(path),
        into: %{},
        do: {Path.relative_to(path, root), File.read!(path)}
  end

  defp sandbox_test(sandbox) do
    System.cmd("mix", ["test"],
      cd: sandbox,
      stderr_to_stdout: true,
      env: [{"MIX_ENV", "test"}, {"MIX_DEPS_PATH", Sandbox.deps_dir(sandbox)}]
    )
  end

  test "with every mutant off the fixture's suite passes, and the tree is untouched",
       %{root: root, opts: opts, sandbox: sandbox} do
    before = snapshot(root)
    inputs = SchemataHelpers.inputs(root, @files, @config)

    assert {:ok, result} = Schemata.build(root, inputs, opts)
    assert result.excluded == []
    assert length(result.mutants) == 69
    assert Enum.all?(result.mutants, &is_integer(&1.switch))
    assert result.files == ~w(lib/plain_lib/core.ex lib/plain_lib/text.ex lib/plain_lib/lookup.ex)
    assert [%{status: status, verification?: false}] = result.compiles
    assert status in [:ok, :noop]

    assert File.read!(Path.join(sandbox, "lib/plain_lib/core.ex")) =~
             "Juggernaut.Peer.Switch.site("

    assert {output, 0} = sandbox_test(sandbox)
    assert output =~ "5 passed"
    assert snapshot(root) == before
    # The compile read the dependencies from the mirror next to the sandbox.
    assert File.regular?(Path.join(Sandbox.deps_dir(sandbox), "jason/mix.exs"))
  end

  test "a changed macro recompiles the modules that use it at compile time",
       %{root: root, opts: opts} do
    inputs = SchemataHelpers.inputs(root, @files, @config)
    assert {:ok, _first} = Schemata.build(root, inputs, opts)

    path = Path.join(root, "lib/plain_lib/query.ex")
    File.write!(path, String.replace(File.read!(path), "unquote(value)}", "unquote(value), :v2}"))
    inputs = SchemataHelpers.inputs(root, @files, @config)

    assert {:ok, edited} = Schemata.build(root, inputs, opts)
    assert edited.written == ["lib/plain_lib/query.ex"]
    assert [%{status: :ok, output: output}] = edited.compiles
    assert output =~ "Compiling 2 files (.ex)"
  end

  test "a poisoned mutant becomes a compile error and the rest still compile",
       %{root: root, opts: opts} do
    inputs = SchemataHelpers.inputs(root, @files, @config)
    text = Enum.find(inputs, &(&1.file == "lib/plain_lib/text.ex"))
    poisoned = Enum.find(text.mutants, &(&1.position == :runtime and &1.operator == :string))
    poisoned = %{poisoned | replacement: "jg_undefined_variable"}
    mutants = Enum.map(text.mutants, &if(&1.key == poisoned.key, do: poisoned, else: &1))
    inputs = Enum.map(inputs, &if(&1.file == text.file, do: %{&1 | mutants: mutants}, else: &1))

    assert {:ok, result} = Schemata.build(root, inputs, opts)
    assert [%{mutant: %{key: key}, status: :compile_error, reason: reason}] = result.excluded
    assert key == poisoned.key

    assert reason =~
             ~r/^compile error: lib\/plain_lib\/text.ex:\d+: undefined variable "jg_undefined_variable"/

    assert length(result.mutants) == 68
    # Lifted first (its site is inline), then taken out when its copy fails too.
    assert [%{status: :error}, %{status: :error}, %{status: :ok}] = result.compiles
  end

  test "a second build writes and compiles only what changed", %{root: root, opts: opts} do
    inputs = SchemataHelpers.inputs(root, @files, @config)
    assert {:ok, _first} = Schemata.build(root, inputs, opts)

    assert {:ok, again} = Schemata.build(root, inputs, opts)
    assert again.written == []
    assert [%{status: status, output: output}] = again.compiles
    assert status in [:ok, :noop]
    refute output =~ "Compiling"

    path = Path.join(root, "lib/plain_lib/lookup.ex")
    File.write!(path, String.replace(File.read!(path), "age < 18", "age < 21"))
    inputs = SchemataHelpers.inputs(root, @files, @config)

    assert {:ok, edited} = Schemata.build(root, inputs, opts)
    assert edited.written == ["lib/plain_lib/lookup.ex"]
    assert [%{status: :ok, output: output}] = edited.compiles
    assert output =~ "Compiling 1 file (.ex)"
  end
end
