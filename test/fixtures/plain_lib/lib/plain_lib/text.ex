defmodule PlainLib.Text do
  @moduledoc "String helpers, with ignore comments of every form."

  def shout(text), do: String.upcase(text) <> "!"

  # mutare:ignore[string:empty] the empty suffix is covered elsewhere
  def suffix(text), do: text <> "-x"

  def words(text) do
    # juggernaut:ignore-start[collection] the order of words does not matter here
    text
    |> String.split()
    |> Enum.reject(&(&1 == ""))
    # juggernaut:ignore-end
  end

  def short?(text), do: String.length(text) < 5 # mutare:ignore[relational:<=]

  def greet(name) do
    case name do
      "" -> {:error, :empty}
      name -> {:ok, "hello " <> name}
    end
  end
end
