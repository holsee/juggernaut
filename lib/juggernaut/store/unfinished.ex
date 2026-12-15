defmodule Juggernaut.Store.Unfinished do
  @moduledoc """
  The latest run when it left no record (HOL-608).

  A run is recorded only when it ends by itself, so after one that was killed `latest`
  still names the run before it, whose pass could be read as the killed run's. A run
  therefore leaves a mark, `runs/<run_id>.started`, from when it holds the checkout lock
  until it is recorded (`track/3`), and the tasks that read the latest run ask `latest/2`
  whether there is one.

  A mark holds `{"format", "lock", "ended"}`: the run id of the lock the run goes on under
  (its own, or that of the server it is a job of) and whether it has ended without a
  record. A run without its lock is not going on. While the lock may still be held,
  nothing can tell: a container killed a moment ago looks like one that still runs.
  """

  alias Juggernaut.Error
  alias Juggernaut.FileGuard
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Lock
  alias Juggernaut.Store.Runs

  @format 1
  @mark ~r/\A(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z-[0-9a-f]{4,}\z/
  @stamp_size 16

  @typedoc """
  A run that started and left no record. `:stopped`: it was stopped or it crashed.
  `:unknown`: it may also still be running.
  """
  @type t :: %{run_id: String.t(), started_at: String.t(), state: :stopped | :unknown}

  @doc """
  Runs `fun`, the run `run_id` on the store `root`, with the run marked until it is
  recorded, and returns what `fun` returns. A recorded run also takes away the marks of
  the runs before it. A run refused with a usage or config error said so itself and scored
  nothing, so it leaves none. A mark that cannot be written never stops the run.
  """
  @spec track(Path.t(), String.t(), (-> result)) :: result when result: term()
  def track(root, run_id, fun) do
    mark(root, run_id, false)

    try do
      fun.()
    catch
      kind, reason ->
        mark(root, run_id, true)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      result ->
        settle(root, run_id, result)
        result
    end
  end

  defp settle(root, run_id, result) do
    cond do
      recorded?(root, run_id) ->
        # By stamp, as `latest/2` reads them: a mark of the same second is of a run that
        # ended before this one took the lock, whatever its random suffix.
        for id <- marked(root), stamp(id) <= stamp(run_id), do: unmark(root, id)

      match?({:error, %Error{type: type}} when type != :infrastructure, result) ->
        unmark(root, run_id)

      true ->
        mark(root, run_id, true)
    end
  end

  @doc """
  Marks ended every run marked under the lock `lock_run_id` that its mark says still runs.
  A warm server calls it when a job died of a linked process's crash, which no catch in the
  job sees: it runs one job at a time, so nothing under its lock is still going on.
  """
  @spec ended(Path.t(), String.t()) :: :ok
  def ended(root, lock_run_id) do
    for id <- marked(root),
        {:ok, %{"lock" => ^lock_run_id} = mark} <- [
          Store.read_json(Layout.started_file(root, id))
        ],
        mark["ended"] != true,
        do: write_mark(root, id, Map.put(mark, "ended", true))

    :ok
  end

  defp mark(root, run_id, ended?),
    do:
      write_mark(root, run_id, %{
        "format" => @format,
        "lock" => Lock.holder_run(root),
        "ended" => ended?
      })

  defp write_mark(root, run_id, contents) do
    # A store that is not prepared would be moved aside for the file put into it.
    with :ok <- Layout.check(root),
         do:
           Store.write_atomic(
             Layout.started_file(root, run_id),
             Jason.encode!(contents),
             guard(root)
           )
  end

  defp unmark(root, run_id), do: FileGuard.rm(Layout.started_file(root, run_id), guard(root))

  defp guard(root), do: [root: root, caller: "the mark of a started run"]

  @doc """
  The newest run that started after the latest recorded one, or in the same second, and
  left no record; `nil` without one. `lock_opts` are those of `Juggernaut.Store.Lock.held?/3`.
  """
  @spec latest(Path.t(), keyword()) :: t() | nil
  def latest(root, lock_opts \\ []) do
    # The marks first: a run recorded meanwhile is then among the recorded ones.
    ids = marked(root)
    recorded = root |> Runs.list() |> List.first("") |> stamp()

    ids
    |> Enum.reject(&(stamp(&1) < recorded or recorded?(root, &1)))
    |> Enum.max(fn -> nil end)
    |> describe(root, lock_opts)
  end

  defp describe(nil, _root, _lock_opts), do: nil

  defp describe(run_id, root, lock_opts) do
    [year, month, day, hour, minute, second] = Regex.run(@mark, run_id, capture: :all_but_first)

    %{
      run_id: run_id,
      started_at: "#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}Z",
      state: state(Store.read_json(Layout.started_file(root, run_id)), root, lock_opts)
    }
  end

  defp state({:ok, %{"ended" => true}}, _root, _lock_opts), do: :stopped

  defp state({:ok, %{"lock" => lock}}, root, lock_opts) when is_binary(lock),
    do: if(Lock.held?(root, lock, lock_opts), do: :unknown, else: :stopped)

  # It ran without a lock, or its mark cannot be read.
  defp state(_unknown, _root, _lock_opts), do: :unknown

  defp stamp(run_id), do: String.slice(run_id, 0, @stamp_size)

  defp recorded?(root, run_id), do: File.regular?(Layout.run_file(root, run_id))

  defp marked(root) do
    case File.ls(Layout.runs_dir(root)) do
      {:ok, names} ->
        for name <- names,
            Path.extname(name) == ".started",
            id = Path.rootname(name),
            Regex.match?(@mark, id),
            do: id

      {:error, _none} ->
        []
    end
  end
end
