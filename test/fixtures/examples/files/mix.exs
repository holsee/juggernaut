defmodule Files.MixProject do
  use Mix.Project

  def project do
    [
      app: :files,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [{:juggernaut, path: "../../../..", only: [:dev, :test], runtime: false}]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
