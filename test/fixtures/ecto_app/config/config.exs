import Config

config :ecto_app, ecto_repos: [EctoApp.Repo]
config :logger, level: :warning

import_config "#{config_env()}.exs"
