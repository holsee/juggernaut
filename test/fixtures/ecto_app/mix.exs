defmodule EctoApp.MixProject do
  use Mix.Project

  def project do
    [
      app: :ecto_app,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: [
        {:ecto_sql, "== 3.14.0"},
        {:postgrex, "== 0.22.4"},
        {:juggernaut, path: "../../..", only: [:dev, :test], runtime: false}
      ],
      aliases: [test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]]
    ]
  end

  def application, do: [mod: {EctoApp.Application, []}, extra_applications: [:logger]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]
end
