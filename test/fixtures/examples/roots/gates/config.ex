defmodule Gates.Config do
  @moduledoc "A gate under gates/, not lib/."

  def passes?(score, threshold), do: score >= threshold
end
