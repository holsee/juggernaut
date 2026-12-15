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

  Modules not loaded yet are left to the code server, which loads them from the sandbox
  on first use. This module runs inside workers and is never mutated.
  """

  alias Juggernaut.Peer.Footprint

  @copied {__MODULE__, :copied}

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

    case {copied(root), stale(root)} do
      {[module | _], _stale} ->
        {:recycle, "a module loaded from memory changed: #{inspect(module)}"}

      {[], []} ->
        {:ok, []}

      {[], modules} ->
        started(modules, boot, root)
    end
  end

  @doc """
  Remembers, as the worker starts, the beam under `root` of each module loaded from memory
  (`Mimic.copy/1` in a test helper, `:code.load_binary/3`): such a module has no path, and
  its code never matches its beam, so `run/2` recycles the worker once that beam changes,
  and never hot loads it. `:ok`.
  """
  @spec remember(Path.t()) :: :ok
  def remember(root) do
    :persistent_term.put(@copied, Map.new(in_memory(Path.expand(root))))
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
        {:recycle,
         "the code that ran as the worker started changed: #{Footprint.source(module, root)}"}
    end
  end

  defp started(_modules, _unknown, _root),
    do: {:recycle, "code changed, and what ran as the worker started is not known"}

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
        {:ok, modules}

      {:error, errors} ->
        {:recycle, "hot loading failed: #{inspect(errors, limit: 10)}"}
    end
  end
end
