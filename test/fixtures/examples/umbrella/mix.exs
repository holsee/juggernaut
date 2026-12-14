defmodule Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      test_paths: ["apps/one/test", "apps/two/test"],
      deps: [{:juggernaut, path: "../../../..", only: [:dev, :test], runtime: false}]
    ]
  end
end
