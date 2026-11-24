# Tests tagged :db need the dev Postgres, which bin/dev names in DB_HOST. Juggernaut's own
# mutation workers (JUGGERNAUT_SELF_RUN, set in .juggernaut.exs) leave out the :fixture
# tests, which build whole fixture projects under shared paths, and the :source_corpus
# tests, which read lib/ and would find metamutants there instead of the sources.
excluded = if System.get_env("DB_HOST"), do: [], else: [:db]

excluded =
  if System.get_env("JUGGERNAUT_SELF_RUN"),
    do: [:fixture, :source_corpus | excluded],
    else: excluded

ExUnit.start(exclude: excluded)
