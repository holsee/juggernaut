defmodule ShopWeb.PriceView do
  @moduledoc "The web layer: formats a price in cents."

  def format(cents), do: "£" <> Integer.to_string(div(cents, 100))
end
