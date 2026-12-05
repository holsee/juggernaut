defmodule Roots.MixProject do
  use Mix.Project

  # Source under lib/ and gates/, tests mirroring each under test/ (HOL-193).
  def project do
    [
      app: :roots,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: ["lib", "gates"],
      deps: [{:juggernaut, path: "../../../..", only: [:dev, :test], runtime: false}]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
