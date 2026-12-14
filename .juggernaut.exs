# Juggernaut testing itself (DESIGN.md §16). The decision core is held to 100%, the rest to
# 80%. Code that runs inside workers (Juggernaut.Peer.*) is never mutated: see exclude.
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
  # Juggernaut.Peer.* runs inside each worker's peer, loaded from Juggernaut's own beams before
  # the project (Peer.Boot.park/1), and Peer.Reload reloads only modules loaded from the
  # sandbox. So the sandbox's metamutant copies of these modules never run there: their
  # mutants could not be judged (a run on peer/formatter.ex and peer/test_output.ex left 267
  # of 271 without coverage), and a mutant that did run would change the harness under its
  # own job. Their tests run unmutated in the test suite.
  exclude: ["lib/juggernaut/peer/**"],
  # JUGGERNAUT_SELF_RUN makes test_helper.exs leave five groups out in workers: the
  # :fixture tests build fixture projects and pools of their own under shared build paths,
  # so they neither fit a mutant job nor run safely on several workers at once; the
  # :source_corpus tests read lib/, which in the sandbox holds the metamutants (DESIGN.md
  # §10.3); the :harness tests set the switch, recorder and environment the worker itself
  # runs on, so they would turn mutants on and off under the job; the :compile_corpus test
  # compiles hundreds of mutants, 14 seconds for each mutant it runs for, and direct tests
  # kill what it does; the :child_vm tests start a VM each and end it with a signal.
  env: [
    {"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"},
    {"JUGGERNAUT_SELF_RUN", "1"}
  ]
]
