defmodule Juggernaut.Cache.CompileInputs do
  @moduledoc """
  The compile-time inputs of the files a cached result rests on (design notes §7.3,
  HOL-183): the files whose change can change what those files compile to, which no
  function hash covers.

  A footprint hashes the functions a job ran, from their own source. Code another file
  compiles into them is not run from that file: a struct's defaults (`%B{}` expands to
  B's defaults where it is written), a macro's body, a module attribute computed by a
  call to another module (`@limit B.limit()`), what a `use` injects, and a file read
  while compiling (`@external_resource`). This module finds those files, as Mix decides
  what to recompile, from a graph of the files' dependencies:

    * a `compile` dependency on B (a macro, `use`, a call in the module body) counts with
      every file B reaches by any dependency, since B's code, and what it calls, runs
      while the file compiles (Mix's "compile-connected" files);
    * an `export` dependency on B (a struct, an import) counts with B's own compile-time
      inputs, not with what B calls at run time: only B's definition is compiled in;
    * a `runtime` dependency does not count: the footprint hashes what runs.

  The external resources of the file and of each of those files count too.

  The graph of the project's own files is Mix's (`mix xref graph --format json`, since
  Elixir 1.19); the test files, which Mix does not compile, have theirs traced as they
  load in a worker (`Juggernaut.Peer.CompileTrace`). `merge/2` joins them.
  """

  @type file :: String.t()
  @type kind :: String.t()
  @type graph :: %{file() => %{file() => kind()}}
  @type t :: %__MODULE__{graph: graph(), externals: %{file() => [file()]}}

  defstruct graph: %{}, externals: %{}

  @kinds ["compile", "export", "runtime"]

  @doc """
  The inputs of `graph` (file → the files it depends on, each with its kind: `"compile"`,
  `"export"` or `"runtime"`) and `externals` (file → the external resources of its
  modules).
  """
  @spec new(graph(), %{file() => [file()]}) :: t()
  def new(graph, externals), do: %__MODULE__{graph: graph, externals: externals}

  @doc "`a` and `b` joined: their graphs and external resources, by file."
  @spec merge(t(), t()) :: t()
  def merge(%__MODULE__{} = a, %__MODULE__{} = b),
    do: %__MODULE__{
      graph: Map.merge(a.graph, b.graph),
      externals: Map.merge(a.externals, b.externals)
    }

  @doc """
  The inputs from the JSON of `mix xref graph --format json` (a map of file to a map of
  file to kind) and `externals`, or `{:error, reason}` when the JSON is not such a map.
  """
  @spec from_xref(String.t(), %{file() => [file()]}) :: {:ok, t()} | {:error, String.t()}
  def from_xref(json, externals) do
    with {:ok, %{} = graph} <- Jason.decode(json),
         true <- Enum.all?(graph, &edges?/1) do
      {:ok, new(graph, externals)}
    else
      _other -> {:error, "mix xref graph gave no graph of files"}
    end
  end

  # A JSON object's keys are strings, so only the kinds need checking.
  defp edges?({_file, %{} = edges}), do: Enum.all?(edges, fn {_to, kind} -> kind in @kinds end)

  defp edges?(_other), do: false

  @doc """
  The compile-time inputs of `files` (see the module doc), sorted: the files their
  compiled code depends on and the external resources of `files` and of those.
  """
  @spec of(t(), [file()]) :: [file()]
  def of(%__MODULE__{} = t, files) do
    connected =
      files |> Enum.reduce(%{}, &Map.merge(compile_time(t.graph, &1, %{}), &2)) |> Map.keys()

    resources =
      for file <- Enum.concat(files, connected),
          resource <- Map.get(t.externals, file, []),
          do: resource

    connected |> Enum.concat(resources) |> Enum.uniq() |> Enum.sort()
  end

  # The files `file`'s compiled code depends on, as the keys of a map: through each
  # `compile` edge, everything the target reaches; through each `export` edge, the target
  # and its own compile-time inputs. `seen` ends export cycles. Plain maps, not
  # `MapSet`s: Dialyzer reads a `MapSet` carried through the recursion as an opaque
  # mismatch.
  defp compile_time(graph, file, seen) do
    # juggernaut:ignore[boolean, map_keyword] a set: only its keys are read, and file is not in it yet
    seen = Map.put(seen, file, true)

    graph
    |> Map.get(file, %{})
    |> Enum.reduce(%{}, fn
      {to, "compile"}, acc ->
        Map.merge(acc, reach(graph, [to], %{}))

      {to, "export"}, acc ->
        # juggernaut:ignore[boolean, map_keyword] a set: only its keys are read
        acc = Map.put(acc, to, true)

        if Map.has_key?(seen, to),
          do: acc,
          else: Map.merge(acc, compile_time(graph, to, seen))

      {_to, "runtime"}, acc ->
        acc
    end)
  end

  # Every file reachable from `stack` by any edge, the files of `stack` included, as the
  # keys of a map.
  defp reach(_graph, [], seen), do: seen

  defp reach(graph, [file | rest], seen) do
    if Map.has_key?(seen, file),
      do: reach(graph, rest, seen),
      # juggernaut:ignore[boolean, map_keyword, operand_swap] a set, walked in any order
      # only which files are reached counts
      else: reach(graph, Map.keys(Map.get(graph, file, %{})) ++ rest, Map.put(seen, file, true))
  end

  @doc """
  A path a compile in the `sandbox` named, as the project at `root` names it: a relative
  path (already from the sandbox) as it is, one inside the sandbox from it, and any other
  from `root` (`../shared/x.json`).
  """
  @spec relative(Path.t(), Path.t(), Path.t()) :: file()
  def relative(path, sandbox, root) do
    case Path.type(path) do
      :relative ->
        path

      _absolute ->
        expanded = Path.expand(path)
        sandbox = Path.expand(sandbox)

        if String.starts_with?(expanded, sandbox <> "/"),
          do: Path.relative_to(expanded, sandbox),
          else: Path.relative_to(expanded, Path.expand(root), force: true)
    end
  end
end
