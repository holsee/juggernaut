defmodule Juggernaut.Schemata.Compile do
  @moduledoc """
  Compiles the sandbox incrementally with Mix, in a subprocess, and returns Mix's
  diagnostics as data (design notes §10.3, `docs/dependencies/mix-compile.md`).

  The subprocess is `elixir -e <script>` with the sandbox as its working directory,
  `MIX_ENV=test` and `MIX_DEPS_PATH` set to the sandbox's dependency mirror
  (`Juggernaut.Sandbox.deps_dir/1`). The script loads the sandbox's `mix.exs` and the
  project config (`loadconfig`, as the `mix` command line does before any task, so code
  that reads the config while it compiles sees the project's values), turns
  type inference off in the project's `elixirc_options` (`infer_signatures: false`,
  when `Code.compiler_options/0` has the option; Mix's compiler sets the option from
  there, so `Code.put_compiler_option/2` is not enough), runs `loadpaths`, loads
  `Juggernaut.Peer.Switch` from Juggernaut's own beam when the project does not provide
  it (code run at compile time can reach a metamutant), and runs the compile task itself,
  `Mix.Tasks.Compile.run(["--no-verification", "--return-errors"])`, then writes
  `{status, diagnostics}` as an external term to a file. A project alias of `compile` is
  not run: `Mix.Task.run("compile")` would return the alias's result instead of the
  diagnostics, and an alias's extra steps are not needed to run tests. A compile that
  raises with `--no-verification` is run once more without it, and the result says so. A
  subprocess that leaves no result is an infrastructure error carrying the end of its
  output.

  A build compiles the sandbox many times (poison isolation compiles again after each
  failure), and starting the VM, loading `mix.exs` and `loadpaths` cost more than an
  incremental compile of one changed file. A compile server (`open/2`) is one such
  subprocess kept for the build: it sets the project up on its first compile and, for
  each later one, re-enables the compile tasks as IEx's `recompile` does and runs the
  compile task again. `run/2` with `:server` compiles there; a server that has stopped
  (its VM exited) is never used again, and that compile and the later ones run in a
  subprocess of their own, as without a server.

  Diagnostics come back with paths relative to the sandbox and positions as
  `{line, column}`, a line, or `nil` (no position).
  """

  alias Juggernaut.Cache.CompileInputs
  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Sandbox

  # The project's set-up and the compile, shared by the one-shot script and the server.
  @prelude """
  setup = fn ->
    Mix.start()
    Mix.Local.append_archives()
    Mix.Local.append_paths()
    Code.compile_file("mix.exs")
    # What the mix command line does before any task: the project's config/config.exs.
    # Without it, code that reads the config while it compiles (Phoenix's `~p` reads
    # `sort_verified_routes_query_params`) compiles the defaults.
    Mix.Task.run("loadconfig")

    # Mix's Elixir compiler sets `infer_signatures` from the project's `elixirc_options`
    # (default on), overriding `Code.put_compiler_option/2`, so it goes into the config of
    # the project `mix.exs` just pushed.
    with true <- Map.has_key?(Map.new(Code.compiler_options()), :infer_signatures),
         %{name: name, file: file, config: config} <- Mix.ProjectStack.pop() do
      options = Keyword.put(config[:elixirc_options] || [], :infer_signatures, false)
      :ok = Mix.ProjectStack.push(name, Keyword.put(config, :elixirc_options, options), file)
    end
  end

  compile = fn args ->
    try do
      Mix.Task.run("loadpaths", [])

      for beam <- String.split(System.get_env("JUGGERNAUT_PRELOAD", ""), ":", trim: true),
          module = beam |> Path.basename() |> String.to_atom(),
          not Code.ensure_loaded?(module),
          File.regular?(beam <> ".beam"),
          do: {:module, ^module} = :code.load_abs(String.to_charlist(beam))

      # The task itself, not `Mix.Task.run("compile")`: a project alias of `compile`
      # would return the alias's result instead of the diagnostics.
      {status, diagnostics} = Mix.Tasks.Compile.run(args ++ ["--return-errors"])
      keep = [:file, :position, :message, :severity]
      {status, Enum.map(diagnostics, &Map.take(Map.from_struct(&1), keep))}
    rescue
      error -> {:raised, Exception.format(:error, error, __STACKTRACE__)}
    catch
      kind, reason -> {:raised, Exception.format(kind, reason, __STACKTRACE__)}
    end
  end
  """

  @script @prelude <>
            """
            out = System.fetch_env!("JUGGERNAUT_COMPILE_OUT")
            args = String.split(System.get_env("JUGGERNAUT_COMPILE_ARGS", ""), " ", trim: true)
            setup.()
            File.write!(out, :erlang.term_to_binary(compile.(args)))
            """

  # The compile-time inputs (`inputs/3`): Mix's graph of the files, as JSON, and each
  # compiled module's source with its external resources, read from the beams. Paths are
  # from the sandbox where they are inside it.
  @inputs @prelude <>
            """
            out = System.fetch_env!("JUGGERNAUT_COMPILE_OUT")

            local = fn path ->
              path = Path.expand(path)
              cwd = File.cwd!()
              if String.starts_with?(path, cwd <> "/"), do: Path.relative_to(path, cwd), else: path
            end

            result =
              try do
                setup.()
                Mix.Task.run("loadpaths", [])
                json = out <> ".json"
                File.rm(json)
                args = ["graph", "--format", "json", "--output", json, "--no-compile"]
                Mix.Task.run("xref", args ++ ["--no-deps-check"])

                externals =
                  for beam <- Path.wildcard(Path.join(Mix.Project.compile_path(), "*.beam")),
                      {:ok, {_module, chunks}} <-
                        [:beam_lib.chunks(String.to_charlist(beam), [:attributes, :compile_info])],
                      source = Keyword.get(chunks[:compile_info], :source),
                      resources = List.flatten(Keyword.get_values(chunks[:attributes], :external_resource)),
                      source != nil and resources != [],
                      do: {local.(List.to_string(source)), Enum.map(resources, &local.(to_string(&1)))}

                {:ok, File.read!(json), externals}
              rescue
                error -> {:raised, Exception.format(:error, error, __STACKTRACE__)}
              catch
                kind, reason -> {:raised, Exception.format(kind, reason, __STACKTRACE__)}
              end

            File.write!(out, :erlang.term_to_binary(result))
            """

  # One request per line on stdin, `out<TAB>args`; each answered by writing the result to
  # `out` and printing the marker on a line of its own. The project is set up on the
  # first request (the sandbox may be empty when the server starts); later requests
  # re-enable the compile tasks, as IEx's `recompile` does, since Mix runs a task once
  # per VM. End of input stops the server.
  @server @prelude <>
            """
            marker = System.fetch_env!("JUGGERNAUT_COMPILE_MARKER")

            reenable = fn ->
              config = Mix.Project.config()
              Mix.Task.Compiler.reenable(config[:compilers] || Mix.compilers())
              Mix.Task.reenable("compile.protocols")
            end

            serve = fn serve, ready? ->
              case IO.read(:stdio, :line) do
                line when is_binary(line) ->
                  [out, args] = line |> String.trim_trailing("\\n") |> String.split("\\t")
                  if ready?, do: reenable.(), else: setup.()
                  result = compile.(String.split(args, " ", trim: true))
                  File.write!(out, :erlang.term_to_binary(result))
                  IO.write("\\n" <> marker <> "\\n")
                  serve.(serve, true)

                _eof ->
                  :ok
              end
            end

            serve.(serve, false)
            """

  @type diagnostic :: %{
          file: String.t(),
          position: {pos_integer(), pos_integer()} | pos_integer() | nil,
          message: String.t(),
          severity: atom()
        }
  @type result :: %{
          status: :ok | :noop | :error,
          diagnostics: [diagnostic()],
          verification?: boolean(),
          output: String.t(),
          ms: non_neg_integer()
        }
  @typedoc "A compile server (`open/2`): one subprocess kept for a build's compiles."
  @type server :: %{port: port() | nil, marker: String.t()}

  @run_opts NimbleOptions.new!(
              deps_path: [type: :string],
              preload: [type: {:list, :string}],
              server: [type: :map],
              cmd: [type: {:fun, 3}],
              force: [type: :boolean, default: false]
            )
  @inputs_opts NimbleOptions.new!(
                 deps_path: [type: :string],
                 cmd: [type: {:fun, 3}]
               )
  @open_opts NimbleOptions.new!(
               deps_path: [type: :string],
               preload: [type: {:list, :string}]
             )

  @type cmd :: (String.t(), [String.t()], keyword() -> {Collectable.t(), non_neg_integer()})

  @doc """
  Compiles `sandbox`. Options: `:deps_path` (default
  `Juggernaut.Sandbox.deps_dir(sandbox)`), `:preload` (beam paths without `.beam` loaded
  into the compiling VM unless their module already loads; default
  `Juggernaut.Peer.Switch`'s), `:server` (a compile server from `open/2`, which then
  compiles, with the options it was opened with), `:force` (default false: recompile
  every module of the project, as `mix compile --force` does, not its dependencies) and
  `:cmd` (a `System.cmd/3`-shaped function, for tests). Unknown options raise.
  """
  @spec run(Path.t(), keyword()) :: {:ok, result()} | {:error, Error.t()}
  def run(sandbox, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @run_opts)
    started = System.monotonic_time(:millisecond)

    with {:ok, result} <- attempt(sandbox, true, opts) do
      # juggernaut:ignore[map_keyword] attempt/3 gives no ms, so put and put_new are one
      {:ok, Map.put(result, :ms, System.monotonic_time(:millisecond) - started)}
    end
  end

  @doc """
  The compile-time inputs of the files of the compiled `sandbox`, as the project at
  `root` names them (`Juggernaut.Cache.CompileInputs`, HOL-183): Mix's graph of the
  files (`mix xref graph --format json`, with no compile) and the external resources of
  each compiled module, from its beam. Run in a subprocess, as `run/2` without a server
  is, with the same `:deps_path` and `:cmd` options. `{:error, reason}` when it raises,
  leaves no result or gives no graph.
  """
  @spec inputs(Path.t(), Path.t(), keyword()) :: {:ok, CompileInputs.t()} | {:error, String.t()}
  def inputs(sandbox, root, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @inputs_opts)
    out = Path.join([sandbox, "_build", "juggernaut_inputs.etf"])

    # juggernaut:ignore[string] the guard's label, named only for a path that leaves the sandbox, which out never does
    guard = [root: sandbox, caller: "the sandbox compile"]
    :ok = FileGuard.mkdir_p(Path.dirname(out), guard)
    _ = FileGuard.rm(out, guard)
    output = one_shot(sandbox, out, "", opts, @inputs)

    case read(out) do
      {:ok, {:ok, json, externals}} ->
        externals =
          externals
          |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
          |> Map.new(fn {source, lists} ->
            {source,
             lists |> Enum.concat() |> Enum.map(&CompileInputs.relative(&1, sandbox, root))}
          end)

        CompileInputs.from_xref(json, externals)

      {:ok, {:raised, message}} ->
        {:error, "reading the compile-time inputs raised: " <> message}

      _missing ->
        {:error, "reading the compile-time inputs left no result: " <> last_lines(output)}
    end
  end

  @doc """
  Starts a compile server for `sandbox` (created if missing): an `elixir` subprocess that
  compiles it on each `run/2` given `server: server`, until `close/1`. Options as
  `run/2`'s `:deps_path` and `:preload`. A server that cannot start is returned stopped,
  so every compile runs in a subprocess of its own.
  """
  @spec open(Path.t(), keyword()) :: server()
  def open(sandbox, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @open_opts)
    :ok = FileGuard.mkdir_p(sandbox, root: sandbox, caller: "the sandbox compile")
    # juggernaut:ignore[integer, string, operand_swap] any marker the compile cannot print works
    marker = "JUGGERNAUT_COMPILED_" <> Base.encode16(:crypto.strong_rand_bytes(8))
    env = [{"JUGGERNAUT_COMPILE_MARKER", marker} | env(sandbox, nil, nil, opts)]

    port =
      Port.open({:spawn_executable, elixir()}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        # juggernaut:ignore[integer] the length only splits long lines into chunks await joins
        {:line, 65_536},
        {:args, ["-e", @server]},
        {:cd, sandbox},
        {:env, Enum.map(env, &port_env/1)}
      ])

    %{port: port, marker: marker}
  rescue
    ErlangError -> %{port: nil, marker: ""}
  end

  @doc "Stops a compile server (its VM exits at the end of its input)."
  @spec close(server()) :: :ok
  # A server that could not start has no port: nil names no port to Port.info/1 either.
  def close(%{port: port}) do
    # juggernaut:ignore[if_condition] closing a port that is gone raises, which is answered alike
    if Port.info(port), do: Port.close(port)
    flush(port)
  rescue
    ArgumentError -> flush(port)
  end

  # A server that exited between compiles left its exit status in the mailbox.
  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      # juggernaut:ignore[integer] a message already in the mailbox is there at 0 ms or 1
      0 -> :ok
    end
  end

  defp attempt(sandbox, verification_off?, opts) do
    out = Path.join([sandbox, "_build", "juggernaut_compile.etf"])
    guard = [root: sandbox, caller: "the sandbox compile"]
    :ok = FileGuard.mkdir_p(Path.dirname(out), guard)
    _ = FileGuard.rm(out, guard)
    args = Enum.join(compile_args(verification_off?, opts[:force]), " ")
    output = exec(sandbox, out, args, opts)

    case read(out) do
      {:ok, {:raised, message}} when verification_off? ->
        if String.contains?(message, "verification"),
          do: attempt(sandbox, false, opts),
          else: harness("the sandbox compile raised", message <> output)

      {:ok, {:raised, message}} ->
        harness("the sandbox compile raised", message <> output)

      {:ok, {status, diagnostics}} when status in [:ok, :noop, :error] ->
        {:ok,
         %{
           status: status,
           diagnostics: Enum.map(diagnostics, &normalise(&1, sandbox)),
           verification?: not verification_off?,
           output: output
         }}

      _missing ->
        harness("the sandbox compile left no result", output)
    end
  end

  # `--force` recompiles every module of the project, as `mix compile --force` does, not
  # its dependencies.
  defp compile_args(verification_off?, force?),
    do:
      if(verification_off?, do: ["--no-verification"], else: []) ++
        if(force?, do: ["--force"], else: [])

  # On the server when one is given and still running, else in a subprocess of its own
  # (after the output of a server that stopped on this compile).
  defp exec(sandbox, out, args, opts) do
    case serve(opts[:server], out, args) do
      {:ok, output} ->
        output

      {:stopped, output} ->
        output <> one_shot(sandbox, out, args, opts)
    end
  end

  # A server that could not start has no port: Port.info(nil) is nil, as for one that exited.
  defp serve(%{port: port, marker: marker}, out, args) do
    if Port.info(port) do
      true = Port.command(port, [out, ?\t, args, ?\n])
      await(port, marker, [])
    else
      {:stopped, ""}
    end
  end

  defp serve(_none, _out, _args), do: {:stopped, ""}

  defp await(port, marker, acc) do
    receive do
      {^port, {:data, {:eol, ^marker}}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {^port, {:data, {:eol, line}}} ->
        await(port, marker, ["\n", line | acc])

      {^port, {:data, {:noeol, chunk}}} ->
        await(port, marker, [chunk | acc])

      {^port, {:exit_status, status}} ->
        output = acc |> Enum.reverse() |> IO.iodata_to_binary()
        {:stopped, output <> "(the compile server exited with status #{status})\n"}
    end
  end

  defp one_shot(sandbox, out, args, opts, script \\ @script) do
    cmd = Keyword.get(opts, :cmd, &System.cmd/3)

    {output, _status} =
      cmd.(elixir(), ["-e", script],
        cd: sandbox,
        stderr_to_stdout: true,
        env: env(sandbox, out, args, opts)
      )

    IO.iodata_to_binary(output)
  end

  defp elixir, do: System.find_executable("elixir") || "elixir"

  defp env(sandbox, out, args, opts) do
    [
      {"MIX_ENV", "test"},
      {"MIX_DEPS_PATH", Keyword.get_lazy(opts, :deps_path, fn -> Sandbox.deps_dir(sandbox) end)},
      {"MIX_BUILD_PATH", nil},
      {"MIX_BUILD_ROOT", nil},
      {"MIX_EXS", nil},
      {"JUGGERNAUT_COMPILE_OUT", out},
      {"JUGGERNAUT_COMPILE_ARGS", args},
      {"JUGGERNAUT_PRELOAD", Enum.join(Keyword.get(opts, :preload, switch_beam()), ":")}
    ]
  end

  # A port's environment: charlists, and `false` to unset.
  defp port_env({name, nil}), do: {String.to_charlist(name), false}
  defp port_env({name, value}), do: {String.to_charlist(name), String.to_charlist(value)}

  # Code that runs at compile time (a module attribute, a macro, a template) can reach a
  # metamutant, which calls the switch: its module must be loaded in the compiling VM
  # even when the project has no Juggernaut dependency. Mix prunes the code path when it
  # loads the project, so the module is loaded after that, unless the project's own copy
  # already loads. The beam is found in the application's ebin, not through
  # `:code.which/1`, which names no file for a cover-compiled module.
  defp switch_beam,
    do: [Application.app_dir(:juggernaut, ["ebin", Atom.to_string(Juggernaut.Peer.Switch)])]

  defp read(path) do
    with {:ok, binary} <- File.read(path) do
      {:ok, :erlang.binary_to_term(binary, [:safe])}
    end
  rescue
    # juggernaut:ignore[atom, convention, return_value, tuple] attempt/3 takes any other value alike
    ArgumentError -> {:error, :unreadable}
  end

  defp harness(message, output) do
    {:error,
     Error.infrastructure("#{message}:\n#{last_lines(output)}", %{
       category: "compile",
       retry: false,
       phase: "compile"
     })}
  end

  defp last_lines(output), do: output |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n")

  defp normalise(diagnostic, sandbox) do
    %{
      file: relative(Map.get(diagnostic, :file), sandbox),
      position: position(Map.get(diagnostic, :position)),
      # A diagnostic without a message has an empty one: to_string(nil) is "".
      message: to_string(Map.get(diagnostic, :message)),
      severity: Map.get(diagnostic, :severity, :error)
    }
  end

  defp relative(nil, _sandbox), do: nil
  defp relative(file, sandbox), do: file |> to_string() |> Path.relative_to(sandbox)

  @doc "A diagnostic position as `{line, column}`, a line, or `nil`."
  @spec position(term()) :: {pos_integer(), pos_integer()} | pos_integer() | nil
  def position({line, column}) when is_integer(line) and line > 0 and is_integer(column),
    do: {line, column}

  def position({line, column, _end_line, _end_column}), do: position({line, column})
  def position(line) when is_integer(line) and line > 0, do: line
  def position(_other), do: nil

  @doc "The error diagnostics of a result."
  @spec errors(result()) :: [diagnostic()]
  def errors(%{diagnostics: diagnostics}), do: Enum.filter(diagnostics, &(&1.severity == :error))
end
