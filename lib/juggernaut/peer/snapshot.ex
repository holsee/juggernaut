defmodule Juggernaut.Peer.Snapshot do
  @moduledoc """
  The state a job may change and a worker puts back after it (`DESIGN.md` §10.5, plan
  I18): the environment of every loaded application, the OS environment, and the
  `:persistent_term` keys the project owns.

  `take/1` records it once, after boot; `restore/1` compares the live state with it and
  writes only what differs, so a job that changed nothing costs no writes (a
  `persistent_term` write starts a global GC, `docs/dependencies/code-loading.md`).
  Values a job changed are set back, keys it added are deleted, keys it deleted come
  back.

  A module a job loaded from memory (no file on disk: a module a test defines, a fixture
  a test compiles into the VM, the `:elixir_compiler_N` modules `Code` leaves loaded) is
  deleted and purged, so it neither reaches the next job nor reads as drift in
  `Juggernaut.Peer.Health` (a suite that defines modules would otherwise recycle every
  worker after every job). A module of the boot set that a job removed is not put back:
  the health check reports it.

  A `persistent_term` key is the project's when it is one of the `owners` atoms (the
  project's application names and modules) or a tuple whose first element is one. Other
  keys belong to libraries (`telemetry`, Elixir itself) or to Juggernaut and are never
  touched: `take/1` drops the worker-side harness modules (`harness/0`) from the owners,
  so when the project is Juggernaut itself a restore never erases the boot state that
  `Juggernaut.Peer.Boot` writes after the snapshot.

  This module runs inside workers and is never mutated.
  """

  @type t :: %{
          app_env: %{atom() => %{atom() => term()}},
          os_env: %{String.t() => String.t()},
          owners: MapSet.t(atom()),
          terms: %{term() => term()},
          modules: MapSet.t(module())
        }

  @harness [
    Juggernaut.Peer.Boot,
    Juggernaut.Peer.Footprint,
    Juggernaut.Peer.Formatter,
    Juggernaut.Peer.Health,
    Juggernaut.Peer.Runner,
    Juggernaut.Peer.Snapshot,
    Juggernaut.Peer.Switch
  ]

  @type restored :: %{
          app_env: [{atom(), atom()}],
          os_env: [String.t()],
          terms: [term()],
          modules: [module()]
        }

  @doc "Records the state; `owners` are the atoms whose `persistent_term` keys are put back."
  @spec take([atom()]) :: t()
  def take(owners) do
    owners = owners |> MapSet.new() |> MapSet.difference(MapSet.new(@harness))

    %{
      app_env: app_env(),
      os_env: System.get_env(),
      owners: owners,
      terms: terms(owners),
      modules: memory_modules()
    }
  end

  @doc "Puts back what differs from `snapshot` and returns what it put back."
  @spec restore(t()) :: restored()
  def restore(snapshot) do
    %{
      app_env: restore_app_env(snapshot.app_env, app_env()),
      os_env: restore_os_env(snapshot.os_env, System.get_env()),
      terms: restore_terms(snapshot.terms, terms(snapshot.owners)),
      modules: restore_modules(snapshot.modules, memory_modules())
    }
  end

  @doc "The worker-side modules whose `persistent_term` keys are Juggernaut's, never owned."
  @spec harness() :: [module()]
  def harness, do: @harness

  @doc "Whether the `persistent_term` key `key` belongs to one of `owners`."
  @spec owned?(term(), MapSet.t(atom())) :: boolean()
  def owned?(key, owners) when is_atom(key), do: MapSet.member?(owners, key)

  def owned?(key, owners) when is_tuple(key) and tuple_size(key) > 0,
    do: owned?(elem(key, 0), owners)

  def owned?(_key, _owners), do: false

  @doc """
  The changes that turn `now` into `wanted`: `{:put, key, value}` for a key missing or
  different in `now`, `{:delete, key}` for a key only in `now`, sorted by key.
  """
  @spec changes(map(), map()) :: [{:put, term(), term()} | {:delete, term()}]
  def changes(wanted, now) do
    puts =
      for {key, value} <- wanted, Map.fetch(now, key) !== {:ok, value}, do: {:put, key, value}

    deletes = for {key, _value} <- now, not Map.has_key?(wanted, key), do: {:delete, key}
    Enum.sort_by(puts ++ deletes, &elem(&1, 1))
  end

  defp app_env do
    Map.new(Application.loaded_applications(), fn {app, _description, _vsn} ->
      {app, Map.new(Application.get_all_env(app))}
    end)
  end

  # Applications loaded during the job keep their environment: they were not there to
  # record, and the health check reports the loaded-module drift.
  defp restore_app_env(wanted, now) do
    for {app, env} <- wanted,
        change <- changes(env, Map.get(now, app, %{})) do
      apply_app_env(app, change)
    end
  end

  defp apply_app_env(app, {:put, key, value}) do
    Application.put_env(app, key, value, persistent: true)
    {app, key}
  end

  defp apply_app_env(app, {:delete, key}) do
    Application.delete_env(app, key, persistent: true)
    {app, key}
  end

  defp restore_os_env(wanted, now) do
    for change <- changes(wanted, now), do: apply_os_env(change)
  end

  defp apply_os_env({:put, name, value}) do
    System.put_env(name, value)
    name
  end

  defp apply_os_env({:delete, name}) do
    System.delete_env(name)
    name
  end

  defp terms(owners) do
    for {key, value} <- :persistent_term.get(), owned?(key, owners), into: %{}, do: {key, value}
  end

  defp restore_terms(wanted, now) do
    for change <- changes(wanted, now), do: apply_term(change)
  end

  defp apply_term({:put, key, value}) do
    :persistent_term.put(key, value)
    key
  end

  defp apply_term({:delete, key}) do
    :persistent_term.erase(key)
    key
  end

  # Modules compiled in memory are loaded with an empty file name (as in
  # `Juggernaut.Peer.Health`).
  defp memory_modules, do: for({module, []} <- :code.all_loaded(), into: MapSet.new(), do: module)

  defp restore_modules(wanted, now) do
    for module <- now |> MapSet.difference(wanted) |> Enum.sort() do
      # Old code first, so that the delete has a slot to move the current code into.
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
      module
    end
  end
end
