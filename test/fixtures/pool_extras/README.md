Files laid over a copy of `plain_lib` by `test/juggernaut/pool/fixture_test.exs`: tests that
change shared state, leak a named process, start a pool that lasts under a supervisor running
since the boot, write a file under their working directory, or fail, halt, hang or flake as the worker's
`JG_POOL_MODE` says, eight sync modules of six tests each (more tests than a `MapSet` keeps
sorted, for the order a kill's control replays), two async tests of which one fails while the
other is still running (in `fail` mode), and a Mix task that always fails (a worker setup step
that never succeeds). `pool_mode_test.exs` names `PlainLib.Core` in its module body, a
compile-time input the workers trace. They are not part of `plain_lib` itself, whose inventory other tests pin.
