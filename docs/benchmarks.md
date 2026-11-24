# Benchmarks

Measured numbers only. Every figure below comes from a run record under
`_build/juggernaut/` (`runs/<id>/run.json`, `runs/<id>/mutants.ndjson`,
`history/runs.ndjson`) or from `time` around the command; estimates are marked [E].
Time saved by the result cache is reported only from the recorded durations of the
reused results, never from a wall-clock difference.

## Self-run: Juggernaut's decision core under Juggernaut

Setup: `bin/dev mix juggernaut --lane gate --files <core> --format agent --per-page 500`
in the `juggernaut-dev` image (Elixir 1.20.5, OTP 29) on a host with 20 schedulers;
`workers: :auto` gave 8 workers. Core is the eight modules `DESIGN.md` §16 names:
`Config.Schema`, `MutantId`, `Ignore`, `Verdict`, `Runner.Classify`, `Cache`,
`Cache.Weakening`, `Plan.Hunks` (`.juggernaut.exs`, threshold 100). Workers run with
`JUGGERNAUT_SELF_RUN`, which leaves the `:fixture`, `:source_corpus` and `:harness`
tests out (`DESIGN.md` §16). One mutation job at a time on `nbdev-db`.

### Runs

| Run | Commit | Mutants | Killed | Survived | No coverage | Harness / compile errors | Exit | Wall (ms) | Mutants phase (ms) | Recycles |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `20261124T011413Z-132c` (first) | `4a2ba18` + setup, dirty | 1,878 | 1,543 | 248 | 65 | 20 / 2 | 3 | 329,940 | 306,279 | 346 |
| `20261124T012931Z-e899` (engine fixes, test paths per partition) | `2781ac0` | 1,876 | 1,509 | 302 | 65 | 0 / 0 | 1 | 319,863 | 302,153 | 311 |
| `20261124T020112Z-1fb8` (every gap closed, cold) | `dfb4f04` | 1,732 | 1,732 | 0 | 0 | 0 / 0 | 0 | 23,270 | 10,200 | 0 |
| `20261124T020244Z-1ad7` (same commit, cache warm) | `dfb4f04` | 1,732 | 1,732 (all reused) | 0 | 0 | 0 / 0 | 0 | 11,633 | 19 | 0 |

Phase clocks (ms):

| Run | plan | mutate | compile | pool_boot | probe | mutants | report |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `…132c` | 43 | 157 | 10,231 | 4,926 | 7,311 | 306,279 | 19 |
| `…e899` | 43 | 161 | 4,579 | 4,936 | 7,027 | 302,153 | 24 |
| `…1fb8` | 48 | 147 | 4,378 | 5,081 | 2,506 | 10,200 | 31 |
| `…1ad7` | 46 | 151 | 3,700 | 5,095 | 1,515 | 19 | 26 |

- Final cold run: kill kinds assertion 1,153, exception 575, timeout 4. `time` around
  the command measured 1 min 22 s; the run's own wall was 23.3 s. The rest is the
  container start and Mix compiling Juggernaut itself before the task runs, which no
  run record covers (not separated).
- Warm run: 1,732 results reused, recorded job time 71,384 ms (basis: the recorded
  durations of the reused results; jobs ran on 8 workers, so this is job time, not wall
  time). `time` measured 15.1 s.
- Recycles by reason, from `run.json`: first run 273 "a fresh worker to reconfirm"
  (a core survivor is reconfirmed on a fresh worker), 71 "the control failed", 2
  drift; second run 308 reconfirm, 1 control, 2 drift; final runs none. The drop of
  the mutants phase from 302 s to 10 s goes with the drop from 308 reconfirmations to
  none [E: the cost of one reconfirmation was not measured on its own]. The 144 fewer
  mutants come from code simplified while closing the gaps (below).

### Per file

| File | Run `…e899`: mutants, survived + no coverage | Final: mutants, killed |
| --- | --- | --- |
| `lib/juggernaut/cache.ex` | 274, 30 + 2 | 256, 256 |
| `lib/juggernaut/cache/weakening.ex` | 237, 43 + 13 | 209, 209 |
| `lib/juggernaut/config/schema.ex` | 254, 54 + 30 | 253, 253 |
| `lib/juggernaut/ignore.ex` | 447, 97 + 2 | 435, 435 |
| `lib/juggernaut/mutant_id.ex` | 169, 15 + 12 | 139, 139 |
| `lib/juggernaut/plan/hunks.ex` | 195, 44 + 6 | 160, 160 |
| `lib/juggernaut/runner/classify.ex` | 81, 2 + 0 | 77, 77 |
| `lib/juggernaut/verdict.ex` | 219, 17 + 0 | 203, 203 |

Single-file re-checks while closing gaps took 14.6 s to 38.0 s of `time` each.

### How the 367 gaps were closed

Every survivor and no-coverage mutant was either killed by a new test or removed by
rewriting code whose mutant no input could tell apart; no triage claim was needed, so
`.juggernaut.triage.json` holds none (a claim on core code would need a human's ack).

- Killed by tests: unreached clauses (non-list config values, a missing inventory
  entry, an unterminated quote), exact messages, the order of lists the code builds,
  boundaries (region lines, octal digits, character ranges), defaults without options.
- Removed as indistinguishable: sorts and uniqs of data already sorted or unique
  (`Path.wildcard/2`, `git ls-files`, maps keyed by the value), `[:deterministic]` on a
  term without maps, a hex check a hex hash already implies, redundant clauses
  (`Classify.kind/1` for an invalid outcome, `MutantId.widen/3` for `[]` and 64
  digits), lazy-quantifier regexes (`\d+?` before a delimiter matches the same) replaced
  by splitting, octal arithmetic that wrapped to the same byte (`(a + ?0) * 64` mod 256)
  replaced by `String.to_integer/2`, atoms compared only for truthiness replaced by
  booleans, symmetric checks on swapped pattern variables replaced by `elem/2`, integer
  ranks replaced by module-attribute maps read with `Map.fetch!/2`.

### Engine bugs the self-run found (fixed, each with a test)

1. `fix(peer)` `381bd3e`: a suite that compiles code at run time drifted on every job
   (`:elixir_compiler_N` modules stay loaded), so the baseline failed with exit 3. The
   restore step now deletes modules loaded from memory since boot.
2. `fix(mutator)` `4e84143`: a parenthesised capture body (`&(not ok?(&1))`) lost its
   capture context, so `&(true)` and `&(false)` were generated and failed to compile.
3. `fix(weakening)` `2f5cf06`: the helper's `exclude:` keyword form was not read as
   excluded tags.

Self-run setup problems, fixed in Juggernaut's tests: bare `@tag :tmp_dir` and
`System.unique_integer/1` temp paths are shared by workers that run the same test at
once (20 harness errors and 48 kills in the first run that the second run, with
per-partition paths, did not reproduce: the control passed after the contention was
gone), and the `Peer.*` and schemata tests drive the switch and recorder the worker
runs on.

Open (not fixed here): workers share one sandbox directory, so isolating relative
writes per worker is left to the project's tests; a test that reads the project's own
sources sees metamutants; Mix's own "Compiling N files" line precedes the agent JSON on
stdout when the project needs compiling; each core survivor costs a fresh worker.

## Quality gates at `f7a9451`

`bin/dev mix precommit` in the `juggernaut-dev` image, 2026-11-24, exit 0; `time` around
the command measured 700 s (11 min 40 s; includes the container start and a forced
compile).

| Gate | Result |
| --- | --- |
| `format --check-formatted` | clean |
| `compile --warnings-as-errors --force` | 195 files, no warnings |
| `credo --strict` | 315 files, 3,713 mods/funs, no issues |
| `test --cover` | 1,200 passed, 0 failed; 687.7 s (46.8 s async, 640.9 s sync) |
| `gates.crap` | 1,984 functions; 335 above the ideal of 4; highest 11.0; none above 12 |

The earlier gate run at `ec27357` measured 890 tests, 159 files and 1,458 functions
(256 above 4, highest 11.0) in 300 s.

## notbot verification

Recorded in the notbot trial worktree (`notbot-jugg-trial`, branch `trial/juggernaut` at
`0471cf4`), `jugg-verify/RESULTS.md`, round 4. Juggernaut was at `7c04fe4`, with
`lasting_supervisors` set. Every run had 8 workers in the `notbot-dev` image (Elixir
1.20.5, OTP 29, 20 CPUs as Docker sees them, 16 GB) and was the only mutation job on
`nbdev-db`. Mutare 0.5.1's reports are from round 1 (`d896009`; `lib`, `test`, `config`
and `priv` are the same in every later trial commit). Speedups are ratios of measured
numbers.

### Decision core, 10 files, gate lane, cold

No server, no cache, no coverage index (`--no-server`, `_build/juggernaut` removed first).

| | Mutare 0.5.1 | Juggernaut `20261124T135646Z-bdaa` |
| --- | ---: | ---: |
| result | exit 0 | exit 0, PASS |
| mutants (ignored) | 2114 (15) | 2067 (15) |
| killed / survived / no coverage | 2099 / 0 / 0 | 2052 / 0 / 0 (1496 assertion, 373 exception, 183 boot) |
| wall, container start to exit | 3898.61 s | 2631 s |
| compile | 48.58 s | 43.6 s |
| probe | 59.41 s | 51.2 s |
| mutant execution | 3605.07 s | 43.1 s mutants + 2317 s boot lane |
| worker recycles | - | 10, all on `Notbot.Computers.Client` state |

| Speedup | ratio |
| --- | ---: |
| wall, cold | 3898.61 / 2631 = 1.48x |
| mutant execution | 3605.07 / 2360.1 = 1.53x |
| probe | 59.41 / 51.2 = 1.16x |
| compile | 48.58 / 43.6 = 1.11x |

The boot lane (430 `Notbot.Bots.Config` mutants, one fresh worker each, p50 7.8 s) is
93.3% of the wall time. Round 3 (`4367b7d`, same engine) measured 2607 s for the same
run, so the two runs differ by 24 s (0.9%) from one run to the next.

Per-mutant job time by test selection (round 4, `profile.txt`): tests 1192 jobs, p50
55 ms; file 48 jobs, p50 361 ms; suite 382 jobs, p50 151 ms; boot 430 jobs, p50 7.8 s.
Mutare's per-mutant p50 / p90 / p99 was 9031 / 19328 / 22501 ms.

### Parity (`mix juggernaut.compare 20261124T135646Z-bdaa --mutare mutare-core/report.json`)

- 2002 mutants paired, 0 status changes, 0 blocking (killed by Mutare, not by
  Juggernaut, on core). Both score formulas give 100.0% on both sides.
- 112 Mutare-only and 65 Juggernaut-only mutants, all killed by the tool that made them
  (different inventories, or a different operator family at the same site).
- For the 1987 mutants both tools ran, the recorded per-mutant time is 370 min 47 s for
  Mutare and 42 min 57 s for Juggernaut.

### Small-diff inner loop (one line in `Notbot.Status.blocked?/1`)

A warm server (`mix juggernaut.server`), then `mix juggernaut --lane inner --since HEAD~1`
after the edit. Times include the client's `mix` start.

| | mutants | killed / survived | first verdict | full verdict |
| --- | ---: | ---: | ---: | ---: |
| `mutare --since HEAD~1 --only lib/notbot/status.ex --baseline-runs 1` | 7 | 6 / 1 | 177.32 s | 201.92 s |
| Juggernaut, first run after the edit (`20261124T144230Z-bc48`) | 15 | 14 / 1 | 35.13 s | 44.11 s |
| Juggernaut, repeated runs (human, tty, agent format) | 15 | 14 / 1 | - | 36.26 s, 37 s, 36.64 s |

- Speedup against `mutare --since`: first verdict 5.05x, full verdict 4.58x. Round 1
  (before the probe fix, B4) measured 0.88x.
- Phases of the first run after the edit: plan 1.87 s, compile 15.11 s, pool_boot
  0.25 s, probe 10.02 s, mutants 10.12 s.
- Both tools find the same survivor, `:revoked` -> `:juggernaut` at `status.ex:56:59`.

### Not yet measured

The notbot figures are for `7c04fe4`. The commits after it (`3eacf09` scope defaults,
`ffdc3a7` task exit codes, `871f322` installer, `3b2d0f3` cache rests on tracked data
files, `f13131c` kill controls over the ordered tests and the boot lane) change engine
and runner code and have not been run against notbot. `f13131c` adds control runs to the
boot lane (one suite run on a fresh boot worker before the first boot-lane mutant) and
makes a controlled kill replay the whole killing run instead of one test, so its effect
on the 2631 s cold wall and the 44.11 s inner loop is unmeasured.
