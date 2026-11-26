defmodule Juggernaut.Schemata.Compile do
  @moduledoc """
  Compiles the sandbox incrementally with Mix, in a subprocess, and returns Mix's
  diagnostics as data (`DESIGN.md` §10.3, `docs/dependencies/mix-compile.md`).

  The subprocess is `elixir -e <script>` with the sandbox as its working directory,
  `MIX_ENV=test` and `MIX_DEPS_PATH` set to the sandbox's dependency mirror
  (`Juggernaut.Sandbox.deps_dir/1`). The script loads the sandbox's `mix.exs`, turns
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

  Diagnostics come back with paths relative to the sandbox and positions as
  `{line, column}`, a line, or `nil` (no position).
  """

  alias Juggernaut.Error
  alias Juggernaut.Sandbox

  @script """
  out = System.fetch_env!("JUGGERNAUT_COMPILE_OUT")
  args = String.split(System.get_env("JUGGERNAUT_COMPILE_ARGS", ""), " ", trim: true)

  Mix.start()
  Mix.Local.append_archives()
  Mix.Local.append_paths()
  Code.compile_file("mix.exs")

  # Mix's Elixir compiler sets `infer_signatures` from the project's `elixirc_options`
  # (default on), overriding `Code.put_compiler_option/2`, so it goes into the config of
  # the project `mix.exs` just pushed.
  with true <- Map.has_key?(Map.new(Code.compiler_options()), :infer_signatures),
       %{name: name, file: file, config: config} <- Mix.ProjectStack.pop() do
    options = Keyword.put(config[:elixirc_options] || [], :infer_signatures, false)
    :ok = Mix.ProjectStack.push(name, Keyword.put(config, :elixirc_options, options), file)
  end

  result =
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

  File.write!(out, :erlang.term_to_binary(result))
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
  @run_opts NimbleOptions.new!(
              deps_path: [type: :string],
              preload: [type: {:list, :string}],
              cmd: [type: {:fun, 3}]
            )

  @type cmd :: (String.t(), [String.t()], keyword() -> {Collectable.t(), non_neg_integer()})

  @doc """
  Compiles `sandbox`. Options: `:deps_path` (default
  `Juggernaut.Sandbox.deps_dir(sandbox)`), `:preload` (beam paths without `.beam` loaded
  into the compiling VM unless their module already loads; default
  `Juggernaut.Peer.Switch`'s), `:cmd` (a `System.cmd/3`-shaped function, for tests).
  Unknown options raise.
  """
  @spec run(Path.t(), keyword()) :: {:ok, result()} | {:error, Error.t()}
  def run(sandbox, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @run_opts)
    started = System.monotonic_time(:millisecond)

    with {:ok, result} <- attempt(sandbox, true, opts) do
      {:ok, %{result | ms: System.monotonic_time(:millisecond) - started}}
    end
  end

  defp attempt(sandbox, verification_off?, opts) do
    out = Path.join([sandbox, "_build", "juggernaut_compile.etf"])
    File.mkdir_p!(Path.dirname(out))
    _ = File.rm(out)
    cmd = Keyword.get(opts, :cmd, &System.cmd/3)
    args = if verification_off?, do: "--no-verification", else: ""

    {output, _status} =
      cmd.(elixir(), ["-e", @script],
        cd: sandbox,
        stderr_to_stdout: true,
        env: env(sandbox, out, args, opts)
      )

    output = IO.iodata_to_binary(output)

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
           output: output,
           ms: 0
         }}

      _missing ->
        harness("the sandbox compile left no result", output)
    end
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
    ArgumentError -> {:error, :unreadable}
  end

  defp harness(message, output) do
    tail = output |> String.split("\n") |> Enum.take(-40) |> Enum.join("\n")
    {:error, Error.infrastructure("#{message}:\n#{tail}", %{phase: "compile"})}
  end

  defp normalise(diagnostic, sandbox) do
    %{
      file: relative(Map.get(diagnostic, :file), sandbox),
      position: position(Map.get(diagnostic, :position)),
      message: to_string(Map.get(diagnostic, :message, "")),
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
