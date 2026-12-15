defmodule Juggernaut.Peer.Reload do
  @moduledoc """
  Hot loading in a warm worker after the sandbox was compiled again (design notes §10.9):
  the server's pool outlives a run, so before the next run's jobs every loaded module
  whose beam under the sandbox changed is loaded again.

  For each such module, `:code.soft_purge/1` first; if a process still runs the module's
  old code the worker must be recycled instead (nothing is loaded, the answer names the
  module). Otherwise the changed modules are loaded together, from their files, with `:code.atomic_load/1`.
  Call counting (`Juggernaut.Peer.Footprint`) is armed per loaded module, so it is
  disarmed after a reload and arms again on the next measured job.

  What a worker's start did (a GenServer's state, a persistent term) stays as the code
  that ran then made it, so when a changed module's source file ran as the worker started
  (`boot`, the boot's footprint, `Juggernaut.Peer.Footprint.take_boot/0`), or what ran then
  is not known, the worker is recycled instead: hot loading would keep that state, and the
  run would measure the old code's start under the new code (HOL-610).

  A worker built more than code at start when a test file was compiled against a changed
  module (a macro, a struct's defaults, a call as the file compiles, the docs a doctest
  was built from): the worker is recycled then too (`remember/2`), as hot loading would
  keep the old test. And it is recycled when the modules an application lists changed (a
  module added or deleted), as the worker counts those of the spec it loaded at start. So
  a warm worker measures what a fresh one would.

  Modules not loaded yet are left to the code server, which loads them from the sandbox
  on first use. This module runs inside workers and is never mutated.
  """

  alias Juggernaut.Peer.Footprint
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout

  @copied {__MODULE__, :copied}
  @compiled_in {__MODULE__, :compiled_in}
  @read_in {__MODULE__, :read_in}
  @booted {__MODULE__, :booted}
  @loaded_at {__MODULE__, :loaded_at}
  # The kinds of dependency on which any change to the beam counts.
  @whole ["compile", "doctest"]

  @doc """
  Loads again every module loaded from under `root` (the sandbox) whose beam on disk
  differs from the loaded code. `boot` is what ran as the worker started (sources
  relative to `root`), `:incomplete` or `nil` when that is not known.
  Returns `{:ok, modules}` (possibly empty) or `{:recycle, reason}`.
  """
  @spec run(Path.t(), [Footprint.function_ref()] | :incomplete | nil) ::
          {:ok, [module()]} | {:recycle, String.t()}
  def run(root, boot) do
    root = Path.expand(root)

    stale = stale(root)

    cond do
      app = listed(root) ->
        {:recycle, "the modules of an application changed: #{inspect(app)}"}

      file = read_in(root) ->
        {:recycle, "a file a test file was compiled from changed: #{file}"}

      module = List.first(copied(root)) ->
        {:recycle, "a module loaded from memory changed: #{inspect(module)}"}

      module = List.first(compiled_in(stale)) ->
        {:recycle, "a module a test file compiled in #{changed(module, root, inspect(module))}"}

      stale == [] ->
        {:ok, []}

      true ->
        started(stale, boot, root)
    end
  end

  @doc """
  Remembers, as the worker starts, what `run/2` must never hot load, and returns `:ok`:

    * the beam under `root` of each module loaded from memory (`Mimic.copy/1` in a test
      helper, `:code.load_binary/3`): such a module has no path, and its code never
      matches its beam, so the worker recycles once that beam changes;
    * each module of a file the loaded test files depend on (`graph`, from
      `Juggernaut.Peer.CompileTrace.collected/2`): the test file was compiled against it
      at start, so the worker recycles once it changes. For a `"compile"` dependency (a
      macro, a call as the file compiles) or a `"doctest"` one any change to its beam
      counts, its docs included, as a doctest is built from them; for an `"export"` one
      (a struct) a change to its code;
    * each file a loaded test file read as it compiled (`externals`, file → the files,
      named from `root` or absolute): a document it doctests (`doctest_file`), an
      `@external_resource`. The tests were built from it, so the worker recycles once it
      changes.
  """
  @spec remember(
          Path.t(),
          %{String.t() => %{String.t() => String.t()}},
          %{String.t() => [String.t()]}
        ) :: :ok
  def remember(root, graph \\ %{}, externals \\ %{}) do
    root = Path.expand(root)
    :persistent_term.put(@copied, Map.new(in_memory(root)))
    :persistent_term.put(@compiled_in, compiled_in(graph, root))
    files = externals |> Map.values() |> List.flatten() |> Enum.uniq()
    :persistent_term.put(@read_in, Map.new(files, &{&1, digest(&1, root)}))
    :persistent_term.put(@booted, :os.system_time(:second))
    :persistent_term.put(@loaded_at, %{})
  end

  # The first file a test file read as it compiled that changed since `remember/3`.
  defp read_in(root) do
    Enum.find_value(:persistent_term.get(@read_in, %{}), fn {file, md5} ->
      if digest(file, root) != md5, do: file
    end)
  end

  defp digest(file, root) do
    case File.read(Path.expand(file, root)) do
      {:ok, binary} -> :erlang.md5(binary)
      {:error, _reason} -> nil
    end
  end

  # Each loaded module of a file a test file depends on (`graph`, a
  # `Juggernaut.Peer.CompileTrace` graph): for a `"compile"` or `"doctest"` dependency (a
  # macro, a call as the file compiles, a doctest) the md5 of its whole beam, docs
  # included; for an `"export"` one (a struct, a module named) `:export`, as only its
  # code counts.
  defp compiled_in(graph, root) do
    kinds =
      for {_file, edges} <- graph, {source, kind} <- edges, reduce: %{} do
        acc -> Map.update(acc, source, kind, &if(&1 in @whole, do: &1, else: kind))
      end

    for {module, path} <- :code.all_loaded(),
        is_list(path),
        under?(List.to_string(path), root),
        kind = Map.get(kinds, Footprint.source(module, root)),
        kind != nil,
        into: %{} do
      if kind in @whole, do: {module, whole(module)}, else: {module, :export}
    end
  end

  # The modules a test file compiled in whose beam changed since `remember/2`: any change
  # to a `"compile"` or `"doctest"` one, a code change (`stale`) to an `"export"` one.
  defp compiled_in(stale) do
    remembered = :persistent_term.get(@compiled_in, %{})

    for {module, md5} <- remembered,
        if(md5 == :export, do: module in stale, else: whole(module) != md5),
        do: module
  end

  defp whole(module) do
    with path when is_list(path) <- :code.which(module),
         {:ok, binary} <- File.read(path) do
      :erlang.md5(binary)
    else
      _gone -> nil
    end
  end

  # An application whose `.app` file under `root` lists other modules than the spec the
  # worker loaded at start: `Juggernaut.Peer.Footprint` counts the modules of that spec, so
  # a module added since would never be counted, and a deleted one would stay loaded.
  defp listed(root) do
    Enum.find_value(Application.loaded_applications(), fn {app, _description, _vsn} ->
      with path when is_list(path) <- :code.where_is_file(~c"#{app}.app"),
           true <- under?(List.to_string(path), root),
           {:ok, [{:application, ^app, props}]} <- :file.consult(path),
           false <-
             Enum.sort(props[:modules] || []) == Enum.sort(Application.spec(app, :modules) || []) do
        app
      else
        _same -> nil
      end
    end)
  end

  # The modules loaded from memory whose beam under `root` changed since `remember/1`.
  defp copied(root) do
    remembered = :persistent_term.get(@copied, %{})
    for {module, md5} <- in_memory(root), Map.get(remembered, module, md5) != md5, do: module
  end

  defp in_memory(root) do
    for {module, []} <- :code.all_loaded(),
        beam = :code.where_is_file(~c"#{module}.beam"),
        is_list(beam),
        under?(List.to_string(beam), root),
        {:ok, {^module, md5}} <- [:beam_lib.md5(beam)],
        do: {module, md5}
  end

  # Named from the sandbox, where the worker started, wherever a test left the directory.
  defp started(modules, boot, root) when is_list(boot) do
    ran = MapSet.new(boot, &elem(&1, 0))

    case Enum.find(modules, &(Footprint.source(&1, root) in ran)) do
      nil ->
        reload(modules)

      module ->
        source = Footprint.source(module, root)
        {:recycle, "the code that ran as the worker started #{changed(module, root, source)}"}
    end
  end

  defp started(_modules, _unknown, _root),
    do: {:recycle, "code changed, and what ran as the worker started is not known"}

  # How `module` (named `name`) changed: renumbered when its source in the checkout was
  # not modified since the worker loaded it, as an edit that adds or removes a mutant
  # renumbers the later files' metamutants; else changed.
  defp changed(module, root, name) do
    if renumbered?(module, root),
      do:
        "was renumbered: #{name} (its source is unchanged; an edit elsewhere renumbered its mutants)",
      else: "changed: #{name}"
  end

  # The checkout the sandbox `root` mirrors, where `Juggernaut.Store` puts the sandbox.
  defp renumbered?(module, root) do
    project = Path.expand("../../..", root)

    loaded =
      Map.get(:persistent_term.get(@loaded_at, %{}), module, :persistent_term.get(@booted, nil))

    with true <- Layout.sandbox_dir(Store.root(project)) == root,
         true <- is_integer(loaded),
         source when is_binary(source) <- Footprint.source(module, root),
         {:ok, %File.Stat{mtime: mtime}} <- File.stat(Path.join(project, source), time: :posix) do
      mtime < loaded
    else
      _unknown -> false
    end
  end

  @doc "The loaded modules whose beam file under `root` differs from the loaded code."
  @spec stale(Path.t()) :: [module()]
  def stale(root) do
    for {module, path} <- :code.all_loaded(),
        is_list(path),
        under?(List.to_string(path), root),
        changed?(module, path),
        do: module
  end

  defp under?(path, root), do: String.starts_with?(path, root <> "/")

  defp changed?(module, path) do
    case :beam_lib.md5(path) do
      {:ok, {^module, md5}} -> md5 != module.module_info(:md5)
      _missing -> false
    end
  end

  defp reload(modules) do
    case Enum.reject(modules, &:code.soft_purge/1) do
      [] -> load(modules)
      busy -> {:recycle, "old code still running in #{Enum.map_join(busy, ", ", &inspect/1)}"}
    end
  end

  # Loaded from the files the modules came from, not looked up on the code path again.
  defp beam(module) do
    path = :code.which(module)
    {module, path, File.read!(path)}
  end

  defp load(modules) do
    case :code.atomic_load(Enum.map(modules, &beam/1)) do
      :ok ->
        Footprint.disarm()
        now = :os.system_time(:second)
        loaded_at = :persistent_term.get(@loaded_at, %{})
        :persistent_term.put(@loaded_at, Enum.reduce(modules, loaded_at, &Map.put(&2, &1, now)))
        {:ok, modules}

      {:error, errors} ->
        {:recycle, "hot loading failed: #{inspect(errors, limit: 10)}"}
    end
  end
end
