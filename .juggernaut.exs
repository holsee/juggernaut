# Juggernaut testing itself (DESIGN.md §16). The decision core is held to 100%, the rest to
# 80%. Code that runs inside workers (Juggernaut.Peer.*) is never mutated.
[
  core: [
    Juggernaut.Config.Schema,
    Juggernaut.MutantId,
    Juggernaut.Ignore,
    Juggernaut.Verdict,
    Juggernaut.Runner.Classify,
    Juggernaut.Cache,
    Juggernaut.Cache.Weakening,
    Juggernaut.Plan.Hunks
  ],
  # JUGGERNAUT_SELF_RUN makes test_helper.exs leave three groups out in workers: the
  # :fixture tests build fixture projects and pools of their own under shared build paths,
  # so they neither fit a mutant job nor run safely on several workers at once; the
  # :source_corpus tests read lib/, which in the sandbox holds the metamutants (DESIGN.md
  # §10.3); the :harness tests set the switch, recorder and environment the worker itself
  # runs on, so they would turn mutants on and off under the job.
  env: [
    {"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"},
    {"JUGGERNAUT_SELF_RUN", "1"}
  ]
]
