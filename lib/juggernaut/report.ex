defmodule Juggernaut.Report do
  @moduledoc """
  Writes the HTML dashboard of recorded runs (`mix juggernaut.report`, design notes §3,
  §11): reads the selected run, the run recorded before it and the history, builds the
  data document (`Juggernaut.Report.Data`) and writes the page (`Juggernaut.Report.Html`)
  atomically.

  Trends use at most `limit` history records, ending with the selected run when the
  history holds it (so an earlier run is shown with the runs before it), else the newest.
  """

  alias Juggernaut.CLI.Inputs
  alias Juggernaut.CLI.Task
  alias Juggernaut.Error
  alias Juggernaut.Report.Data
  alias Juggernaut.Report.Html
  alias Juggernaut.Store
  alias Juggernaut.Store.History
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs

  @doc """
  Writes the dashboard for the project in `ctx` and returns the path written. `opts`:
  `run` (a run reference, default the latest), `limit` (history records, default 50) and
  `output` (a path, relative to the project root; default `_build/juggernaut/report/index.html`).
  """
  @spec write(Task.ctx(), keyword()) :: {:ok, Path.t()} | {:error, Error.t()}
  def write(ctx, opts) do
    store = Store.root(ctx.root)

    with {:ok, run, unfinished} <- Inputs.load_shown(ctx, Keyword.get(opts, :run, {:latest, 0})),
         {:ok, options} <- Inputs.view_options(ctx, run, unfinished_run: unfinished) do
      data =
        Data.build(%{
          run: run,
          previous: previous(store, run.id),
          history: history(store, run.id, Keyword.get(opts, :limit, 50)),
          options: options
        })

      path = output(ctx.root, store, opts[:output])
      write_page(path, Html.render(data))
    end
  end

  @doc "The run recorded just before `run_id`, or `nil` when there is none or it is unreadable."
  @spec previous(Path.t(), String.t()) :: Juggernaut.Run.t() | nil
  def previous(store, run_id) do
    with [_ | _] = older <- store |> Runs.list() |> Enum.drop_while(&(&1 != run_id)),
         [_, id | _] <- older,
         {:ok, run} <- Runs.load(store, {:id, id}) do
      run
    else
      _ -> nil
    end
  end

  @doc """
  At most `limit` history records, oldest first, ending with `run_id`'s record when the
  history holds it, else with the newest.
  """
  @spec history(Path.t(), String.t(), pos_integer()) :: [map()]
  def history(store, run_id, limit), do: select(History.read(store).records, run_id, limit)

  @doc false
  @spec select([map()], String.t(), pos_integer()) :: [map()]
  def select(records, run_id, limit) do
    upto =
      case Enum.find_index(records, &(&1["run_id"] == run_id)) do
        nil -> records
        index -> Enum.take(records, index + 1)
      end

    Enum.take(upto, -limit)
  end

  defp output(_root, store, nil), do: Layout.report_file(store)
  defp output(root, _store, path), do: Path.expand(path, root)

  defp write_page(path, page) do
    # The page goes where --output names, which may be anywhere the user chose.
    case Store.write_atomic(path, page,
           root: Path.dirname(path),
           caller: "the report",
           project: true
         ) do
      :ok ->
        {:ok, path}

      {:error, %Error{} = refused} ->
        {:error, refused}

      {:error, reason} ->
        {:error,
         Error.infrastructure("cannot write #{path}: #{:file.format_error(reason)}", %{
           category: "filesystem",
           retry: false,
           path: path
         })}
    end
  end
end
