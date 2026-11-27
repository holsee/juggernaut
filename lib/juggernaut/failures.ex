defmodule Juggernaut.Failures do
  @moduledoc """
  How an infrastructure error says why tests failed, not only which: the first failing
  outcome's failure (`Juggernaut.Peer.Formatter`'s `failure`), its whitespace collapsed and
  cut at 300 characters, so the error fits on one line and the cause needs no rerun by hand.
  """

  @limit 300

  @doc """
  `"; first failure, <test>: <failure>"` for the first of `outcomes` that has a failure,
  or `""` when none has one.
  """
  @spec first([map()]) :: String.t()
  def first(outcomes) do
    case Enum.find(outcomes, &is_map(Map.get(&1, :failure))) do
      nil -> ""
      %{id: id, failure: failure} -> "; first failure, #{inspect(id)}: " <> line(failure)
    end
  end

  defp line(%{message: message}) do
    message |> to_string() |> String.split() |> Enum.join(" ") |> String.slice(0, @limit)
  end

  defp line(_failure), do: "no message"
end
