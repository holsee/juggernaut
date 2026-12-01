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
end
