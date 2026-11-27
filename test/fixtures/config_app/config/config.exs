import Config

# Read while ConfigApp compiles, as Phoenix reads `sort_verified_routes_query_params` in
# `~p`: a build that skips the project config compiles the default instead.
config :config_app, greeting: "configured"
