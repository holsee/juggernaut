defmodule Juggernaut.Failures do
  @moduledoc """
  How an infrastructure error says why tests failed, not only which.

    * `first/1`: the first failing outcome's failure message (`Juggernaut.Peer.Formatter`'s
      `failure`), its whitespace collapsed and cut at 300 characters, then the first line
      the test wrote itself, if it wrote any, so the error fits on one line and the cause
      needs no rerun by hand;
    * `details/1`: the failing tests for an error's details (the agent and JSON error
      document): every test id, and the failure messages of the first few as ExUnit wrote
      them, each cut at 2 000 characters, with what each test wrote itself
      (`Juggernaut.Peer.TestOutput`, its last 4 000 bytes) when it wrote anything.
  """

  @limit 300
  @shown 5
  @listed 50
  @message_limit 2_000

  @doc """
  `"; first failure, <test>: <message>"` for the first of `outcomes` whose failure has a
  message, followed by `"; it wrote: <line>"` when the test wrote output of its own, or
  `""` when none has a message.
  """
  @spec first([map()]) :: String.t()
  def first(outcomes) do
    case Enum.find(outcomes, &match?(%{failure: %{message: _}}, &1)) do
      nil ->
        ""

      %{id: id, failure: %{message: message} = failure} ->
        "; first failure, #{inspect(id)}: " <> line(message) <> wrote(failure)
    end
  end

  defp line(text), do: text |> String.split() |> Enum.join(" ") |> String.slice(0, @limit)

  # The first line the test wrote itself, which may say why when its message does not.
  defp wrote(%{output: output}) when is_binary(output) do
    case output |> String.split("\n") |> Enum.find(&(String.trim(&1) != "")) do
      nil -> ""
      first -> "; it wrote: " <> line(first)
    end
  end

  defp wrote(_failure), do: ""

  @doc """
  The failing `outcomes` as error details: `tests`, the ids of the first 50 (named by
  `name`, inspected by default), and `failures`, `%{test, message}` for the first 5 whose failure has a message (a test
  that never ran its body, such as one whose `setup_all` failed, may have none), each with
  `output` when the test wrote any.
  """
  @spec details([map()], (term() -> String.t())) :: %{
          tests: [String.t()],
          failures: [
            %{
              required(:test) => String.t(),
              required(:message) => String.t(),
              optional(:output) => String.t()
            }
          ]
        }
  def details(outcomes, name \\ &inspect/1) do
    failures =
      for %{id: id, failure: %{message: message} = failure} <- outcomes do
        with_output(
          %{test: name.(id), message: String.slice(message, 0, @message_limit)},
          failure
        )
      end

    %{
      tests: outcomes |> Enum.take(@listed) |> Enum.map(&name.(&1.id)),
      failures: Enum.take(failures, @shown)
    }
  end

  defp with_output(entry, %{output: output}) when is_binary(output),
    do: Map.put(entry, :output, output)

  defp with_output(entry, _failure), do: entry
end
