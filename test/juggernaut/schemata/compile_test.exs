defmodule Juggernaut.Schemata.CompileTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Schemata.Compile

  @moduletag :tmp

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
    # The project config is loaded once mix.exs is, as the mix command line does.
    [_before, after_mix_exs] = String.split(script, ~s|Code.compile_file("mix.exs")|, parts: 2)
    assert after_mix_exs =~ ~s|Mix.Task.run("loadconfig")|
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

  # Review C-1: a forced compile recompiles the project, with or without verification.
  test "a forced compile passes --force to the compile task", %{tmp_dir: sandbox} do
    cmd = fake([{:raised, "unknown option --no-verification"}, {:ok, []}])

    assert {:ok, %{status: :ok}} = Compile.run(sandbox, cmd: cmd, force: true)
    assert_received {:cmd, _e, _a, first}
    assert_received {:cmd, _e, _a, second}
    assert Map.new(first[:env])["JUGGERNAUT_COMPILE_ARGS"] == "--no-verification --force"
    assert Map.new(second[:env])["JUGGERNAUT_COMPILE_ARGS"] == "--force"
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

  defp tiny_project(project, name) do
    File.write!(Path.join(project, "mix.exs"), """
    defmodule #{Macro.camelize(name)}.MixProject do
      use Mix.Project
      def project, do: [app: :#{name}, version: "0.1.0"]
    end
    """)

    File.mkdir_p!(Path.join(project, "lib"))
    Path.join(project, "lib/a.ex")
  end

  # A rewrite as `Juggernaut.Sandbox.Sync` makes it: an mtime Mix has not recorded.
  defp rewrite!(path, content) do
    %{mtime: before} = File.stat!(path, time: :posix)
    File.write!(path, content)
    File.touch!(path, before - 1)
  end

  @tag timeout: 120_000
  test "a compile server compiles again on each run, seeing every change, until closed",
       %{tmp_dir: project} do
    source = tiny_project(project, "served")
    File.write!(source, "defmodule Served.A do\n  def f, do: 1\nend\n")
    server = Compile.open(project)
    assert is_port(server.port)

    assert {:ok, %{status: :ok}} = Compile.run(project, server: server)

    # Same size as the first: only the content and the mtime tell them apart.
    rewrite!(source, "defmodule Served.A do\n  def f, do: q\nend\n")
    assert {:ok, %{status: :error} = broken} = Compile.run(project, server: server)
    assert [%{file: "lib/a.ex", position: {2, 14}} | _summary] = Compile.errors(broken)

    rewrite!(source, "defmodule Served.A do\n  def f, do: 2\nend\n")
    assert {:ok, %{status: :ok}} = Compile.run(project, server: server)
    assert {:ok, %{status: :noop}} = Compile.run(project, server: server)
    # Every compile so far ran on the server, which is still up.
    assert Port.info(server.port) != nil

    {:os_pid, os_pid} = Port.info(server.port, :os_pid)
    assert Compile.close(server) == :ok
    assert Port.info(server.port) == nil
    # The VM exits at the end of its input; an OS process has no monitor, so poll for 10 s.
    gone =
      "for i in $(seq 100); do kill -0 #{os_pid} 2>/dev/null || exit 0; sleep 0.1; done; exit 1"

    assert {_out, 0} = System.cmd("sh", ["-c", gone])

    # A closed server compiles nothing: the compile runs in a subprocess of its own.
    rewrite!(source, "defmodule Served.A do\n  def f, do: 3\nend\n")
    assert {:ok, %{status: :ok}} = Compile.run(project, server: server)
  end

  @tag timeout: 120_000
  test "a server that exits on a compile hands it to a subprocess, and says so",
       %{tmp_dir: project} do
    source = tiny_project(project, "halting")
    File.write!(source, "defmodule Halting.A do\n  System.halt(7)\nend\n")
    server = Compile.open(project)

    assert {:error, %Juggernaut.Error{type: :infrastructure, message: message}} =
             Compile.run(project, server: server)

    assert message =~ "the sandbox compile left no result"
    assert message =~ "(the compile server exited with status 7)"
    assert Port.info(server.port) == nil
    assert Compile.close(server) == :ok
  end

  test "a server that cannot start is a stopped one: compiles run in a subprocess",
       %{tmp_dir: sandbox} do
    stopped = %{port: nil, marker: ""}
    assert Compile.close(stopped) == :ok

    assert {:ok, %{status: :ok}} =
             Compile.run(sandbox, server: stopped, cmd: fake([{:ok, []}]), deps_path: "/deps")

    assert_received {:cmd, _elixir, ["-e", _script], _opts}
  end

  # HOL-601: a macro that never returns hung the run, with no limit around it.
  describe "a compile that never ends" do
    setup %{tmp_dir: project} do
      # mix.exs is the first thing the subprocess compiles.
      File.write!(Path.join(project, "mix.exs"), "receive do :never -> :ok end\n")
      :ok
    end

    defp assert_timed_out({:error, error}, project) do
      assert error.message =~ "the sandbox compile did not finish in 1 s and was stopped"
      assert error.message =~ "or the compile is slower than that"
      assert {error.type, error.category, error.retry} == {:infrastructure, "compile", false}
      assert_gone(project)
    end

    # No process is left whose directory is `dir`. An OS process has no monitor, so poll
    # for 10 s.
    defp assert_gone(dir) do
      left = "ls -l /proc/[0-9]*/cwd 2>/dev/null | grep -qF -- '-> #{dir}'"
      gone = "for i in $(seq 100); do #{left} || exit 0; sleep 0.1; done; exit 1"
      assert {_out, 0} = System.cmd("sh", ["-c", gone])
    end

    test "on the server is an error at once: no second compile, no process left",
         %{tmp_dir: project} do
      server = Compile.open(project)
      opts = [server: server, timeout: 1_000, cmd: fake([{:ok, []}])]

      project |> Compile.run(opts) |> assert_timed_out(project)
      refute_received {:cmd, _elixir, _args, _opts}
      assert Port.info(server.port) == nil
      assert Compile.close(server) == :ok
      assert Process.info(self(), :messages) == {:messages, []}
    end

    test "in a subprocess of its own is the same error, no process left",
         %{tmp_dir: project} do
      project |> Compile.run(timeout: 1_000) |> assert_timed_out(project)
      assert Process.info(self(), :messages) == {:messages, []}
    end

    test "and never stops printing is the same error", %{tmp_dir: project} do
      loop = "loop = fn loop -> IO.puts(\"again\") && loop.(loop) end\nloop.(loop)\n"
      File.write!(Path.join(project, "mix.exs"), loop)
      project |> Compile.run(timeout: 1_000) |> assert_timed_out(project)
    end

    test "while reading the compile-time inputs is an error too", %{tmp_dir: project} do
      assert {:error, reason} = Compile.inputs(project, project, timeout: 1_000)
      assert reason =~ "reading the compile-time inputs did not finish in 1 s"
      assert_gone(project)
    end
  end

  test "position/1 keeps a line and column, a line, or nothing" do
    assert Compile.position({4, 2}) == {4, 2}
    assert Compile.position({4, 2, 5, 1}) == {4, 2}
    assert Compile.position(9) == 9
    assert Compile.position(0) == nil
    assert Compile.position(nil) == nil
  end

  describe "the subprocess and its result, exactly (HOL-148)" do
    # A fake whose compile takes `ms`, prints `output` and writes `result`.
    defp slow(result, output, ms) do
      fn _exe, _args, opts ->
        :timer.sleep(ms)
        env = Map.new(opts[:env])
        File.write!(env["JUGGERNAUT_COMPILE_OUT"], :erlang.term_to_binary(result))
        {output, 0}
      end
    end

    test "the subprocess gets its environment, the result file and stderr with stdout",
         %{tmp_dir: sandbox} do
      assert {:ok, _result} =
               Compile.run(sandbox, cmd: fake([{:ok, []}]), preload: ["/a/A", "/b/B"])

      assert_received {:cmd, _elixir, ["-e", _script], opts}
      assert opts[:stderr_to_stdout] == true

      assert opts[:env] == [
               {"MIX_ENV", "test"},
               {"MIX_DEPS_PATH", Juggernaut.Sandbox.deps_dir(sandbox)},
               {"MIX_BUILD_PATH", nil},
               {"MIX_BUILD_ROOT", nil},
               {"MIX_EXS", nil},
               {"JUGGERNAUT_COMPILE_OUT",
                Path.join([sandbox, "_build", "juggernaut_compile.etf"])},
               {"JUGGERNAUT_COMPILE_ARGS", "--no-verification"},
               {"JUGGERNAUT_PRELOAD", "/a/A:/b/B"}
             ]
    end

    test "a result says how long the compile took, in milliseconds", %{tmp_dir: sandbox} do
      assert {:ok, result} = Compile.run(sandbox, cmd: slow({:ok, []}, "", 60))
      assert result.ms >= 60 and result.ms < 30_000
    end

    test "a diagnostic without a message or a severity is an empty error", %{tmp_dir: sandbox} do
      assert {:ok, result} = Compile.run(sandbox, cmd: fake([{:error, [%{file: nil}]}]))
      assert result.diagnostics == [%{file: nil, position: nil, message: "", severity: :error}]
    end

    test "a raise is reported with the message before the output, and its last 40 lines",
         %{tmp_dir: sandbox} do
      raised = Enum.map_join(1..30, "\n", &"raised #{&1}")
      output = Enum.map_join(1..30, "\n", &"output #{&1}")

      for results <- [[{:raised, raised}], [{:raised, "verification off"}, {:raised, raised}]] do
        assert {:error, error} = Compile.run(sandbox, cmd: slow_each(results, output))

        tail =
          (raised <> output) |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n")

        assert error.message == "the sandbox compile raised:\n" <> tail

        assert {error.category, error.retry, error.details} ==
                 {"compile", false, %{phase: "compile"}}
      end
    end

    test "a compile that raises without --no-verification too is not tried a third time",
         %{tmp_dir: sandbox} do
      results = [{:raised, "no verification"}, {:raised, "verification again"}, {:ok, []}]

      assert {:error, %{message: "the sandbox compile raised:\nverification again" <> _}} =
               Compile.run(sandbox, cmd: fake(results))

      assert_received {:cmd, _e, _a, _first}
      assert_received {:cmd, _e, _a, _second}
      refute_received {:cmd, _e, _a, _third}
    end

    test "a result that is not a term, or holds an atom this VM does not know, is no result",
         %{tmp_dir: sandbox} do
      # The same length as the placeholder, so the term stays well formed.
      unknown =
        {:ok, [%{file: nil, severity: :jg_atom_placeholder_x}]}
        |> :erlang.term_to_binary()
        |> String.replace("jg_atom_placeholder_x", "jg_atom_never_known_x")

      for binary <- ["not a term", unknown] do
        cmd = fn _exe, _args, opts ->
          File.write!(Map.new(opts[:env])["JUGGERNAUT_COMPILE_OUT"], binary)
          {"printed\n", 0}
        end

        assert {:error, error} = Compile.run(sandbox, cmd: cmd)
        assert error.message == "the sandbox compile left no result:\nprinted\n"
      end
    end
  end

  # As fake/1, the output `output` each time.
  defp slow_each(results, output) do
    {:ok, agent} = Agent.start_link(fn -> results end)

    fn _exe, _args, opts ->
      result = Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
      File.write!(Map.new(opts[:env])["JUGGERNAUT_COMPILE_OUT"], :erlang.term_to_binary(result))
      {output, 0}
    end
  end

  test "position/1 needs a positive line and an integer column" do
    for position <- [{0, 3}, {-1, 3}, {1, nil}, {nil, 1}, {:a, 1}, {0, 1, 2, 3}, -2, "1"],
        do: assert(Compile.position(position) == nil, inspect(position))

    assert Compile.position({1, 0}) == {1, 0}
    assert Compile.position(1) == 1
  end

  @tag timeout: 120_000
  test "a compile server's output comes back whole and in order, long lines too",
       %{tmp_dir: project} do
    source = tiny_project(project, "talking")
    long = String.duplicate("x", 70_000)

    File.write!(source, """
    defmodule Talking.A do
      IO.puts("line one")
      IO.puts("line two")
      IO.puts(String.duplicate("x", 70_000))
      def f, do: 1
    end
    """)

    server = Compile.open(project)
    assert {:ok, %{status: :ok, output: output}} = Compile.run(project, server: server)
    assert output =~ "line one\nline two\n" <> long <> "\n"
    assert Compile.close(server) == :ok
  end

  @tag timeout: 120_000
  test "a server that exits says so after its output, then the subprocess's output follows",
       %{tmp_dir: project} do
    source = tiny_project(project, "halting_late")

    File.write!(source, """
    defmodule HaltingLate.A do
      IO.puts("before the halt")
      System.halt(7)
    end
    """)

    server = Compile.open(project)
    assert {:error, %{message: message}} = Compile.run(project, server: server)

    assert message =~
             ~r/before the halt\n\(the compile server exited with status 7\)\n.*before the halt/s
  end

  @tag timeout: 120_000
  test "closing a server that exited between compiles takes its exit from the mailbox",
       %{tmp_dir: project} do
    tiny_project(project, "killed")
    server = Compile.open(project)
    {:os_pid, os_pid} = Port.info(server.port, :os_pid)
    port = server.port
    {_out, 0} = System.cmd("kill", ["-9", "#{os_pid}"])
    assert_receive {^port, {:exit_status, _status}} = exited, 30_000
    send(self(), exited)

    assert Compile.close(server) == :ok
    refute_received {^port, _message}
  end
end

# HOL-183: the compile-time inputs of the sandbox's files, for the result cache.
defmodule Juggernaut.Schemata.CompileInputsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Schemata.Compile

  @moduletag :tmp

  defp write!(project, file, content) do
    path = Path.join(project, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  @tag timeout: 120_000
  test "a compiled sandbox gives Mix's graph of its files and their external resources",
       %{tmp_dir: project} do
    write!(project, "mix.exs", """
    defmodule Graphed.MixProject do
      use Mix.Project
      def project, do: [app: :graphed, version: "0.1.0"]
    end
    """)

    write!(project, "data/limit.txt", "10\n")
    write!(project, "lib/a.ex", "defmodule Graphed.A do\n  use Graphed.B\nend\n")
    write!(project, "lib/c.ex", "defmodule Graphed.C do\n  def f, do: %Graphed.D{}\nend\n")
    write!(project, "lib/d.ex", "defmodule Graphed.D do\n  defstruct x: 1\nend\n")

    write!(project, "lib/b.ex", """
    defmodule Graphed.B do
      @external_resource "data/limit.txt"
      @limit "data/limit.txt" |> File.read!() |> String.trim()
      defmacro __using__(_opts), do: quote(do: def(limit, do: unquote(@limit)))
    end
    """)

    assert {:ok, %{status: :ok}} = Compile.run(project)
    root = Path.join(project, "elsewhere")
    assert {:ok, %CompileInputs{} = inputs} = Compile.inputs(project, root)

    assert inputs.graph["lib/a.ex"] == %{"lib/b.ex" => "compile"}
    assert inputs.graph["lib/c.ex"] == %{"lib/d.ex" => "export"}
    assert inputs.externals == %{"lib/b.ex" => ["data/limit.txt"]}
    assert CompileInputs.of(inputs, ["lib/a.ex"]) == {["data/limit.txt", "lib/b.ex"], []}
  end

  # A System.cmd/3 stand-in writing `result` as the subprocess would.
  defp fake(result) do
    parent = self()

    fn exe, args, opts ->
      send(parent, {:cmd, exe, args, opts})
      out = Map.new(opts[:env])["JUGGERNAUT_COMPILE_OUT"]
      if result != :none, do: File.write!(out, :erlang.term_to_binary(result))
      {"inputs output\n", 0}
    end
  end

  test "the subprocess runs in the sandbox, as the compile does", %{tmp_dir: sandbox} do
    json = ~s({"lib/a.ex": {}})
    externals = [{"lib/a.ex", [Path.join(sandbox, "x.txt"), "/elsewhere/y.txt"]}]

    assert {:ok, inputs} =
             Compile.inputs(sandbox, "/root/project",
               cmd: fake({:ok, json, externals}),
               deps_path: "/deps"
             )

    assert inputs.externals == %{"lib/a.ex" => ["x.txt", "../../elsewhere/y.txt"]}
    assert_received {:cmd, _elixir, ["-e", script], opts}
    assert script =~ ~s|["graph", "--format", "json", "--output", json, "--no-compile"]|
    assert opts[:cd] == sandbox
    env = Map.new(opts[:env])
    assert env["MIX_ENV"] == "test"
    assert env["MIX_DEPS_PATH"] == "/deps"
    # Its result is left in the sandbox's build directory, with no compile arguments.
    assert env["JUGGERNAUT_COMPILE_OUT"] ==
             Path.join([sandbox, "_build", "juggernaut_inputs.etf"])

    assert env["JUGGERNAUT_COMPILE_ARGS"] == ""
  end

  test "a subprocess that raises, leaves no result or no graph is an error naming why",
       %{tmp_dir: sandbox} do
    assert {:error, raised} = Compile.inputs(sandbox, "/p", cmd: fake({:raised, "boom"}))
    assert raised == "reading the compile-time inputs raised: boom"

    assert {:error, none} = Compile.inputs(sandbox, "/p", cmd: fake(:none))
    assert none =~ ~r/\Areading the compile-time inputs left no result: .*inputs output/s

    assert {:error, bad} = Compile.inputs(sandbox, "/p", cmd: fake({:ok, "[]", []}))
    assert bad =~ "graph"
  end
end
