Files laid over a copy of `plain_lib` by `test/juggernaut/pool/fixture_test.exs`: tests that
change shared state, leak a named process, start a pool that lasts under a supervisor running
since the boot, write a file under their working directory, or fail, halt, hang or flake as the worker's
`JG_POOL_MODE` says, and a Mix task that always fails (a worker setup step that never
succeeds). They are not part of `plain_lib` itself, whose inventory other tests pin.
