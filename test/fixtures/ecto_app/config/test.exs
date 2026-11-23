import Config

# The dev database of bin/dev (nbdev-db); each worker gets its own database through its
# MIX_TEST_PARTITION. DB_PORT lets a test point a worker at a port nothing listens on.
config :ecto_app, EctoApp.Repo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DB_HOST", "localhost"),
  port: String.to_integer(System.get_env("DB_PORT", "5432")),
  database: "jg_fixture_ecto_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 2
