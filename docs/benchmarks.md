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
| `20261127T144134Z-9a9c` (0.3.0, the definition of done, cold) | `786a132` | 1,786 | 1,786 | 0 | 0 | 0 / 0 | 0 | 43,800 | 16,300 | 0 |
| `20261128T162535Z-159f` (0.4.0 candidate, cold) | `7c526fc` | 1,786 | 1,786 | 0 | 0 | 0 / 0 | 0 | 96,000 | 30,800 | 0 |

Phase clocks (ms):

| Run | plan | mutate | compile | pool_boot | probe | mutants | report |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `…132c` | 43 | 157 | 10,231 | 4,926 | 7,311 | 306,279 | 19 |
| `…e899` | 43 | 161 | 4,579 | 4,936 | 7,027 | 302,153 | 24 |
| `…1fb8` | 48 | 147 | 4,378 | 5,081 | 2,506 | 10,200 | 31 |
| `…1ad7` | 46 | 151 | 3,700 | 5,095 | 1,515 | 19 | 26 |
| `…9a9c` | 28 | 126 | 6,100 | 9,300 | 4,900 | 16,300 | 30 |
| `…159f` | 68 | 176 | 26,100 | 17,300 | 8,900 | 30,800 | 39 |

- 0.4.0 candidate (`…159f`): 1,786 of 1,786 killed (assertion 1,164, exception 610, timeout 5,
  crash 7), core 100.0% on each of the eight files. It ran on the busier host of the
  `lasting_servers` runs, so its compile (26.1 s) and pool_boot (17.3 s) are not comparable
  with `…9a9c`'s.
- 0.3.0 cold run (`…9a9c`): kill kinds assertion 1,189, exception 586, timeout 5, crash 6; core
  100.0% on each of the eight files. Its wall is 43.8 s against `…1fb8`'s 23.3 s: pool_boot
  9.3 s against 5.1 s and the mutants phase 16.3 s against 10.2 s, with 54 more mutants. The
  difference was not investigated.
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

## 0.5.0: the cache across commits, runs without a pool, the size guard

Measured on branch `feat/scope-and-speed` (HOL-129, HOL-130, HOL-132) in the
`juggernaut-dev` image, one heavy job at a time on the host, from git archives of each
project's `main` with Juggernaut as a path dependency; walls are from each run's record.

Since 0.6.0 these gate figures no longer hold for a gate: a 0.6.0 gate that reuses any
result boots a pool, runs the `--no-cache` baseline and measures each cached kill again.

### A commit that only touches the changelog (HOL-130)

Two gate runs per setting, with a commit between them that only adds a `CHANGELOG.md`
line, on notbrain:

| Scope | `cache_inputs` | Run 2 reused | Run 2 wall | Note |
| --- | --- | ---: | ---: | --- |
| `lib/notbrain/protected.ex` (17 mutants) | `:all_tracked` (the 0.4 default) | 0 / 17 | 17.8 s (probe 6.3 s) | `miss.globals`: `data files changed: CHANGELOG.md` |
| `lib/notbrain/protected.ex` (17 mutants) | `:tracked` (the 0.5 default) | 17 / 17 | 11.2 s (probe 40 ms, mutants 0) | repeated once, the same |
| `--core` (3,225 mutants, 3,193 cacheable) | `:tracked` | 3,193 / 3,193 | 18.0 s, against 141.7 s cold | 11.2 s with HOL-132 as well |

Under the 0.4 default every user-facing commit, which adds a changelog line, dropped the
whole cache, so reuse never carried from one commit to the next.

### A run the cache answers whole boots no pool (HOL-132)

| Project and scope | Mutants | Before (pool booted) | After (no pool) | Saving |
| --- | ---: | --- | --- | --- |
| Juggernaut self-run, `--core --files lib/juggernaut/plan/hunks.ex`, rerun at the same commit | 1,796 | 11.59 s (pool_boot 9.68 s, probe 1.12 s) | 1.56 s (compile 0.44 s, probe 0.93 s) | 10.0 s (87%) |
| notbrain `--core`, rerun at the same commit | 3,225 (3,193 cached) | 17.9 s (pool_boot 9.7 s, probe 5.5 s) | 11.6 s (probe 8.9 s) | 6.3 s (35%) |
| notbrain `--core`, after a changelog-only commit | 3,225 (3,193 cached) | 18.0 s | 11.2 s | 6.8 s (38%) |

The self-run's cold run of the same scope took 47.1 s. On notbrain the probe without a
pool (the cache lookup) was about 3 s slower than the pooled probe; the cold run in the
same container was also 45 s slower in its mutants phase than usual, and on the self-run
the probe without a pool was the faster (0.93 s against 1.12 s), so it is read as host
load [E: not separated].

### The size guard (HOL-129)

`mix juggernaut --full --format agent` with the default `plan_limit` (5,000), each
project's own run history copied in:

| Project | Plan | Refused (exit 2) in | Estimate [E] given |
| --- | ---: | ---: | --- |
| notbrain | 19,766 mutants | 7.5 s | 1 min 56 s to 28 min 48 s (p50 1 min 59 s), from 4 runs |
| notbot | 30,440 mutants | 9.3 s | 3 min 25 s to 54 min 15 s, from 4 runs |
| notcomputer | 31,835 mutants | 13.5 s | 4 min 05 s to 11 min 37 s, from 3 runs |

The same notbrain plan had run 64 minutes unbounded without finishing, above the top of
its estimate: the history holds core runs (4 to 6 ms per job), and a whole tree reaches
more code through processes, so the estimate understates it. `--dry-run --full` printed
the same estimate and `over plan_limit` (exit 0, 5.0 s on notbrain).

## `lasting_servers` on notcomputer (`00492a3`)

notcomputer's cold core gate (`mix gates.mutation` on its 10 core files, `_build/juggernaut`
and `cover/mutation*.json` removed first), run six times on 2026-11-28 with Juggernaut at
`00492a3` in every run: only notcomputer's `.juggernaut.exs` differs. Runs alternated
without the setting (`b`) and with it (`a`, then `c`), so load on the host falls on both
sides. Records: `captures/0.4.0/notcomputer/` (each run's `run.log`, `profile.txt`,
`wall.txt` and running containers; the scripts and both configs).

| Run | `lasting_servers` | Restarts | pool_boot | probe | mutants | wall | Result |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| b1 | none | 59 | 48.4 s | 7 min 17 s | 31.3 s | 693 s | 1664 killed, 1 timeout |
| a1 | 4 servers | 13 | 38.6 s | 2 min 02 s | 20.9 s | 296 s | PASS, 1665 killed |
| b2 | none | 58 | 37.8 s | 5 min 41 s | 24.3 s | 519 s | 1664 killed, 1 timeout |
| a2 | 4 servers | 14 | 37.9 s | 2 min 05 s | 19.7 s | 289 s | 1664 killed, 1 timeout |
| c1 | 6 servers | 8 | 37.5 s | 1 min 36 s | 20.5 s | 260 s | PASS, 1665 killed |
| c2 | 6 servers | 8 | 37.9 s | 1 min 35 s | 19.6 s | 258 s | 1664 killed, 1 timeout |

- `a`: `Debug.Buffer`, `Computers.Backend.Fake`, `Guest.Fake`, `Viewer.Thumbnails`. With them
  out, the next servers a probe job changed showed in the restart reasons (a reason names
  only the first changed item): `Usage.Tally`, `Terminal.Tickets`, `Usage.Probe.Fake`
  and `Evals.SampleCache`. `c` adds `Usage.Tally` and `Terminal.Tickets` (keyed by computer
  id, and by a random ticket). `Usage.Probe.Fake` stays watched: its scripted VNC answers
  are keyed by host and port, and the fake backend gives a reused slot the same address,
  so a later test can read them. `Evals.SampleCache` is a memo. Their 8 restarts remain.
- Probe 5 min 41 s-7 min 17 s to 1 min 35-36 s; wall 519-693 s to 258-260 s.
- Every run made the same 1665 mutants and the same selection mix (tests 1528, file 132,
  suite 5, from each `profile.txt`). The one timeout is the same mutant in four runs, on both
  sides: `usage/ledger.ex:115` `at - elapsed` to `elapsed - at`, which makes `by_hour/3`
  walk every hour since the epoch. It is killed in 8.7 s when it is not timed out (a1), and
  0.3.0's notcomputer run killed it: it depends on load, not on the setting.
- The host was busier than for 0.3.0's 307 s: two notbrain containers ran, and
  notcomputer's `appliance` container was restarting in a loop (`containers.txt`). Compare
  the rows with each other, not with earlier sections.
- On the memo fixture (`Mix.Tasks.JuggernautLastingServersRunTest`), listing the memo's
  server leaves `scale/1` mutants alive and fails the gate: the reason a memo must never be
  listed.

## Rejected: test files compiled on every scheduler at boot (`5882b80`, not merged)

The idea: create each worker's peer with the machine's schedulers (`+S 20:2`), bring them
all online while the boot compiles the test files, and take them offline before any test
runs. On one notcomputer worker alone it worked: the `tests` stage took 9,885 / 9,845 ms on
2 schedulers, 5,312 / 5,324 on 4, 3,439 / 3,450 on 8 and 2,762 / 2,767 on 16 (two recycles
each, on the sandbox of a finished run). On whole runs it did not, so it stays on its
branch, `perf/boot-schedulers`. Records: `captures/boot-schedulers/`.

notbot cold core gate, alternating, the same 2052 kills every run:

| Round | v0.3.0 wall | branch wall | v0.3.0 boot_lane | branch boot_lane | mutants phase | mutant job p50 (`tests`) |
| --- | ---: | ---: | ---: | ---: | --- | --- |
| 1 | 333 s | 369 s | 3 min 12 s | 3 min 42 s | 20.9 s / 26.7 s | 58 ms / 74 ms |
| 2 | 332 s | 366 s | 3 min 11 s | 3 min 41 s | 20.5 s / 25.0 s | 58 ms / 71 ms |

- The boot's `tests` stage got faster (p50 722-729 ms to 547-559 ms), but the jobs ran
  slower on the same 2 online schedulers: a mutant job's p50 rose 22-28%, and the boot
  lane's other stages with it. Creating the schedulers costs more than the compile saves.
  Why it costs (scheduler threads, allocator instances per scheduler) was not isolated.
- notbrain, alternating (`notbrain-summary.txt`): v0.3.0 200 s and 163 s, the branch 176 s
  and 212 s, the same 3193 kills each time. Its mutants phase alone ran 1 min 28 s to
  2 min 16 s with no change to the code, so a single notbrain run cannot show a difference
  this size.
- notcomputer, one run: 291 s against v0.3.0's 307 s, inside its spread.

## Boot-lane test files loaded by run (`5d2ae15`)

The same cold core gates as 0.2.2's, run the same way on 2026-11-27, with Juggernaut at
`5d2ae15` (a boot-lane job of more than one run boots with only its first run's test files,
and loads the rest before its second run). Records: `captures/0.3.0/`, with notbot's
`mix juggernaut.profile` in `notbot/profile.txt`.

| Project | result | wall | compile | pool_boot | probe | mutants | boot_lane | 0.2.2 wall |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| notbot | PASS, 2052 killed, 0 survived, 15 ignored | **332 s** | 35.1 s | 13.2 s | 50.9 s | 20.4 s | **3 min 12 s** | 1035 s |
| notcomputer | PASS, 1665 killed | 307 s | - | - | - | - | - | 326 s |
| notbrain | PASS, 3193 killed, 32 ignored | 153 s | 29.8 s | 9.5 s | 24.2 s | 1 min 17 s | - | 169 s |

notbot's boot-lane jobs by part (247 jobs that booted; 0.2.2 plus boot clocks, from the
profile run behind `DESIGN.md` §10.8, on the left):

| Part | p50 before | p50 after | total before | total after |
| --- | ---: | ---: | ---: | ---: |
| project | 467 ms | 364 ms | 1 min 56 s | 1 min 31 s |
| setup | 155 ms | 110 ms | 38.1 s | 27.8 s |
| start | 518 ms | 470 ms | 2 min 08 s | 1 min 56 s |
| tests | 11.6 s | 722 ms | 47 min 34 s | 2 min 58 s |
| ready | 60 ms | 30 ms | 14.7 s | 7.4 s |
| control boot | 12.4 s | 1.1 s | 50 min 28 s | 4 min 22 s |
| tests and waits | 1.3 s | 1.0 s | 5 min 30 s | 4 min 11 s |

- The kill counts are 0.2.2's on all three projects.
- notbot: boot_lane 14 min 55 s to 3 min 12 s (4.7x), wall 1035 s to 332 s (3.12x).
  Against Mutare 0.5.1 (3898.61 s): 11.7x.
- notcomputer and notbrain have no boot-lane jobs, so the change does not touch them.
  notcomputer's 307 s is a little under its earlier 316-338 s (its gate prints only its
  verdict, so its phases are not in its log). notbrain's 153 s against 160-169 s comes from
  its mutants phase, 1 min 17 s against 1 min 30-33 s, which this change does not explain:
  read both as run-to-run spread, not as gains.

## 0.2.2 on notbot, notcomputer and notbrain (`v0.2.2`, `9a2f751`)

The same cold core gates as 0.2.1's (below), run the same way on 2026-11-27 from each
project's adoption branch off `main` (notbot `chore/juggernaut-0.2`, notcomputer
`chore/juggernaut-0.2`, notbrain `feat/notbrain-juggernaut`). Records: `captures/0.2.2/`.

| Project | result | wall | compile | pool_boot | probe | mutants | boot_lane | 0.2.1 wall |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| notbot | PASS, 2052 killed, 0 survived, 15 ignored | 1035 s | 35.4 s | 13.2 s | 49.9 s | 20.7 s | 14 min 55 s | 1051 s |
| notcomputer | PASS, 1665 killed | 326 s | 35.9 s | 22.0 s | 3 min 27 s | 16.2 s | - | 316 s |
| notbrain | PASS, 3193 killed, 32 ignored | 169 s | 29.7 s | 9.4 s | 23.8 s | 1 min 33 s | - | 160 s |

The kill counts are 0.2.1's, and each wall is within 3% of it: the 0.2.2 fixes (the result
cache keyed on Juggernaut's code, the reuse count, the `match?` tuple mutant, required files
forgotten on restore, failure messages in errors, the drift report) cost nothing measurable.
Against Mutare 0.5.1: notbot 3.77x, notcomputer 3.26x, notbrain 40.1x (an upper reading, see
below).

## 0.2.1 on notbot, notcomputer and notbrain (`fdaaeac`)

The cold core gate of each project, one at a time on 2026-11-27, with Juggernaut main at
`fdaaeac` (the sandbox compile loads the project config, `ac85ffa`, and the cheaper worker
boot is back, `6e1b8ae`). Each run waited for 50 or fewer connections on `nbdev-db` and
started with 6; no other dev container ran (`containers.txt`). Records:
`captures/0.2.1/` (`measure.sh`; notbrain's command is `notbrain-run.sh`). Walls are from
container start to exit, `mix deps.compile juggernaut --force` done before.

| Project | Mutare 0.5.1 | 0.1.0 | 0.2.0 | **0.2.1** | 0.2.1 against Mutare / 0.2.0 |
| --- | ---: | ---: | ---: | ---: | ---: |
| notbot, 10 core files | 3898.61 s | 1397 s (round 8) | 1386 s, 1398 s (round 10) | **1051 s** | 3.71x / 1.32x |
| notcomputer, 10 core files | 1062 s (v0.6.0) | 338 s, 332 s | 332 s (`d9d6ca8`) | **316 s** | 3.36x / 1.05x |
| notbrain, 17 core files | 6778 s | 305 s | 165 s (`70e6601`, today) | **160 s** | 42.4x / 1.03x |

| Project | result | compile | pool_boot | probe | mutants | boot_lane |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| notbot | PASS, 2052 killed, 0 survived, 15 ignored | 40.1 s | 12.8 s | 49.0 s | 25.8 s | 14 min 48 s |
| notcomputer (v0.6.1) | PASS, 1665 killed | 38.9 s | 22.2 s | 3 min 23 s | 16.4 s | - |
| notbrain | PASS, 3193 killed, 0 survived, 32 ignored | 29.7 s | 9.4 s | 22.5 s | 1 min 30 s | - |

- The same kill counts as every earlier passing run of each project.
- notbot's boot lane drops from 20 min 27 s (round 10) to 14 min 48 s, round 9's figure with
  the cheaper boot alone (14 min 37 s); its wall, 1051 s, is round 9's 1018 s within 3%.
- notcomputer's probe is still 64% of its wall. A scratch run of the same two changes
  (before they were committed) measured 274 s; this one 316 s, with compile 38.9 s against
  20.1 s there: the first run after the upgrade rebuilds the sandbox once
  (`Sandbox.ensure_build_format/1`), so the compile phase here is a cold one.
- notbrain's 0.2.0 run (`captures/0.2.1/notbrain-0.2.0/`, 165 s) was its first on 0.2; the
  0.1.0 run (305 s) and Mutare's shared a busy host, so the notbrain multiples against them
  are upper readings, not clean ones (notbrain's `jugg-proof/RESULTS.md`).
- Root cause of R-0.2-1, found after 0.2.0: the sandbox compile never ran `loadconfig`, so
  code that reads the config while it compiles got its defaults. On notcomputer, Phoenix's
  `~p` read `sort_verified_routes_query_params` as unset and built `UsageLive`'s patch URLs
  unsorted, while the test, compiled in the worker with the config, expected them sorted.
  The old boot's `app.config` compile saw the config differ and recompiled
  `phoenix_live_view` and the 288 project files that use it, which hid the bug; `c91c179`
  removed that compile. The `config_app` fixture's end-to-end test reproduces the probe
  failure without the fix.

## 0.2 on notbot and notcomputer (`feat/juggernaut-0.2` at `d55d3b8`)

This branch was mounted at `/juggernaut` in each project, by a temporary `JUGG_DIR` edit to
its `bin/dev` that is not committed. For the headline runs the host was quiet: before each
start, no other dev container ran for 60 s and host CPU was 1 to 6%. Every number below was
measured.

### notbot: round 9 (`jugg-verify/RESULTS.md`, trial commit `8fcb87d`)

| | Mutare 0.5.1 | round 8 (`4d83e26`) | **0.2 (`d55d3b8`)** |
| --- | ---: | ---: | ---: |
| cold gate, 10 core files: result | exit 0 | exit 0, PASS | **exit 0, PASS** (2052 killed, 0 survived, 15 ignored) |
| cold gate wall | 3898.61 s | 1397 s | **1018 s**: 3.83x Mutare, 1.37x round 8 |
| pool_boot / probe / boot_lane | - | 26.4 s / 52.7 s / 20 min 18 s | 12.6 s / 48.2 s / 14 min 37 s |
| boot-lane kills where the app fails to start, p50 | - | 5.9 s | **1.25 s** (spare workers) |
| parity against Mutare | - | 0 blocking | **2002 paired, 0 blocking, 0 other status changes** |
| against round 8, mutant by mutant | - | - | same 2067 ids, 0 status changes, 0 control changes |
| one-line change, first / full verdict | 177.32 / 201.92 s | 30.98 / 39.84 s | **27.59 / 36.60 s**: 6.43x / 5.52x |

The first cold run on this branch exited 3: one boot-lane slot's control failed on notbot's
`session_test.exs:593`, and the 20 `Bots.Config` kills that slot held became harness errors.
The control records no failure message. The second run, on a quiet host, passed. This is open
as E9-1 in the trial's record.

In the same round:
- Two-stage test lanes counted 51 kills made only by integration tests when `status_test.exs`
  was declared an integration test, and 0 when every killer stayed a unit test.
- `mix juggernaut.advise` gave its seams. It named `Engine.ClaudeCode.Run.init/1` as the
  unowned process behind 382 `integration` mutants in `Args`, `Env` and `InitGate`, which is
  notbot's seam B. It also found 430 warm/fresh pairs, none disagreeing, for the 29
  `Bots.Config` boot-set functions.
- `install --agents` wrote its `AGENTS.md` section and its skill. A second run changed nothing,
  and a later run put an edited skill back.

### notcomputer v0.6.1 (`5f1cb61`): the cold core gate fails at the probe

The command was the 0.6.1 recheck's (`bin/dev mix gates.mutation <the 10 core files>`, with
`_build/juggernaut` removed first; `captures/notcomputer-0.2/gate-run.sh`), run in the detached
worktree `notcomputer-prove`. The reference is Mutare 0.5.1 on v0.6.0
(`notcomputer-ref/jugg-ref/`: exit 0, 1763 killed, 1 ignored, wall 1062 s).

| run | Juggernaut | result | wall | pool_boot | probe |
| --- | --- | --- | ---: | ---: | ---: |
| 0.1.0 recheck (`jugg-proof/recheck/`) | `fefd60a` | exit 0, 1665 killed | 338 s | 35.9 s | 3 min 46 s |
| gate, this branch | `d55d3b8` | **exit 3** | 266 s | 21.5 s | 3 min 07 s, then fails |
| direct `mix juggernaut --lane gate --strict-ignores` | `d55d3b8` | **exit 3** | 254 s | 20.8 s | 3 min 05 s, then fails |
| the same with `spares: false` | `d55d3b8` | **exit 3** | 257 s | 21.6 s | 3 min 06 s, then fails |
| the same | v0.1.0 `5600863` | exit 0, PASS, 1665 killed, 0 survived, 58 recycles | 332 s | 35.7 s | 3 min 55 s |

Every failure says "the coverage probe failed on
test/notcomputer_web/live/usage_live_test.exs (worker 4): tests fail during the probe". The
failing tests are `UsageLiveTest`'s "selects a metric and a range by patch" and "the Usage
page allocates ended hours by computer, person, agent and label". The same file passes 3 of 3
times under `mix test`. With no completed run there is no parity comparison and no speed
multiple for 0.2 on notcomputer. The probe's share of the 0.1.0 wall (70%) stays unmeasured
on 0.2.

The failure was narrowed down one run per ref, on a scratch clone of the Juggernaut repo
(`captures/notcomputer-0.2/bisect*.txt`):

| ref | result |
| --- | --- |
| `feat/jg-advise` `b57b0d9` | exit 0, 1665 killed, 346 s, probe 4 min 04 s |
| `feat/jg-speed` `b2abea1` | exit 0, 1665 killed, 343 s, probe 3 min 56 s |
| `feat/jg-workers` `f505781` (probe recycles early) | exit 0, 1665 killed, 339 s, probe 3 min 59 s |
| `feat/jg-workers` `a9e28ef` | exit 3 after the probe (3 min 51 s) passed `usage_live_test.exs`: notcomputer's own flaky baseline, `RunnerTest` "run_bounded/3 kills the program it gave up on" failed and then passed |
| `feat/jg-workers` `c91c179` (head) | **exit 3, the same probe failure on `usage_live_test.exs`**, pool_boot 21.8 s |
| `feat/jg-workers` `8cec296`, `feat/jg-lanes` `0e5837f` | not measured: the read-only mount made the dependency's compile fail (`could not touch ...: read-only file system`) |

**Regression R-0.2-1 (found on `d55d3b8`, resolved below):** the probe failure starts at
`c91c179` ("boot a worker without checking the compile and deps again", `app.config
--no-compile --no-deps-check`). Every run of a tree that contains it failed the same way: 5
runs (`c91c179` once, the workers head once, `d55d3b8` three times). Every run of a tree
without it got past the file. The same commit takes pool_boot from 36.5 s to 21.8 s (the runs below and above).
The mechanism has not been found; the engine code was not changed.

**Resolved for 0.2.0 by reverting `c91c179` (`d9d6ca8`).** With the revert, the same gate
command (`captures/notcomputer-0.2/r10/`, Juggernaut `d9d6ca8`) exited 0: PASS, 1665 killed,
0 survived, 59 recycles, wall 332 s; prepare 9.5 s, compile 35.3 s, pool_boot 36.5 s, probe
3 min 49 s, mutants 12.4 s. That is v0.1.0's result (1665 killed, 332 s, probe 3 min 55 s):
every mutant killed in both, so 0 blocking. The probe is still 69% of the wall, as on 0.1.0.
The mechanism behind the probe failure stays unknown; a cheaper boot needs a new attempt
that keeps whatever `app.config`'s compile step sets up.
On notbot the revert costs round 9's gain: round 10 (trial `jugg-verify/RESULTS.md`) ran
the cold core gate in 1386 s with `spares: false` and 1398 s with spares on (round 8: 1397 s,
round 9: 1018 s), both PASS with 2052 killed and 0 harness errors.

## notbot verification

Recorded in the notbot trial worktree (`notbot-jugg-trial`, branch `trial/juggernaut`),
`jugg-verify/RESULTS.md`, which holds every round. Every run had 8 workers in the
`notbot-dev` image (Elixir 1.20.5, OTP 29, 20 CPUs as Docker sees them, 16 GB) and was
the only mutation job on `nbdev-db`. Mutare 0.5.1's reports are from round 1
(`d896009`; `lib`, `test`, `config` and `priv` are the same in every later trial
commit), and Mutare was not run again. Speedups are ratios of measured numbers.

### Latest: round 6 (Juggernaut `99d1621`, trial at `19190a1`)

Same command as rounds 3 to 5: `_build/juggernaut` removed, then `mix juggernaut
--no-server --files <the 10 core files>` (gate lane, no server, no cache, no coverage
index, no connection budget). Run `20261125T021541Z-481e`, `r6-core-cold/`.

| | Mutare 0.5.1 | round 4 `7c04fe4` | round 5 `ae24dc5` | **round 6 `99d1621`** |
| --- | ---: | ---: | ---: | ---: |
| result | exit 0 | exit 0, PASS | exit 0, PASS | **exit 0, PASS** |
| mutants (ignored) | 2114 (15) | 2067 (15) | 2067 (15) | 2067 (15) |
| killed / survived / no coverage | 2099 / 0 / 0 | 2052 / 0 / 0 | 2052 / 0 / 0 | **2052 / 0 / 0** |
| wall, container start to exit | 3898.61 s | 2631 s | 4446 s | **2074 s** |
| wall against Mutare | - | 1.48x | 0.88x | **1.88x** |
| mutants phase | 3605.07 s (all mutants) | 43.1 s | 46 min 24 s | **5 min 17 s** |
| boot_lane phase | - | 38 min 37 s, one at a time | 19 min 55 s, 8 at once | **19 min 34 s, 8 at once** |
| cache phase (inside the wall) | - | 141 s, outside the wall | 318 s, outside the wall | **7 min 13 s (21.1%)** |
| `suite` job p50 | - | 151 ms | 55.6 s | **6.1 s** |
| boot job p50 | - | 7.8 s | 26.4 s | **26.2 s** |

- Round 5 (`ae24dc5`) was slower than Mutare (0.88x) because each kill's control replayed
  the job's whole selection (E5-1). `278c8e6` narrows the replay to the tests the kill's
  run reached; round 6 measured the fix: mutants phase 46 min 24 s to 5 min 17 s, wall
  0.88x to 1.88x of Mutare.
- The mutants phase is still 7.4x round 4's (317.2 s against 43.1 s): with test modules
  named to ExUnit sorted (`3a8c573`), a `suite` kill reaches its killing module late
  (848 tests reported in 67 modules for `Args.check_names/1:return_value:5026e58`,
  against 171 in 8 in round 4; E6-1, not fixed).
- The result cache write is now a phase inside the wall (`40be976`): 7 min 13 s for a
  157 MB cache, with the database idle (E6-2, not fixed).
- Boot lane (B1, round 5): 430 `Notbot.Bots.Config` boot-set mutants, all tried warm
  first and all killed warm, **0 settled warm** (a warm kill is a strike, never a
  verdict, `DESIGN.md` §10.8), all 430 run in the boot lane 8 at once; 247 killed by
  their strike, 183 `boot` kills. The phase is 1.97x faster than round 4's one-at-a-time
  lane (2317 s / 1173.8 s), but each boot is 3.4x slower at p50 (7.8 s to 26.2 s), so 8
  slots bought 1.97x, not 8x (E5-2).
- Parity (`compare-mutare.txt`): 2002 paired, 0 status changes, 0 blocking; the same 112
  Mutare-only and 65 Juggernaut-only mutants as rounds 4 and 5, all killed by both
  tools. Against rounds 4 and 5 mutant by mutant: the same 2067 ids, 0 status changes;
  58 kill kinds differ from round 4 (39 of them `Env` mutants whose first failing test
  moved with the sorted order). Every killed mutant has `control: passed`.
- Small-diff inner loop (the same one-line edit in `Notbot.Status.blocked?/1`, warm
  server, `--lane inner --since HEAD~1`, `20261125T025426Z-b670`): 15 mutants, 14 / 1,
  first verdict 40.79 s, full verdict 49.53 s against `mutare --since`'s 177.32 s and
  201.92 s: **4.35x and 4.08x** (round 5: 4.45x and 4.13x; round 4: 5.05x and 4.58x).
  The inner lane runs no controls, so E5-1 never touched it. Both tools find the same
  survivor, `:revoked` -> `:juggernaut` at `status.ex:56:59`.

Changes since round 6 that could move these numbers (not yet run on notbot): the boot
lane's control is now per slot (R5 final review: a kill is controlled on its own slot's
database). Where round 6 ran at most one lane control, a run like it can now run one per
slot that kills, up to 8 more whole-suite runs on fresh boots, overlapped with the other
slots [E: on notbot every slot kills, since 183 of the 430 are `boot` kills, so expect
up to 8 lane controls where there was 1]. Statuses should not change on clean slot
databases [E]; a slot whose database holds leftover state now reports its kills as
`harness_error` (exit 3) instead of `control: :passed`.

### Round 4 (Juggernaut `7c04fe4`, trial at `0471cf4`), kept for comparison

With `lasting_supervisors` set.

#### Decision core, 10 files, gate lane, cold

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

#### Parity (`mix juggernaut.compare 20261124T135646Z-bdaa --mutare mutare-core/report.json`)

- 2002 mutants paired, 0 status changes, 0 blocking (killed by Mutare, not by
  Juggernaut, on core). Both score formulas give 100.0% on both sides.
- 112 Mutare-only and 65 Juggernaut-only mutants, all killed by the tool that made them
  (different inventories, or a different operator family at the same site).
- For the 1987 mutants both tools ran, the recorded per-mutant time is 370 min 47 s for
  Mutare and 42 min 57 s for Juggernaut.

#### Small-diff inner loop (one line in `Notbot.Status.blocked?/1`)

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

The commits after `7c04fe4` were measured in rounds 5 and 6 (above).

## Boot lane: parallel slots and warm-first (B1, round 5)

Fixture: `test/fixtures/genserver_app` with `GenserverApp.Limits` added (the app computes
a limit while it starts, and `limits_test.exs` calls it again). Scope: `greeter.ex`,
`counter.ex`, `limits.ex`; `mix juggernaut --no-server --workers 4 --seed 7 --no-cache`
in the `juggernaut-dev` image, on a copy of the fixture with `MIX_DEPS_PATH` set to the
repo's deps (`tmp/bench_boot.sh`, not committed). "Before" is `ce167af` (the boot lane
one mutant at a time, its control first) with the same fixture files; "after" is this
change. 121 mutants, 44 in the boot set. Runs alternated before/after, one at a time,
on a host whose load varied: the mutants phase, whose code did not change, took 74 s to
110 s across the six runs, so compare medians, not single runs.

| Run | boot_lane phase | boot-lane jobs | boot p50 | settled warm | mutants phase | wall (`time`) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| before 1 `20261124T203120Z-58fa` | 76 s | 44 | 1.6 s | - | 74 s | 170.0 s |
| before 2 `20261124T204344Z-84b4` | 135 s | 44 | 2.7 s | - | 96 s | 259.0 s |
| before 3 `20261124T205231Z-aab9` | 136 s | 44 | 2.8 s | - | 109 s | 273.8 s |
| after 1 `20261124T203448Z-395f` | 45.2 s | 37, 4 at once | 4.3 s | 7 | 69 s | 128.3 s |
| after 2 `20261124T204841Z-5ae3` | 97 s | 37, 4 at once | 9.0 s | 7 | 91 s | 210.7 s |
| after 3 `20261124T205723Z-b54a` | 90 s | 37, 4 at once | 8.7 s | 7 | 110 s | 226.4 s |
| after, `--workers 1` `20261124T203744Z-812c` | 124 s | 37, 1 at once | 3.0 s | 7 | 150 s | 287.2 s |

- Median boot_lane phase: before 135 s, after 90 s (1.5x, measured medians).
- Status parity: in every after run the 121 mutants have the same ids and statuses as
  before (`tmp/bench/compare.exs`): 0 status changes. One kill kind changed:
  `Limits.limit/1:clause_drop:3eba4e2` was a `boot` kill (the app could not start) and is
  now an `exception` kill on a warm worker, its control passed.
- Warm-first: 13 of the 44 boot-set mutants were tried warm (the ones tests run again
  after boot), 7 settled there in 61-152 ms of job time in all; in the before runs the
  same 7 took 11.5 s of boot-lane job time (run 1). The other 6 were not settled warm and went
  to the boot lane, which decided them as before. The greeter's and counter's mutants
  run only at boot and still get boot-lane verdicts (`Greeter.init/1` boot kills
  included).
- Parallel slots scale poorly here: with 4 boots at once, the boot-lane job p50 rose
  from 2.7-3.0 s (one at a time) to 8.7-9.0 s, so 4 slots bought 1.38x on the
  phase (124 s one at a time, 90 s median at 4), not 4x. The cause is not isolated [E: each fresh boot is CPU-heavy (starting a
  VM, `app.config`, loading the test files), and Mix's build lock serialises the no-op
  compile of boots that share the sandbox]. The expectation written here then, that
  warm-first would settle most of notbot's 430 `Notbot.Bots.Config` boot-set mutants,
  did not hold: warm settling was withdrawn (below), and on notbot (rounds 5 and 6) 0 of
  430 settled warm and 8 slots bought 1.97x on the lane, with each boot 3.4x slower at
  p50 ("notbot verification" above).
- The lane's control ran once per after run, on a free slot alongside the mutants; its
  time is in the boot_lane phase, not in any job. (Since the R5 final review it runs
  once per slot that kills, on that slot.)
- Concurrency chosen (recorded in the run, shown by `profile`): "4 at once (37 mutants,
  a pool of 4): no connection budget is set, so as many as the pool's workers, whose
  connections the pool's boot held at once". On `nbdev-db`, `SHOW max_connections` is
  100 (read with `psql` in the `nbdev-db` container); notbot's repo opens
  `schedulers_online * 2` = 4 connections a peer, so 8 boot workers hold 32.

### Warm kills as strikes, not verdicts (B1 review)

The review found that a warm-first kill could be false: on a warm worker the app booted
with the mutant off, so a test comparing a fresh call with what boot kept fails warm and
passes after a real boot. On a copy of `genserver_app` whose only `Limits` test is
`assert Limits.stored() == Limits.limit(5)` (`tmp/review-falsekill`, not committed), run
`20261124T215102Z-9660` scored `Limits.limit/1:numeric:aa4eb33` and
`Limits.limit/1:return_value:95f4b9c` killed warm. With warm kills as boot-lane strikes,
run `20261124T220721Z-b251` on the same copy reports all six `limit/1` mutants survived
in the boot lane (4 killed warm, 0 confirmed by their strike).

The settling rows above ("settled warm", the after runs' 7) describe the withdrawn
behaviour. One run with the change, same command and seed, on the fixture as committed
(it gains `Limits.window/1`, kept at boot and checked only against a fresh call: 10 more
mutants, 131 in all, 50 in the boot set), `20261124T220803Z-e82a`:

| Run | boot_lane phase | boot-lane jobs | boot p50 | killed warm | killed by strike | mutants phase | wall (`time`) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| strikes 1 `20261124T220803Z-e82a` | 41.3 s | 50, 4 at once | 2.9 s | 11 | 6 | 40.0 s | 91.0 s |

- Status parity (`tmp/bench/compare.exs` against after 1): the 121 mutants both runs have
  keep their statuses (0 changes). `Limits.limit/1:clause_drop:3eba4e2` is a `boot` kill
  again, as in the before runs. The 6 `Limits.window/1` mutants that ran are survivors,
  each killed warm and not by its strike.
- One run on a host whose load varied (the mutants phase, unchanged code, took 40 s here
  against 69-110 s in the runs above), so it shows the lane still runs in parallel, not
  a speed-up to compare: the warm settles' saving is gone, and a strike saves only the
  rest of the suite when it kills after a real boot (6 of 11 here). On notbot (rounds 5
  and 6): 430 killed warm, 247 of them killed again by their strike in the boot lane.

### Final behaviour, before and after (B1 review fixes)

Same fixture as committed at `79937d3` (131 mutants, 50 in the boot set) and the same
command (`mix juggernaut --no-server --files` greeter, counter, limits `--workers 4
--seed 7 --no-cache`, gate lane), run in the `juggernaut-dev` image. "Before" is
`ce167af` (the boot lane one mutant at a time, its control first, no warm-first);
"after" is `79937d3` (4 slots, lazy lane control, warm kills as strikes, each struck
kill controlled by its own replay on a fresh boot). Six runs, alternated, one at a time,
on a host whose load held steady this time (the mutants phase took 38-43 s in all six).

| Run | boot_lane phase | boot p50 | boot-lane job time | mutants phase | wall (`time`) |
| --- | ---: | ---: | ---: | ---: | ---: |
| before 1 `20261124T225856Z-3c17` | 59.5 s | 1.1 s | 58.4 s | 38.2 s | 107.4 s |
| before 2 `20261124T230234Z-ef5c` | 60 s | 1.1 s | 59.2 s | 40.4 s | 110.3 s |
| before 3 `20261124T230615Z-b9f2` | 59.3 s | 1.1 s | 58.2 s | 38.4 s | 107.2 s |
| after 1 `20261124T230051Z-5a09` | 46.0 s | 3.0 s | 180.6 s | 41.2 s | 96.9 s |
| after 2 `20261124T230432Z-1751` | 44.4 s | 2.9 s | 172.3 s | 43.1 s | 97.2 s |
| after 3 `20261124T230809Z-72ae` | 46.0 s | 3.2 s | 178.0 s | 40.9 s | 96.7 s |

- Medians (measured): boot_lane phase before 59.5 s, after 46.0 s (1.29x); wall before
  107.4 s, after 96.9 s (1.11x); mutants phase before 38.4 s, after 41.2 s (+2.8 s, the
  19 warm-first jobs: 7.9-11.8 s of job time on the pool, none of it deciding a mutant).
- Every after run: 11 of the 19 warm-first jobs killed (strikes), 6 of those 11 killed
  again by their strike in the boot lane; each of the 6 got its own replay on a fresh
  boot (one more boot plus the strike's tests) and passed it.
- The 4 slots cost per boot: boot-lane job p50 rose from 1.1 s to 2.9-3.2 s and the
  lane's summed job time tripled (58 s to 172-181 s), so 4 slots bought 1.29x on the
  phase. A struck kill's job now includes its own control's boot: the slowest jobs
  (`Limits.limit/1:return_value:a4aac57` 1.1 s before, 11.0 s after) are struck kills.
- Status parity (`tmp/bench/compare.exs`, before n against after n, and after 1 against
  after 3): 131 mutants, same ids, 0 status changes, 0 kill kind changes.
- Measured on notbot with this code (round 5 at `ae24dc5`, round 6 at `99d1621`, both
  after `79937d3`): boot_lane phase 38 min 37 s (round 4, one at a time) to 19 min 55 s
  and 19 min 34 s, 8 at once (1.94x and 1.97x); 0 of the 430 boot-set mutants settled
  warm. The round-5 target (most of the 430 settled on warm workers) is not met; the
  choice of what to do about warm settling is still the operator's, in `DESIGN.md`
  §10.8.
