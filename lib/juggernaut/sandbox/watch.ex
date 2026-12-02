defmodule Juggernaut.Sandbox.Watch do
  @moduledoc """
  Keeps a run's sandbox as its last sync made it (HOL-157, HOL-162, HOL-166), while the
  run's jobs, whose mutants may write or delete files where they run, use it.

  One per sandbox, registered by its path (`:global`), so every worker of that sandbox
  finds it: a worker asks `check/1` before it boots or recycles a VM, so a recycle inside
  a job never boots on a damaged sandbox, and the runner asks `take/1` after each job.

  A check compares the sandbox with the manifest of its last sync
  (`Juggernaut.Sandbox.Sync`):

    * the files a worker boots from (`Juggernaut.Sandbox.boot_file?/3`) by the hash of
      their content, so a file changed in place is seen as well as one gone;
    * every other file by its presence (one listing per directory).

  What differs is put back from the project by the sync itself (`Sync.restore/4`, with the
  build's metamutant overrides), through `Juggernaut.FileGuard`: no copy of the sandbox is
  kept, and nothing is left on disk after the run. A boot file that differed is a loss,
  kept for `take/1`; any other file is put back quietly, since tests may tidy their own
  files. Each check that put anything back moves `generation` on, so a worker whose boot
  failed can tell that the sandbox was restored under it and boot once more.
  """

  use GenServer

  alias Juggernaut.Sandbox
  alias Juggernaut.Sandbox.Sync

  @type loss :: :ok | {:lost, [String.t()], not_restored :: [String.t()]}

  @doc """
  Starts the watch of `:sandbox`, mirrored from the project at `:root`. Options:
  `:overrides` (the build's metamutant sources by relative path), `:paths` (default
  `["lib"]`), `:test_paths` (default `["test"]`) and `:cwd` (for tests). It checks once at
  start, quietly: whatever differs then was no job's doing.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    sandbox = opts |> Keyword.fetch!(:sandbox) |> Path.expand()
    GenServer.start_link(__MODULE__, Keyword.put(opts, :sandbox, sandbox), name: name(sandbox))
  end

  @doc "Stops the watch of `sandbox`, if one runs."
  @spec stop(Path.t()) :: :ok
  def stop(sandbox) do
    case whereis(sandbox) do
      nil -> :ok
      pid -> GenServer.stop(pid)
    end
  catch
    :exit, _gone -> :ok
  end

  @doc """
  Checks `sandbox` and puts back what differs (see the module doc): the number of checks
  so far that put anything back. `0` when no watch runs for `sandbox`.
  """
  @spec check(Path.t()) :: non_neg_integer()
  def check(sandbox), do: call(sandbox, :check, 0)

  @doc """
  Checks `sandbox`, then answers the boot files lost (or changed) since the last
  `take/1`, by any job or boot, and those that could not be put back; `:ok` when none.
  """
  @spec take(Path.t()) :: loss()
  def take(sandbox), do: call(sandbox, :take, :ok)

  defp call(sandbox, request, none) do
    case whereis(Path.expand(sandbox)) do
      nil -> none
      pid -> GenServer.call(pid, request, :infinity)
    end
  catch
    :exit, _gone -> none
  end

  defp name(sandbox), do: {:global, {__MODULE__, sandbox}}
  defp whereis(sandbox), do: GenServer.whereis(name(sandbox))

  @impl GenServer
  def init(opts) do
    sandbox = Keyword.fetch!(opts, :sandbox)
    paths = Keyword.get(opts, :paths, ["lib"])
    test_paths = Keyword.get(opts, :test_paths, ["test"])

    {boot, others} =
      sandbox
      |> Sync.hashes()
      |> Map.split_with(fn {rel, _hash} -> Sandbox.boot_file?(rel, paths, test_paths) end)

    state = %{
      root: Keyword.fetch!(opts, :root),
      sandbox: sandbox,
      restore: [overrides: Keyword.get(opts, :overrides, %{})] ++ Keyword.take(opts, [:cwd]),
      boot: boot,
      others: others |> Map.keys() |> Enum.group_by(&Path.dirname/1, &Path.basename/1),
      generation: 0,
      lost: [],
      not_restored: []
    }

    {state, _lost} = check_now(state)
    {:ok, %{state | lost: [], not_restored: []}}
  end

  @impl GenServer
  def handle_call(:check, _from, state) do
    {state, _lost} = check_now(state)
    {:reply, state.generation, state}
  end

  def handle_call(:take, _from, state) do
    {state, _lost} = check_now(state)

    reply =
      case state.lost do
        [] -> :ok
        lost -> {:lost, Enum.sort(lost), Enum.sort(state.not_restored)}
      end

    {:reply, reply, %{state | lost: [], not_restored: []}}
  end

  defp check_now(state) do
    changed = for {rel, hash} <- state.boot, not holds?(state.sandbox, rel, hash), do: rel
    gone = missing(state.sandbox, state.others)
    not_restored = restore(state, changed)
    # Another file that cannot be put back (a directory a test replaced with a link out of
    # the sandbox) is left as it is: no boot reads it.
    Enum.each(gone, &put_back(state, [&1]))

    if changed == [] and gone == [] do
      {state, []}
    else
      {%{
         state
         | generation: state.generation + 1,
           lost: Enum.uniq(state.lost ++ changed),
           not_restored: Enum.uniq(state.not_restored ++ not_restored)
       }, changed}
    end
  end

  defp holds?(sandbox, rel, hash) do
    case File.read(Path.join(sandbox, rel)) do
      {:ok, content} -> Sync.hash(content) == hash
      {:error, _reason} -> false
    end
  end

  # The files of `by_dir` gone from `sandbox`: one listing per directory, not a stat per
  # file (83 ms a check on 20,000 files).
  defp missing(sandbox, by_dir) do
    Enum.flat_map(by_dir, fn {dir, names} ->
      there =
        case File.ls(Path.join(sandbox, dir)) do
          {:ok, there} -> MapSet.new(there)
          {:error, _reason} -> MapSet.new()
        end

      for name <- names, not MapSet.member?(there, name), do: rel(dir, name)
    end)
  end

  defp rel(".", name), do: name
  defp rel(dir, name), do: Path.join(dir, name)

  # The boot files of `rels` still not as the sync made them once put back.
  defp restore(_state, []), do: []

  defp restore(state, rels) do
    put_back(state, rels)
    Enum.reject(rels, &holds?(state.sandbox, &1, Map.fetch!(state.boot, &1)))
  end

  # A write that fails (the disk, a refusal) leaves the file as it is: the check says so.
  defp put_back(state, rels) do
    _ = Sync.restore(state.root, state.sandbox, rels, state.restore)
    :ok
  rescue
    _error -> :ok
  end
end
