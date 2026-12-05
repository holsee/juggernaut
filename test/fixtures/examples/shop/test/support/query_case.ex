defmodule Shop.QueryCase do
  @moduledoc "Reads a query's text, as a DataCase would set up a sandbox."
  use ExUnit.CaseTemplate

  using do
    quote do
      import Shop.QueryCase
    end
  end

  def text(query), do: inspect(query)
end
