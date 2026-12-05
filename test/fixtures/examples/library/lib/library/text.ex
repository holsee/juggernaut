defmodule Library.Text do
  @moduledoc "Weakly tested: the test checks only that a string comes back."

  def shout(text), do: String.upcase(text) <> "!"
end
