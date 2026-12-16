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
    * an `export` dependency on B (a struct, an import) counts B's exports only (its
      modules' contexts, where a struct is defined, and its functions' names, not their
      bodies), with B's own compile-time inputs, not with what B calls at run time: only
      B's definition is compiled in;
    * a `doctest` dependency on B (`doctest B` in a test file, which builds tests from B's
      docs as it compiles) counts B's file whole, with B's own compile-time inputs, not
      with what B calls at run time: B's code does not run then, and what the doctests
      run is in the footprint;
    * a `runtime` dependency does not count: the footprint hashes what runs.

  The external resources of the file and of each of those files count too. For a test
  file, so do the names of all the files in the directory of each of them inside the
  project (`listed/1`): a document added there may be one it doctests
  (`for f <- Path.wildcard("docs/*.md"), do: doctest_file(f)`), which is in no input of the
  run before.

  The graph of the project's own files is Mix's (`mix xref graph --format json`, since
  Elixir 1.19); the test files, which Mix does not compile, have theirs traced as they
  load in a worker (`Juggernaut.Peer.CompileTrace`). `merge/2` joins them.
  """

  @type file :: String.t()
  @type kind :: String.t()
  @type graph :: %{file() => %{file() => kind()}}
  @type t :: %__MODULE__{graph: graph(), externals: %{file() => [file()]}}

  defstruct graph: %{}, externals: %{}

  @kinds ["compile", "doctest", "export", "runtime"]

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
  The compile-time inputs of `files` (see the module doc), as `{whole, exports}`, each
  sorted, no file in both:

    * `whole`, the files whose every change counts: those a `compile` dependency reaches,
      and the external resources of `files` and of every file they depend on;
    * `exports`, the files only an `export` dependency reaches, whose exports alone count
      (`Juggernaut.Cache.Footprint`: each module's context, where its struct and its
      attributes are, and the names of its functions), as Mix recompiles a file on an
      export dependency only when the target's exports change, not on an edit in a
      function body (review: an edit to one function of `error.ex` brought down every
      entry whose files build its struct).
  """
  @spec of(t(), [file()]) :: {[file()], [file()]}
  def of(%__MODULE__{} = t, files) do
    connected = Enum.reduce(files, %{}, &union(compile_time(t.graph, &1, %{}), &2))

    resources =
      for file <- Enum.concat(files, Map.keys(connected)),
          resource <- Map.get(t.externals, file, []),
          do: resource

    whole = Enum.concat(for({file, :whole} <- connected, do: file), resources)
    exports = for {file, :exports} <- connected, file not in whole, do: file
    {whole |> Enum.uniq() |> Enum.sort(), Enum.sort(exports)}
  end

  # Two sets of files by kind: a file in both is `:whole` in either.
  defp union(a, b), do: Map.merge(a, b, fn _file, k1, k2 -> if k1 == k2, do: k1, else: :whole end)

  # The files `file`'s compiled code depends on, by kind (`of/2`): through each `compile`
  # edge, everything the target reaches, whole; through each `doctest` edge, the target
  # whole and its own compile-time inputs; through each `export` edge, the target's
  # exports and its own compile-time inputs. `seen` ends export cycles. Plain maps, not
  # `MapSet`s: Dialyzer reads a `MapSet` carried through the recursion as an opaque
  # mismatch.
  defp compile_time(graph, file, seen) do
    # juggernaut:ignore[boolean, map_keyword] a set: only its keys are read, and file is not in it yet
    seen = Map.put(seen, file, true)

    graph
    |> Map.get(file, %{})
    |> Enum.reduce(%{}, fn
      {to, "compile"}, acc ->
        union(acc, Map.new(Map.keys(reach(graph, [to], %{})), &{&1, :whole}))

      {to, "doctest"}, acc ->
        acc = union(acc, %{to => :whole})

        if Map.has_key?(seen, to),
          do: acc,
          else: union(acc, compile_time(graph, to, seen))

      {to, "export"}, acc ->
        acc = union(acc, %{to => :exports})

        if Map.has_key?(seen, to),
          do: acc,
          else: union(acc, compile_time(graph, to, seen))

      {_to, "runtime"}, acc ->
        acc
    end)
  end

  @doc """
  `externals`, the files a test file read as it compiled (named from the root), with the
  directory of each as a listing (`"docs/*"`), which `Juggernaut.Cache.Footprint` reads as
  the sorted names of the files in it, of any extension, not their content. A document
  added to or removed from that directory then changes the test file's inputs, as a
  `doctest_file` over a wildcard picks it up, whatever extensions the wildcard matches
  (HOL-610, round 7d); so does any other file added there, such as a crash dump. A
  directory outside the project is not listed (round 7e).
  """
  @spec listed([file()]) :: [file()]
  def listed(externals) do
    listings =
      for file <- externals, dir = Path.dirname(file), inside?(dir), do: dir <> "/*"

    Enum.uniq(externals ++ listings)
  end

  defp inside?(dir),
    do: Path.type(dir) == :relative and dir != ".." and not String.starts_with?(dir, "../")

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
