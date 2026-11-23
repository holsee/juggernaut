# Tests tagged :db need the dev Postgres, which bin/dev names in DB_HOST.
ExUnit.start(exclude: if(System.get_env("DB_HOST"), do: [], else: [:db]))
