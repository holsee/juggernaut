defmodule App.Label do
  @moduledoc "Untouched by the change the example commits."

  def label(n) when n > 0, do: "in stock"
  def label(_n), do: "sold out"
end
