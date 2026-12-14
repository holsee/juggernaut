# Every test module is a unit module (Juggernaut.UnitCase) or an integration module
# (Juggernaut.IntegrationCase, tagged :fixture); `mix test.unit` and the precommit leave
# :fixture out, `mix test.integration` runs only it and `mix test.all` runs everything.
# Each tag a test carries, and each tag a filter names, must be in Juggernaut.TestTags.
Juggernaut.TestTags.check_filters!(ExUnit.configuration())

# A directory under the checkout is inside this repository, so git run there (in a fixture
# copy under _build, say) would read this repository's history. Tests never mean that.
System.put_env("GIT_CEILING_DIRECTORIES", File.cwd!())

# Tests tagged :db need the dev Postgres, which bin/dev names in DB_HOST. Juggernaut's own
# mutation workers (JUGGERNAUT_SELF_RUN, set in .juggernaut.exs) leave out the :fixture
# tests, which build whole fixture projects under shared paths, the :source_corpus tests,
# which read lib/ and would find metamutants there instead of the sources, the :harness
# tests, which set the switch and recorder the worker itself runs on, and the
# :compile_corpus test, which compiles hundreds of mutants of a fixture file. That one takes
# 14 seconds in a worker and ran for 202 mutants, a third of the job time of a release run,
# to kill 7 that direct tests of Juggernaut.Mutator.Scope kill too. Leaving it out can only
# lower a score; it still runs in `mix test.unit`, CI and the gates. The :child_vm tests,
# which start a VM each and end it with a signal, are left out for the same reason.
excluded = if System.get_env("DB_HOST"), do: [], else: [:db]

# The browser tests drive headless chromium (in the dev image); without it they are skipped.
excluded = if System.find_executable("chromium"), do: excluded, else: [:chromium | excluded]

excluded =
  if System.get_env("JUGGERNAUT_SELF_RUN"),
    do: [:fixture, :source_corpus, :harness, :compile_corpus, :child_vm, :chromium | excluded],
    else: excluded

ExUnit.start(exclude: excluded)
