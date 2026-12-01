defmodule Juggernaut.Failures do
  @moduledoc """
  How an infrastructure error says why tests failed, not only which.

    * `first/1`: the first failing outcome's failure message (`Juggernaut.Peer.Formatter`'s
      `failure`), its whitespace collapsed and cut at 300 characters, so the error fits on
      one line and the cause needs no rerun by hand;
    * `details/1`: the failing tests for an error's details (the agent and JSON error
      document): every test id, and the failure messages of the first few as ExUnit wrote
      them, each cut at 2 000 characters.
  """

  @limit 300
  @shown 5
  @listed 50
  @message_limit 2_000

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

  @doc """
  The failing `outcomes` as error details: `tests`, the ids of the first 50 (inspected),
  and `failures`, `%{test, message}` for the first 5 whose failure has a message (a test
  that never ran its body, such as one whose `setup_all` failed, may have none).
  """
  @spec details([map()]) :: %{
          tests: [String.t()],
          failures: [%{test: String.t(), message: String.t()}]
        }
  def details(outcomes) do
    failures =
      for %{id: id, failure: %{message: message}} <- outcomes do
        %{test: inspect(id), message: String.slice(message, 0, @message_limit)}
      end

    %{
      tests: outcomes |> Enum.take(@listed) |> Enum.map(&inspect(&1.id)),
      failures: Enum.take(failures, @shown)
    }
  end
end
