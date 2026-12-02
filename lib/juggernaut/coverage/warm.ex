defmodule Juggernaut.Coverage.Warm do
  @moduledoc """
  What a booted worker told the last runs (`_build/juggernaut/coverage/warm.etf`), kept so
  a run whose results all come from the cache needs no pool (design notes §10.5, HOL-132).

  A worker's boot info gives the test inventory (each test with its file, line, tags and
  whether it is excluded) and the boot set (the sites that ran while the app started).
  Neither can be known without booting a worker, so each run that booted one keeps them
  here: the inventory, and the keys of the run's mutants with those of the boot set among
  them. A record stands while its `fingerprint` (`fingerprint/4`) is the same: the config
  fingerprint (options, Juggernaut, Elixir, OTP, `mix.lock`), every source file under
  `paths`, every file under `priv/`, the coverage index's globals (`config/`, test support)
  and every test file. Any change to the code, the tests or the configuration makes the
  run boot a pool, as before. Records of runs at the same fingerprint add up, so runs
  over several scopes of one commit each find theirs.

  The file is read with `:erlang.binary_to_term/1` without `:safe`: the inventory names
  tests by `{module, name}` atoms, which a fresh VM has not seen. It is Juggernaut's own
  file under `_build`, written by `write/2`.
  """

  alias Juggernaut.Cache
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Store

  @tag :juggernaut_warm
  @format 1

  @type t :: %{
          fingerprint: String.t(),
          tests: %{{module(), atom()} => map()},
          keys: MapSet.t(String.t()),
          boot_keys: MapSet.t(String.t())
        }

  @doc """
  The fingerprint of what the boot info of the project at `config.root` rests on: the
  config fingerprint, every `.ex` file under `paths` with the SHA-256 of its content, the
  coverage index's globals (`mix.lock`, `config/` and every file under the test paths, the
  test files among them) and every file under `priv/`.
  """
  @spec fingerprint(Config.t(), [String.t()]) :: String.t()
  def fingerprint(%Config{root: root} = config, test_paths) do
    sources = Map.new(sources(root, config.paths), &{&1, hash(root, &1)})
    # The index's globals hash every file under the test paths, the test files among them.
    globals = Index.current(root, test_paths, [], []).globals
    term = {config.fingerprint, globals, Cache.priv(root), sources}
    # Without :deterministic a map over 32 keys may encode in another order on another VM
    # or OTP release, and the record would miss. One VM encodes equal maps alike, so no
    # test can tell the two apart.
    # juggernaut:ignore[list] only another VM or OTP release encodes the maps differently
    Footprint.sha(:erlang.term_to_binary(term, [:deterministic]))
  end

  defp sources(root, paths) do
    paths
    |> Enum.flat_map(&Path.wildcard(Path.join([root, &1, "**", "*.ex"])))
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, root))
  end

  defp hash(root, file), do: Footprint.sha(File.read!(Path.join(root, file)))

  @doc "The record at `path` when it was written at `fingerprint`, else nil."
  @spec read(Path.t(), String.t()) :: t() | nil
  def read(path, fingerprint) do
    with {:ok, binary} <- File.read(path),
         {@tag, @format, %{fingerprint: ^fingerprint} = record} <- decode(binary) do
      record
    else
      _missing_stale_or_other -> nil
    end
  end

  defp decode(binary) do
    :erlang.binary_to_term(binary)
  rescue
    ArgumentError -> nil
  end

  @doc """
  Writes the boot info of a run at `fingerprint`: the test inventory `tests`, the `keys`
  of its mutants and the `boot_keys` among them, joined to the record already at `path`
  when it has the same fingerprint.
  """
  @spec write(Path.t(), t()) :: :ok | {:error, term()}
  def write(path, record) do
    record =
      case read(path, record.fingerprint) do
        nil ->
          record

        old ->
          %{
            record
            | keys: MapSet.union(old.keys, record.keys),
              boot_keys:
                MapSet.union(MapSet.difference(old.boot_keys, record.keys), record.boot_keys)
          }
      end

    Store.write_atomic(path, :erlang.term_to_binary({@tag, @format, record}, [:compressed]),
      root: Path.dirname(path),
      caller: "the warm record"
    )
  end

  @doc """
  The boot keys among `keys` when the record knows every one of them, else nil (some
  mutant was never seen by a booted worker at this fingerprint).
  """
  @spec boot_keys(t(), [String.t()]) :: MapSet.t(String.t()) | nil
  def boot_keys(record, keys) do
    if Enum.all?(keys, &MapSet.member?(record.keys, &1)),
      do: MapSet.intersection(record.boot_keys, MapSet.new(keys)),
      else: nil
  end
end
