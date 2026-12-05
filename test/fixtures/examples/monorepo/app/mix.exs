defmodule App.MixProject do
  use Mix.Project

  # The project in a subdirectory of its repository, with a path dependency beside it.
  def project do
    [
      app: :app,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [
        {:shared, path: "../shared"},
        {:juggernaut, path: "../../../../..", only: [:dev, :test], runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
