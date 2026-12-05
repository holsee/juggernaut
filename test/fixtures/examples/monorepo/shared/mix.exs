defmodule Shared.MixProject do
  use Mix.Project

  # Its code is in src/, not lib/: every file of a path dependency is keyed, not only
  # lib/ (F5).
  def project,
    do: [app: :shared, version: "0.1.0", elixir: "~> 1.20", elixirc_paths: ["src"], deps: []]
end
