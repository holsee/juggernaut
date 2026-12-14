## Juggernaut mutation run `20261123T150102Z-7f3a`

**Verdict: incomplete** (exit 1) · gate lane · changed vs main (2 files) · commit `84d4297` (dirty)

| Mutants | Killed | Survived | No coverage | Unproven | Timeouts | Ignored | Pending | Reused | Score | Core |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 6 | 2 | 1 | 1 | 0 | 1 | 1 | 1 | 1 | 50.0% | 100.0% |

### Failed rules

- changed: `lib/demo/client.ex` scored 0.0%, threshold 80
- incomplete: 1 mutant not run

### Ignore comments new since the base 1a2b3c4

- `lib/demo/client.ex:130` `mutare:ignore[string]` log text

### Files

| File | Score | Threshold |  |
| --- | --- | --- | --- |
| `lib/demo/client.ex` | 0.0% | 80 |  |
| `lib/demo/grant.ex` | 100.0% | 100 | core |

### Survivors (1-2 of 2)

#### `lib/demo/client.ex`

- **survived** `Client.backoff/1:integer:0a91c3e` line 106, `integer:pred` in `Demo.Client.backoff/1`
  - tests ran: `test/demo/client_test.exs:88`; nearest miss `test/demo/client_test.exs:88` (3 hits)
  - verify: `mix juggernaut.check 0a91c3e`

  ```diff
  @@ -106 +106 @@
  -10
  +9
  ```

- **no_coverage** `Client.retry/2:return_value:5c2d7e1` line 120, `return_value:empty` in `Demo.Client.retry/2`
  - no test executes this code
  - verify: `mix juggernaut.check 5c2d7e1`

  ```diff
  @@ -120 +120 @@
  -{:ok, value}
  +nil
  ```

### Killed only by integration tests (1)

Counted as killed; every unit test of these mutants passed with the mutant on.

| Mutant | Location | Killed by |
| --- | --- | --- |
| `Grant.check/2:relational:4be1c09` (core) | `lib/demo/grant.ex:41` | `test/demo/grant_test.exs:12` |

### Timings (measured, ms)

| Phase | ms |
| --- | --- |
| config | 12 |
| plan | 210 |
| compile | 3120 |
| pool_boot | 2600 |
| probe | 9800 |
| mutants | 24900 |
| report | 60 |
| **wall** | 41230 |

Reused 1 result (recorded run time 3.0 s; from the recorded durations of the reused results, not measured in this run).
