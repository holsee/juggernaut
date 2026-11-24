defmodule Juggernaut.Schemata.CompileTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Schemata.Compile

  @moduletag tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()

  # A System.cmd/3 stand-in: records its call and writes `results` in turn.
  defp fake(results) do
    parent = self()
    {:ok, agent} = Agent.start_link(fn -> results end)

    fn exe, args, opts ->
      send(parent, {:cmd, exe, args, opts})
      env = Map.new(opts[:env])
      result = Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)

      if result != :none,
        do: File.write!(env["JUGGERNAUT_COMPILE_OUT"], :erlang.term_to_binary(result))

      {"compiler output\n", 0}
    end
  end

  test "returns Mix's diagnostics with sandbox-relative paths", %{tmp_dir: sandbox} do
    diagnostics = [
      %{
        file: Path.join(sandbox, "lib/a.ex"),
        position: {3, 5, 3, 9},
        message: "boom",
        severity: :error
      },
      %{file: Path.join(sandbox, "lib/b.ex"), position: 0, message: "summary", severity: :error},
      %{file: nil, position: 7, message: ~c"charlist", severity: :warning}
    ]

    assert {:ok, result} =
             Compile.run(sandbox, cmd: fake([{:error, diagnostics}]), deps_path: "/deps")

    assert result.status == :error
    refute result.verification?
    assert result.output == "compiler output\n"

    assert result.diagnostics == [
             %{file: "lib/a.ex", position: {3, 5}, message: "boom", severity: :error},
             %{file: "lib/b.ex", position: nil, message: "summary", severity: :error},
             %{file: nil, position: 7, message: "charlist", severity: :warning}
           ]

    assert [%{message: "boom"}, %{message: "summary"}] = Compile.errors(result)

    assert_received {:cmd, _elixir, ["-e", script], opts}
    assert script =~ ~s|Mix.Tasks.Compile.run(args ++ ["--return-errors"])|
    assert opts[:cd] == sandbox
    env = Map.new(opts[:env])
    assert env["MIX_ENV"] == "test"
    assert env["MIX_DEPS_PATH"] == "/deps"
    assert env["JUGGERNAUT_COMPILE_ARGS"] == "--no-verification"

    assert env["JUGGERNAUT_PRELOAD"] ==
             Application.app_dir(:juggernaut, "ebin/Elixir.Juggernaut.Peer.Switch")

    assert File.regular?(env["JUGGERNAUT_PRELOAD"] <> ".beam")

    assert script =~ ":code.load_abs(String.to_charlist(beam))"
    assert Map.has_key?(env, "MIX_BUILD_PATH") and env["MIX_BUILD_PATH"] == nil
  end

  test "a compile that raises over --no-verification runs once more without it", %{
    tmp_dir: sandbox
  } do
    cmd = fake([{:raised, "unknown option --no-verification"}, {:ok, []}])

    assert {:ok, %{status: :ok, verification?: true}} = Compile.run(sandbox, cmd: cmd)
    assert_received {:cmd, _e, _a, first}
    assert_received {:cmd, _e, _a, second}
    assert Map.new(first[:env])["JUGGERNAUT_COMPILE_ARGS"] == "--no-verification"
    assert Map.new(second[:env])["JUGGERNAUT_COMPILE_ARGS"] == ""
  end

  test "a compile that raises otherwise, or leaves no result, is a harness error",
       %{tmp_dir: sandbox} do
    for results <- [
          [{:raised, "** (RuntimeError) mix.exs is broken"}],
          [{:raised, "no-verification failed"}, {:raised, "still broken"}],
          [:none],
          [{:weird, :shape}]
        ] do
      assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
               Compile.run(sandbox, cmd: fake(results))

      assert message =~ "the sandbox compile"
      assert message =~ "compiler output"
    end
  end

  @tag timeout: 120_000
  test "a project that aliases compile is compiled, and its diagnostics come back",
       %{tmp_dir: project} do
    File.write!(Path.join(project, "mix.exs"), """
    defmodule AliasedCompile.MixProject do
      use Mix.Project

      def project do
        [app: :aliased_compile, version: "0.1.0", aliases: [compile: ["compile", fn _ -> :ok end]]]
      end
    end
    """)

    File.mkdir_p!(Path.join(project, "lib"))
    source = Path.join(project, "lib/a.ex")
    File.write!(source, "defmodule AliasedCompile.A do\n  def f, do: 1\nend\n")

    assert {:ok, %{status: :ok}} = Compile.run(project)

    File.write!(source, "defmodule AliasedCompile.A do\n  def f, do: jg_undefined\nend\n")
    assert {:ok, %{status: :error} = result} = Compile.run(project)

    assert [%{file: "lib/a.ex", position: {2, 14}, message: message} | _summary] =
             Compile.errors(result)

    assert message =~ "jg_undefined"
  end

  @tag timeout: 120_000
  test "type inference is off while the project compiles, its own options kept",
       %{tmp_dir: project} do
    File.write!(Path.join(project, "mix.exs"), """
    defmodule InferOff.MixProject do
      use Mix.Project

      def project do
        [app: :infer_off, version: "0.1.0", elixirc_options: [docs: false]]
      end
    end
    """)

    File.mkdir_p!(Path.join(project, "lib"))

    File.write!(Path.join(project, "lib/a.ex"), """
    defmodule InferOff.A do
      options = Map.take(Map.new(Code.compiler_options()), [:infer_signatures, :docs])
      File.write!(Path.join(File.cwd!(), "seen.etf"), :erlang.term_to_binary(options))
      def f, do: 1
    end
    """)

    assert {:ok, %{status: :ok}} = Compile.run(project)
    seen = project |> Path.join("seen.etf") |> File.read!() |> :erlang.binary_to_term()
    assert seen == %{infer_signatures: false, docs: false}
  end

  test "position/1 keeps a line and column, a line, or nothing" do
    assert Compile.position({4, 2}) == {4, 2}
    assert Compile.position({4, 2, 5, 1}) == {4, 2}
    assert Compile.position(9) == 9
    assert Compile.position(0) == nil
    assert Compile.position(nil) == nil
  end
end
