defmodule Juggernaut.Schemata do
  @moduledoc """
  Metamutant schemata (design notes §10.3, §10.4): every mutant of a run compiled once,
  each turned on by its switch (`Juggernaut.Peer.Switch`).

  `build/3` renders one metamutant per file with mutants (`Juggernaut.Schemata.Unit`),
  syncs the sandbox with them (`Juggernaut.Sandbox`), compiles it
  (`Juggernaut.Schemata.Compile`) and, while the compile fails in mutants, takes the
  poisoned ones out (`Juggernaut.Schemata.Poison`) and compiles again. Files without
  mutants are mirrored as written. Switch `0` runs every file as written.

  The result lists the switched mutants, the mutants that cannot run (status
  `compile_error`, or `unproven` when the compile budget ran out before they were
  proven, with the reason), each site's switches (keyed by the first, the
  number a probe hit records) and the compiles it took.
  """

  alias Juggernaut.Error
  alias Juggernaut.Mutant
  alias Juggernaut.Sandbox
  alias Juggernaut.Schemata.Bisect
  alias Juggernaut.Schemata.Compile
  alias Juggernaut.Schemata.Poison
  alias Juggernaut.Schemata.Unit

  @rounds 5
  @bisect 32
  @bisect_file 128
  @block 64

  @build_opts NimbleOptions.new!(
                sandbox: [type: :string],
                paths: [type: {:list, :string}],
                deps_path: [type: :string],
                rounds: [type: :pos_integer, default: @rounds],
                bisect: [type: :pos_integer, default: @bisect],
                bisect_file: [type: :pos_integer, default: @bisect_file],
                compile: [type: {:fun, 2}],
                build_key: [type: {:or, [:string, nil]}]
              )

  @type input :: %{file: String.t(), source: String.t(), mutants: [Mutant.t()]}
  @type result :: %{
          mutants: [Mutant.t()],
          excluded: [%{mutant: Mutant.t(), status: Unit.excluded_status(), reason: String.t()}],
          sites: %{pos_integer() => [pos_integer()]},
          files: [String.t()],
          compiles: [
            %{status: atom(), ms: non_neg_integer(), verification?: boolean(), output: String.t()}
          ],
          written: [String.t()],
          overrides: %{String.t() => String.t()}
        }

  @doc """
  The rendered units of `inputs`: each file gets a block of switches, in input order,
  starting at 1, with room to grow: a multiple of 64 above its mutants, so one more
  mutant in a file seldom renumbers the files after it, which Mix would then compile again
  (HOL-601). Files are classified and rendered a scheduler each at once; only the blocks
  are assigned in order.
  """
  @spec units([input()]) :: [Unit.t()]
  def units(inputs) do
    inputs
    |> parallel(&Unit.new(&1.file, &1.source, &1.mutants, 1))
    |> Enum.map_reduce(1, fn unit, base -> {%{unit | base: base}, base + block(unit.size)} end)
    |> elem(0)
    |> parallel(&Unit.render/1)
  end

  defp block(size), do: (div(size, @block) + 1) * @block

  defp parallel(items, fun) do
    items
    |> Task.async_stream(fun, timeout: :infinity)
    |> Enum.map(fn {:ok, value} -> value end)
  end

  @doc """
  Builds and compiles the metamutants of `inputs` in the sandbox of the project at
  `root`. Options: `:sandbox`, `:paths` (as `Juggernaut.Sandbox.sync/2`), `:deps_path`
  (the project's dependencies, default `<root>/deps`, mirrored once per build into
  `Juggernaut.Sandbox.deps_dir/1`, which the compile uses, so the project's own are only
  read), `:rounds` (poison rounds per file, default 5), `:bisect` (compiles per function
  when a file's poison is bisected, default 32), `:bisect_file` (the cap on those
  compiles for the whole file, default 128), `:compile` (a `Compile.run/2`-shaped
  function, for tests; by default the build's compiles share one compile server,
  `Juggernaut.Schemata.Compile.open/2`) and `:build_key` (a string or nil, the default:
  see `Juggernaut.Sandbox.stale_build?/2`; when it differs from the one the sandbox was
  last built under, the first compile is forced, and once the build succeeds it is
  kept). Unknown options raise.
  """
  @spec build(Path.t(), [input()], keyword()) :: {:ok, result()} | {:error, Error.t()}
  def build(root, inputs, opts \\ []) do
    opts = NimbleOptions.validate!(opts, @build_opts)
    deps = Keyword.get_lazy(opts, :deps_path, fn -> Path.join(Path.expand(root), "deps") end)
    sandbox = Keyword.get(opts, :sandbox, Sandbox.dir(root))

    key = opts[:build_key]

    with {:ok, _report} <- Sandbox.sync_deps(deps, sandbox) do
      _ = Sandbox.ensure_build_format(sandbox)

      opts =
        Keyword.merge(opts,
          deps_path: Sandbox.deps_dir(sandbox),
          force: Sandbox.stale_build?(sandbox, key)
        )

      with {:ok, result} <-
             with_compile(
               opts,
               sandbox,
               &loop(units(inputs), root, &1, %{compiles: [], written: []})
             ) do
        :ok = Sandbox.put_build_key(sandbox, key)
        {:ok, result}
      end
    end
  end

  # Without a `:compile` given, the build's compiles share one compile server.
  defp with_compile(opts, sandbox, fun) do
    if Keyword.has_key?(opts, :compile) do
      fun.(opts)
    else
      server = Compile.open(sandbox, deps_path: opts[:deps_path])

      try do
        fun.(Keyword.put(opts, :compile, &Compile.run(&1, [{:server, server} | &2])))
      after
        Compile.close(server)
      end
    end
  end

  defp loop(units, root, opts, log) do
    sync_opts = [overrides: overrides(units)] ++ Keyword.take(opts, [:sandbox, :paths])
    sandbox = Keyword.get(opts, :sandbox, Sandbox.dir(root))
    compile = Keyword.get(opts, :compile, &Compile.run/2)

    with {:ok, report} <- Sandbox.sync(root, sync_opts),
         {:ok, compiled} <- compile.(sandbox, deps_path: opts[:deps_path], force: opts[:force]) do
      log = %{
        compiles: log.compiles ++ [Map.take(compiled, [:status, :ms, :verification?, :output])],
        written: Enum.uniq(log.written ++ report.written)
      }

      # Only the first compile of a build is forced: the later ones follow its build.
      # juggernaut:ignore[map_keyword] build/3 always sets :force, so to replace it is to put it
      next(compiled, units, root, Keyword.put(opts, :force, false), log)
    end
  end

  defp overrides(units),
    do: for(unit <- units, Unit.metamutant?(unit), into: %{}, do: {unit.file, unit.rendered})

  defp next(compiled, units, root, opts, log) do
    errors = if compiled.status == :error, do: Compile.errors(compiled), else: []

    cond do
      compiled.status == :error and errors == [] ->
        {:error,
         Error.infrastructure(
           "the sandbox compile failed without an error diagnostic:\n" <> compiled.output,
           %{category: "compile", retry: false}
         )}

      errors == [] and not Enum.any?(units, &Bisect.active?/1) ->
        {:ok, result(units, log)}

      true ->
        with {:ok, units} <- Poison.isolate(units, errors, opts[:rounds], budget(opts)) do
          units |> Enum.map(&render_stale/1) |> loop(root, opts, log)
        end
    end
  end

  # Only a unit that poison isolation changed is rendered again.
  defp render_stale(%Unit{rendered: nil} = unit), do: Unit.render(unit)
  defp render_stale(unit), do: unit

  defp budget(opts), do: %{function: opts[:bisect], file: opts[:bisect_file]}

  defp result(units, log) do
    excluded =
      for unit <- units,
          {_key, excluded} <- Enum.sort(unit.excluded),
          do: excluded

    %{
      mutants: Enum.flat_map(units, &Unit.switched/1),
      excluded: excluded,
      sites: units |> Enum.map(& &1.sites) |> Enum.reduce(%{}, &Map.merge/2),
      files: for(unit <- units, Unit.metamutant?(unit), do: unit.file),
      compiles: log.compiles,
      written: log.written,
      # What the last sync wrote for each metamutant file: a restore writes the same.
      overrides: overrides(units)
    }
  end
end
