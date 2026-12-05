defmodule Switch do
  @moduledoc "One boolean: its only mutant makes the test kill its own VM."

  def on?, do: true
end
