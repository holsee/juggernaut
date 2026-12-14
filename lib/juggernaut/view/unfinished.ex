defmodule Juggernaut.View.Unfinished do
  @moduledoc """
  What a task that reads the latest run says when a later run left no record
  (`Juggernaut.Store.Unfinished`, HOL-608): a sentence for people, and the
  `unfinished_run` object of the agent and JSON documents, which is there only then:

      {"run_id": "20261124T090000Z-0b0b", "started_at": "2026-11-24T09:00:00Z", "state": "stopped"}
  """

  alias Juggernaut.Store.Unfinished
  alias Juggernaut.View.JSON

  @doc """
  The sentence, without a full stop: which run left no record, and that `shown`, the id of
  the run the task reads instead (`nil` when there is none), is from before it.
  """
  @spec message(Unfinished.t(), String.t() | nil) :: String.t()
  def message(unfinished, shown) do
    "the latest run, #{unfinished.run_id} (started #{unfinished.started_at}), " <>
      state(unfinished.state) <> "; " <> shown(shown)
  end

  defp state(:stopped), do: "was stopped or crashed before its end and left no result"

  defp state(:unknown),
    do: "has left no result: it is still running, or it was stopped a moment ago"

  defp shown(nil), do: "no run recorded before it can be used here"
  defp shown(run_id), do: "used here is run #{run_id}, from before it"

  @doc "The `unfinished_run` key of a document as a list of pairs, empty without one."
  @spec fields(Unfinished.t() | nil) :: [{String.t(), Jason.OrderedObject.t()}]
  def fields(nil), do: []

  def fields(unfinished) do
    [
      {"unfinished_run",
       JSON.object([
         {"run_id", unfinished.run_id},
         {"started_at", unfinished.started_at},
         {"state", unfinished.state}
       ])}
    ]
  end
end
