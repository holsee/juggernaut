defmodule PlainLib.MixProject do
  use Mix.Project

  def project do
    [
      app: :plain_lib,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [{:juggernaut, path: "../../..", only: [:dev, :test], runtime: false}]
    ]
  end

  def application, do: [extra_applications: [:logger]]
end
