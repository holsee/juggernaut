defmodule Juggernaut.Schemata.NextTest do
  @moduledoc """
  What `Juggernaut.Schemata.build/3` does with each compile's result, with the compile
  replaced (`:compile`): done, a failure with no error to act on, or errors to isolate.
  The real sandbox compile runs in `Juggernaut.Schemata.BuildTest`.
  """
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Error
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers

  @moduletag :tmp

  @source """
  defmodule A do
    def f(x), do: x + 1
    def g(x), do: x * 2
  end
  """

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/a.ex"), @source)
    File.write!(Path.join(root, "mix.exs"), "defmodule A.MixProject do\nend\n")
    deps = Path.join(dir, "deps")
    File.mkdir_p!(deps)
    inputs = SchemataHelpers.inputs(root, ["lib/a.ex"])
    %{root: root, inputs: inputs, opts: [sandbox: Path.join(dir, "sandbox"), deps_path: deps]}
  end

  defp compiled(status, diagnostics, output \\ ""),
    do:
      {:ok,
       %{status: status, diagnostics: diagnostics, ms: 1, verification?: true, output: output}}

  defp error_at(line),
    do: %{file: "lib/a.ex", position: line, severity: :error, message: "undefined function"}

  # A compile function that answers each call from `results`, in turn, and counts calls.
  defp scripted(results) do
    counter = :counters.new(1, [])

    compile = fn _sandbox, _opts ->
      :counters.add(counter, 1, 1)
      Enum.at(results, :counters.get(counter, 1) - 1, List.last(results))
    end

    {compile, fn -> :counters.get(counter, 1) end}
  end

  test "a clean compile is the build: every mutant, none excluded", %{
    root: root,
    inputs: inputs,
    opts: opts
  } do
    {compile, calls} = scripted([compiled(:ok, [])])
    assert {:ok, result} = Schemata.build(root, inputs, [compile: compile] ++ opts)
    [input] = inputs
    assert length(result.mutants) == length(input.mutants)
    assert result.excluded == []
    assert [%{status: :ok}] = result.compiles
    assert calls.() == 1
  end

  # Review C-1: Mix does not see a `System.get_env/1` or a `File.read!/1` in a module body
  # change, so a build under another key compiles the project again whole, first.
  test "the first compile is forced under a build key other than the sandbox's, then kept",
       %{root: root, inputs: inputs, opts: opts} do
    test = self()

    compile = fn _sandbox, compile_opts ->
      send(test, {:force, compile_opts[:force]})
      compiled(:ok, [])
    end

    build = fn key -> Schemata.build(root, inputs, [compile: compile, build_key: key] ++ opts) end
    forced = fn -> receive(do: ({:force, force} -> force)) end

    assert {:ok, _} = build.("k1")
    assert forced.() == true
    assert {:ok, _} = build.("k1")
    assert forced.() == false
    assert {:ok, _} = build.(nil)
    assert forced.() == false
    assert {:ok, _} = build.("k2")
    assert forced.() == true
  end

  test "a build key is kept only once the build succeeds, and only the first compile is forced",
       %{root: root, inputs: inputs, opts: opts} do
    test = self()
    {failing, _calls} = scripted([compiled(:error, [], "boom")])

    assert {:error, _} =
             Schemata.build(root, inputs, [compile: failing, build_key: "k1"] ++ opts)

    {compile, calls} = scripted([compiled(:error, [error_at(2)]), compiled(:ok, [])])

    recording = fn sandbox, compile_opts ->
      send(test, {:force, compile_opts[:force]})
      compile.(sandbox, compile_opts)
    end

    assert {:ok, _} = Schemata.build(root, inputs, [compile: recording, build_key: "k1"] ++ opts)
    assert calls.() == 2
    assert_received {:force, true}
    assert_received {:force, false}
  end

  test "an error diagnostic from a compile that succeeded is not acted on", %{
    root: root,
    inputs: inputs,
    opts: opts
  } do
    {compile, calls} = scripted([compiled(:ok, [error_at(2)])])
    assert {:ok, %{excluded: []}} = Schemata.build(root, inputs, [compile: compile] ++ opts)
    assert calls.() == 1
  end

  test "a failed compile with no error diagnostic is a compile error, not isolated", %{
    root: root,
    inputs: inputs,
    opts: opts
  } do
    warning = %{error_at(2) | severity: :warning}
    {compile, calls} = scripted([compiled(:error, [warning], "boom")])

    assert {:error, %Error{} = error} = Schemata.build(root, inputs, [compile: compile] ++ opts)
    assert error.type == :infrastructure
    assert error.message == "the sandbox compile failed without an error diagnostic:\nboom"
    assert {error.category, error.retry, error.details} == {"compile", false, %{}}
    assert calls.() == 1
  end

  test "errors are isolated to their mutants and the build compiled again", %{
    root: root,
    inputs: inputs,
    opts: opts
  } do
    {compile, calls} = scripted([compiled(:error, [error_at(2)]), compiled(:ok, [])])
    assert {:ok, result} = Schemata.build(root, inputs, [compile: compile] ++ opts)
    assert calls.() >= 2
    assert length(result.compiles) == calls.()
    assert [%{status: :error} | _] = result.compiles
    assert List.last(result.compiles).status == :ok
  end

  test "after its rounds, a file whose errors are still blamed on mutants is bisected", %{
    root: root,
    inputs: inputs,
    opts: opts
  } do
    # Fails at the first line with a switch while any is left: every round has a mutant to
    # blame, so only the round limit sends the file to bisection.
    compile = fn sandbox, _opts ->
      lines = sandbox |> Path.join("lib/a.ex") |> File.read!() |> String.split("
")

      case Enum.find_index(lines, &(&1 =~ "Juggernaut.Peer.Switch")) do
        nil -> compiled(:ok, [])
        i -> compiled(:error, [error_at(i + 1)])
      end
    end

    opts = [compile: compile, rounds: 1, bisect: 1, bisect_file: 1] ++ opts
    assert {:ok, result} = Schemata.build(root, inputs, opts)
    assert Enum.any?(result.excluded, &(&1.reason =~ "poison isolation stopped after 1 compiles"))
  end

  test "the build syncs with its own options and compiles there; the result says what it did",
       %{root: root, inputs: inputs, opts: opts} do
    File.mkdir_p!(Path.join(root, "src"))
    File.write!(Path.join(root, "src/b.ex"), "# b\n")
    test = self()

    compile = fn sandbox, compile_opts ->
      send(test, {:compiled, sandbox, compile_opts})
      compiled(:ok, [])
    end

    assert {:ok, result} =
             Schemata.build(root, inputs, [compile: compile, paths: ["src"]] ++ opts)

    sandbox = opts[:sandbox]
    assert_received {:compiled, ^sandbox, compile_opts}
    assert compile_opts == [deps_path: Juggernaut.Sandbox.deps_dir(sandbox), force: false]

    # The metamutant is what the sandbox holds, and what a restore writes again.
    rendered = File.read!(Path.join(sandbox, "lib/a.ex"))
    assert rendered =~ "Juggernaut.Peer.Switch"
    assert result.overrides == %{"lib/a.ex" => rendered}
    assert result.files == ["lib/a.ex"]
    assert File.read!(Path.join(sandbox, "src/b.ex")) == "# b\n"
    assert "src/b.ex" in result.written and "lib/a.ex" in result.written
    assert result.compiles == [%{status: :ok, ms: 1, verification?: true, output: ""}]
    assert map_size(result.sites) > 0
  end

  test "with no :sandbox the build is the project's own", %{
    root: root,
    inputs: inputs,
    opts: opts
  } do
    test = self()

    compile = fn sandbox, _compile_opts ->
      send(test, {:compiled, sandbox})
      compiled(:ok, [])
    end

    opts = Keyword.delete(opts, :sandbox)
    assert {:ok, _result} = Schemata.build(root, inputs, [compile: compile] ++ opts)
    sandbox = Juggernaut.Sandbox.dir(root)
    assert_received {:compiled, ^sandbox}
    assert File.exists?(Path.join(sandbox, "lib/a.ex"))
  end

  test "a build compiled again records each file it wrote once", %{
    root: root,
    inputs: inputs,
    opts: opts
  } do
    {compile, _calls} = scripted([compiled(:error, [error_at(2)]), compiled(:ok, [])])
    assert {:ok, result} = Schemata.build(root, inputs, [compile: compile] ++ opts)
    assert result.written == Enum.uniq(result.written)
  end

  test "a file the budget runs out on: its mutants unproven, by key, each its mutant, status and reason",
       %{tmp_dir: dir} do
    # Enough mutants that their keys outnumber a small map's sorted order.
    source =
      "defmodule B do\n" <>
        Enum.map_join(1..20, "", &"  def f#{&1}(x), do: x + #{&1}\n") <> "end\n"

    root = Path.join(dir, "big")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/b.ex"), source)
    File.write!(Path.join(root, "mix.exs"), "defmodule B.MixProject do\nend\n")
    inputs = SchemataHelpers.inputs(root, ["lib/b.ex"])
    sandbox = Path.join(dir, "big_sandbox")

    # Fails while any mutant is switched in, at no position: nothing can be blamed.
    compile = fn sandbox, _opts ->
      if File.read!(Path.join(sandbox, "lib/b.ex")) =~ "Juggernaut.Peer.Switch",
        do: compiled(:error, [%{error_at(nil) | file: "lib/b.ex"}]),
        else: compiled(:ok, [])
    end

    opts = [sandbox: sandbox, deps_path: Path.join(dir, "deps"), compile: compile, bisect: 2]
    assert {:ok, result} = Schemata.build(root, inputs, opts)

    [input] = inputs
    assert length(result.excluded) == length(input.mutants) and length(input.mutants) > 32
    assert result.mutants == []
    keys = Enum.map(result.excluded, & &1.mutant.key)
    assert keys == Enum.sort(keys)
    assert Enum.all?(result.excluded, &(Enum.sort(Map.keys(&1)) == [:mutant, :reason, :status]))

    assert Enum.all?(result.excluded, fn excluded ->
             excluded.status == :unproven and
               excluded.reason =~ "poison isolation stopped after 2 compiles"
           end)
  end

  test "a file past its cap on bisect compiles: the rest of its mutants unproven (D-5)",
       %{tmp_dir: dir} do
    source =
      "defmodule B do
" <>
        Enum.map_join(1..20, "", &"  def f#{&1}(x), do: x + #{&1}
") <> "end
"

    root = Path.join(dir, "capped")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/b.ex"), source)
    File.write!(Path.join(root, "mix.exs"), "defmodule B.MixProject do
end
")
    [input] = inputs = SchemataHelpers.inputs(root, ["lib/b.ex"])

    compile = fn sandbox, _opts ->
      if File.read!(Path.join(sandbox, "lib/b.ex")) =~ "Juggernaut.Peer.Switch",
        do: compiled(:error, [%{error_at(nil) | file: "lib/b.ex"}]),
        else: compiled(:ok, [])
    end

    opts = [
      sandbox: Path.join(dir, "capped_sandbox"),
      deps_path: Path.join(dir, "deps"),
      compile: compile,
      bisect_file: 3
    ]

    assert {:ok, result} = Schemata.build(root, inputs, opts)
    # Every function has budget left (32 each), but the file stops at 3: none is dropped.
    assert result.mutants == [] and length(result.excluded) == length(input.mutants)

    assert Enum.all?(result.excluded, fn excluded ->
             excluded.status == :unproven and
               excluded.reason =~
                 "poison isolation stopped after 3 compiles of the file's mutants " <>
                   "(lib/b.ex's bisect_file budget)"
           end)
  end

  test "a mutant whose function cannot be lifted is left out unproven, with its reason" do
    source = "defmodule T do\n  def a <~> b when a > 0, do: {a, b}\nend\n"
    mutants = Juggernaut.MutatorHelpers.mutate(source).mutants
    [unit] = Schemata.units([%{file: "lib/t.ex", source: source, mutants: mutants}])

    assert [_ | _] = excluded = Map.values(unit.excluded)
    assert Enum.all?(excluded, &(&1.status == :unproven))
    assert Enum.all?(excluded, &String.starts_with?(&1.reason, "its function cannot be lifted: "))
  end
end
