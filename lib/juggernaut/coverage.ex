defmodule Juggernaut.Coverage do
  @moduledoc """
  Coverage for a run (design notes §10.5): which tests each mutant runs.

  `run/3` takes the booted pool and the build, decides what to probe from the coverage
  index (`Juggernaut.Coverage.Index.stale/2`), probes those test files
  (`Juggernaut.Coverage.Probe`), updates the index, and gives every mutant its selection
  (`Juggernaut.Coverage.Selection`): the tests that hit its site, the whole file, the
  whole suite (with the reason), the boot lane, or none (`no_coverage`).
  """

  alias Juggernaut.Coverage.Index
  alias Juggernaut.Coverage.Probe
  alias Juggernaut.Coverage.Selection
  alias Juggernaut.Error
  alias Juggernaut.Mutant

  @type id :: {module(), atom()}
  @type result :: %{
          index: Index.t(),
          selections: %{String.t() => Selection.t()},
          probed: %{String.t() => Probe.file_result()},
          stale: {:all, String.t()} | {:files, %{String.t() => String.t()}}
        }

  @doc """
  Coverage of `mutants` (each with its `switch`). Options:

    * `:workers` (required) - `[{index, pid}]` of the booted pool;
    * `:info` (required) - a worker's boot info: the test inventory and the boot set;
    * `:sites` (required) - the build's sites, first switch → switches;
    * `:current` (required) - the project's hashes (`Juggernaut.Coverage.Index.current/4`),
      to which the keys of `mutants` are added (`Juggernaut.Coverage.Index.keys_by_source/1`);
    * `:index` - the index read from disk (`nil` when none);
    * `:seed`, `:timeout_ms` - as `Juggernaut.Coverage.Probe.run/3`, which is given each
      file's cost from `:index` (`costs/1`).
  """
  @spec run([Mutant.t()], keyword()) :: {:ok, result()} | {:error, Error.t()}
  def run(mutants, opts) do
    info = Keyword.fetch!(opts, :info)
    # The index must know which mutants it was probed for, not only which sources.
    current =
      opts
      |> Keyword.fetch!(:current)
      |> Map.put(:keys, Index.keys_by_source(mutants))
      |> Map.put(:key_functions, Index.key_functions(mutants))

    inventory = inventory(info.tests)
    stale = Index.stale(Keyword.get(opts, :index), current)
    site_mutants = site_mutants(Keyword.fetch!(opts, :sites), mutants)

    with {:ok, probed} <-
           Probe.run(
             Keyword.fetch!(opts, :workers),
             Map.take(inventory, to_probe(stale, inventory)),
             [
               {:costs, costs(Keyword.get(opts, :index))}
               | Keyword.take(opts, [:seed, :timeout_ms])
             ]
           ) do
      records =
        Map.new(probed, fn {file, r} -> {file, Index.record(r, file, current, site_mutants)} end)

      index = Index.update(Keyword.get(opts, :index), current, records)
      boot = boot_keys(info.boot_sites, site_mutants)

      {:ok,
       %{
         index: index,
         selections: selections(mutants, Index.labels(index), boot, inventory),
         probed: probed,
         stale: stale
       }}
    end
  end

  @doc """
  Each test file's cost (µs), the time its last probe took, from the `index` read before
  the run: also of a record a change made stale, since a file's time changes less than
  its hash.
  """
  @spec costs(Index.t() | nil) :: %{String.t() => non_neg_integer()}
  def costs(nil), do: %{}
  def costs(%Index{files: files}), do: Map.new(files, fn {file, record} -> {file, record.us} end)

  defp to_probe({:all, _reason}, inventory), do: Map.keys(inventory)
  defp to_probe({:files, stale}, _inventory), do: Map.keys(stale)

  @doc "The runnable (not excluded) tests of the boot inventory, by test file."
  @spec inventory(%{id() => %{file: String.t(), excluded?: boolean()}}) ::
          %{String.t() => [id()]}
  def inventory(tests) do
    for {id, %{file: file, excluded?: false}} <- tests, reduce: %{} do
      acc -> Map.update(acc, file, [id], &[id | &1])
    end
    |> Map.new(fn {file, ids} -> {file, Enum.sort(ids)} end)
  end

  @doc "Each site (first switch) with its mutants, from the build's `sites`."
  @spec site_mutants(%{pos_integer() => [pos_integer()]}, [Mutant.t()]) ::
          %{pos_integer() => [Mutant.t()]}
  def site_mutants(sites, mutants) do
    by_switch = Map.new(mutants, &{&1.switch, &1})

    Map.new(sites, fn {site, switches} ->
      {site, for(switch <- switches, mutant = by_switch[switch], do: mutant)}
    end)
  end

  @doc "The keys of the mutants of the boot set's sites."
  @spec boot_keys([pos_integer()], %{pos_integer() => [Mutant.t()]}) :: MapSet.t(String.t())
  def boot_keys(boot_sites, site_mutants) do
    for site <- boot_sites, mutant <- Map.get(site_mutants, site, []), into: MapSet.new() do
      mutant.key
    end
  end

  @doc "Each mutant's selection by its id, from the labels by key and the boot keys."
  @spec selections([Mutant.t()], %{String.t() => [Selection.label()]}, MapSet.t(), map()) ::
          %{String.t() => Selection.t()}
  def selections(mutants, labels, boot, inventory) do
    Map.new(mutants, fn mutant ->
      {mutant.id,
       Selection.select(
         Map.get(labels, mutant.key, []),
         MapSet.member?(boot, mutant.key),
         inventory
       )}
    end)
  end
end
