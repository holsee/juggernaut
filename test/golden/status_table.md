| Job result | Status | Kill kind |
| --- | --- | --- |
| ran, every test passed | survived | |
| ran, first failure `ExUnit.AssertionError` | killed | assertion |
| ran, first failure `ExUnit.TimeoutError` | killed | timeout |
| ran, first failure a linked process's exit (`{:EXIT, pid}`) | killed | crash |
| ran, first failure another exception, a throw or an exit | killed | exception |
| ran, `setup_all` failed (the test is invalid) | killed | exception |
| past the job deadline (worker recycled) | killed | timeout |
| worker died with the mutant on (`System.halt/1`, VM abort) | killed | crash |
| worker died by a signal with the mutant on, once (the runner retries it) | killed | crash |
| worker died by a signal twice, a fault the second time (SIGSEGV, SIGABRT, ...) | killed | crash |
| worker died by a signal twice, from outside the second time (SIGKILL, SIGTERM, ...) | unproven | |
| harness error (raised outside the tests, count mismatch) | harness_error | |
| boot lane: app did not start, or test files did not load | killed | boot |
| boot lane: worker died while starting with the mutant on | killed | crash |
| boot lane: worker died by a signal while starting with the mutant on, once | killed | crash |
| boot lane: worker hung while starting with the mutant on | killed | timeout |
| boot lane: the suite ran | as a job result | |
| boot lane: failed before the mutant was on | harness_error | |
