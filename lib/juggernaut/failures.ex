defmodule Juggernaut.Failures do
  @moduledoc """
  How an infrastructure error says why tests failed, not only which: the first failing
  outcome's failure message (`Juggernaut.Peer.Formatter`'s `failure`), its whitespace
  collapsed and cut at 300 characters, so the error fits on one line and the cause needs
  no rerun by hand.
  """

  @limit 300

  @doc """
  `"; first failure, <test>: <message>"` for the first of `outcomes` whose failure has a
  message, or `""` when none has one.
  """
  @spec first([map()]) :: String.t()
  def first(outcomes) do
    case Enum.find(outcomes, &match?(%{failure: %{message: _}}, &1)) do
      nil ->
        ""

      %{id: id, failure: %{message: message}} ->
        "; first failure, #{inspect(id)}: " <>
          (message |> String.split() |> Enum.join(" ") |> String.slice(0, @limit))
    end
  end
end
