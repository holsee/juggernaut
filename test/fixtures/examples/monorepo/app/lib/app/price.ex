defmodule App.Price do
  @moduledoc "Prices with VAT, the rate from the shared code."

  def gross(net), do: net + div(net * Shared.vat_rate(), 100)
end
