defmodule Shop.MixProject do
  use Mix.Project

  # A Phoenix-style layout without Phoenix: lib/shop (the context, with Ecto queries),
  # lib/shop_web (the web layer), config/ and test/support. Only Ecto itself, no adapter:
  # the tests read the queries, so no database is needed.
  def project do
    [
      app: :shop,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: [
        {:ecto, "== 3.14.3"},
        {:juggernaut, path: "../../../..", only: [:dev, :test], runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]
end
