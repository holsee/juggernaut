# Using Juggernaut fast without losing what it proves: an analysis for agents

This is the analysis behind the agent skill that `mix juggernaut.install --agents` writes
(`Juggernaut.Install.skill/0`, installed as `.claude/skills/juggernaut/SKILL.md`). It was
written against Juggernaut 0.4.1 (`98cda70`). Every option below was read from the code,
and every number comes from a recorded run. Where a figure is an estimate it is marked [E].

The problem it answers: agents misuse mutation testing in two opposite ways.

- **Too slow.** A release-lane `--full` run planned 19,901 mutants over notbrain's whole tree
  and was stopped after 64 minutes without finishing. notcomputer's 0.1.0 whole-tree run was
  stopped at 7,816 of 21,485 mutants. Mutare runs used to take 7 to 22 hours.
- **Too shallow, or misread.** An exit 3 was taken as a test failure. Survivors were left
  unread. A combined score let a file at 77.4% through. Whole-suite "kills" that proved
  nothing were counted as evidence.

The owner's rules, which every recommendation below follows:

- mutation testing proves the tests are good;
- it is scoped to the decision core plus the changed files;
- untouched code is not verified again;
- gates must not slow iteration;
- time is measured before and after any change to how things run;
- a gate is never weakened to go green;
- only a person acknowledges a triage claim or declares code warm-safe.

## 1. Sources

| Source | What it gave |
| --- | --- |
| `lib/mix/tasks/juggernaut*.ex`, `lib/juggernaut/{engine,plan,cache,verdict,mutator,run}.ex`, `engine/reuse.ex`, `engine/reconfirm.ex`, `cli/*.ex`, `pool/baseline.ex`, `store/lock.ex` | every flag, lane rule, exit code and error message |
| `README.md`, `guides/*.md`, `docs/DESIGN.md`, `docs/benchmarks.md`, `CHANGELOG.md` | documented behaviour, and the measured runs on Juggernaut and the three projects |
| `lib/juggernaut/install.ex` | the skill and `AGENTS.md` section shipped up to 0.4.1, installed byte for byte in all three projects (`.claude/skills/juggernaut/SKILL.md`, one hash on `main` in each) |
| notbot, notbrain and notcomputer at `main`: `.juggernaut.exs`, `.gates.exs`, `gates/mutation_*.ex`, `AGENTS.md`, `docs/DECISIONS.md` | how the projects wrap and scope Juggernaut |
| `STANDARDS.md` (branch `chore/standards`, shared by the three) | the current "Gates" and "Releases" wording |
| notbrain `docs/juggernaut-verification.md`, `docs/release-0.1.0-mutation.md` | 11 cold runs with root causes, and the 0.1.0 scope decision |
| notbot `docs/juggernaut-verification.md`, `jugg-verify/RESULTS.md` (tag `archive/trial-juggernaut`) | rounds 1 to 9: phases, per-selection job times, boot lane, the inner loop |
| notcomputer `docs/verification/mutation-triage.md`, `docs/DECISIONS.md`, `jugg-proof/` | whole-tree incidents, per-file verdict cache, triage classes |
| run histories in the projects' Docker build volumes (`_build/juggernaut/history/runs.ndjson`, read-only) | 23 recent recorded runs with phase clocks, used for the small-run cost model |

The run that was stopped after 64 minutes left no history line, because a run is recorded
only when it ends. Its mutant count and wall time are as reported.

## 2. Every lane, scope, option and config key

### 2.1 Lanes (`--lane`)

| Lane | What it does (0.4.1 code) | Cost | What it proves | When |
| --- | --- | --- | --- | --- |
| `inner` | Default scope is `--since <base>`: only the function clauses changed since the merge base, plus untracked files whole (`lane_scope/3`). Outside core it keeps **one mutant per line**, the family first in registry order (`Mutator.reduce_lane/3`). Outside core it skips `Logger`, `IO`, `:telemetry`, the message of `raise` and `arid_calls`. `--fail-fast` is on. No control and no reconfirmation (`Reconfirm.wanted?/2`). Reads the cache, never writes it. `summary.advisory: true`. | The cheapest run: tens of mutants for a small edit. notbot's one-line edit had 15 mutants, a first verdict at 27.6 s and the full verdict at 36.6 s on a warm server. | That the changed lines have *a* test that notices *a* change. It is not the gate: the other mutants on each line, and the rest of each file, were not tried. | after each edit |
| `gate` (default) | Default scope is `--changed`: every function of each `.ex` file under `paths` changed since the merge base with `base` (committed, uncommitted or untracked), whole. Every operator. Each kill is controlled (the tests the kill reached are replayed without the mutant). Each core survivor is reconfirmed on a fresh worker. Reads the cache, and writes it only from a clean, committed tree (see 2.5). Warm-safe declarations apply. | Fixed cost plus every mutant of the changed files. On the three projects' cores, a cold run takes 150 s to 330 s. | The gate's verdict for the changed files and the core in them. | before a handover; at a merge (the project's gate) |
| `release` | The same as `gate` with **no reuse** (`Cache.mode(:release, …) = :off`) and **no warm-safe declarations** (`WarmSafe.settled(_, :release, …)`): every boot-set mutant boots fresh. **Scope is chosen separately**: `--lane release` alone uses `--changed`, not `--full`. | Always cold. In bin/ci, a fresh clone is cold in every lane anyway, so the release lane adds only the boot-set mutants that a declaration would have settled warm. | That nothing reused or declared hides a survivor in the scope. | before a tag, on the core plus the files changed since the last tag |

### 2.2 Scope (mutually exclusive: `--changed`, `--since`, `--full`, `--files`)

| Scope | Selects | Cost | Proves | When |
| --- | --- | --- | --- | --- |
| `--changed` (default; ref is `base`, overridden by `JUGGERNAUT_BASE`) | changed `.ex` files under `paths`, whole, less `exclude` | every mutant of every touched file. notcomputer's files average about 127 mutants, and many have 400 to 650 | a touched file is held to the bar in full | gate and release |
| `--since REF` | only the clauses whose lines changed since the merge base of REF and `HEAD`, plus untracked files whole. `--since HEAD` gives uncommitted work only | proportional to the edit | the changed clauses only: never a file verdict (notcomputer DECISIONS: "a line-scoped run is for iterating, and never records a verdict") | iterating |
| `--files PATH…` (repeatable, globs, also positional) | the named files whole. **`exclude` does not apply** to named files | every mutant of those files | those files | hardening one file; the core files at a release |
| `--full` | every `.ex` file under `paths`, less `exclude` | the whole tree: notbrain 19,901 mutants, notcomputer 21,485 | the whole tree, which the owner's scope rule does not ask for | only when a person asks for a baseline |

### 2.3 Run flags of `mix juggernaut`

| Flag | Effect | Cost or risk | Use |
| --- | --- | --- | --- |
| `--dry-run` | plans and lists the mutants. Runs nothing | seconds: it parses and plans, with no sandbox compile and no pool | **before any run that is not an edit-loop run**, to size it |
| `--fail-fast` | stops once the gate has failed. On by default in `inner` | the rest stay `pending`, so the verdict is `incomplete`, exit 1 | edit loop |
| `--max-mutants N`, `--budget 5m` | stop dispatching; the rest stay `pending` | the verdict is `incomplete`, exit 1, never a pass | sampling a large scope, never to finish one |
| `--workers N` | pool size for this run (it does not resize a warm server's pool) | each worker is a VM with `worker_schedulers` schedulers and its own DB connections | lower it under DB or host pressure |
| `--no-cache` | neither read nor write the cache | cold | measuring |
| `--seed N` | ExUnit seed for every job (otherwise random and recorded) | none | reproducing an order-dependent kill |
| `--page N`, `--per-page N` | survivors per page (20 by default). `page.next` holds the next command | none | follow until `page.more` is 0 |
| `--format human\|agent\|json\|markdown\|github`, `--stream`, `--output PATH` | output. `agent` is one JSON document on stdout. `--stream` writes NDJSON events | none | agents: `agent` |
| `--strict-ignores` | an ignore warning becomes exit 2 | none | all three projects pass it |
| `--watch` | starts or attaches to the server, and runs the inner lane on every saved change | holds the checkout lock while it lives | long sessions |
| `--no-server` | never attach to a server | exits 3 while a server holds the lock | measuring cold |
| `--force-unlock` | removes the checkout lock first | breaks a live run if the holder is not gone | only when the holder's container is gone |

Other tasks: `juggernaut.check ID…` re-runs named mutants of the latest scored run, the
gate's way (controlled, no cache write, a pool of `min(workers, ids)` or the server's).
`juggernaut.explain ID` shows one mutant in full. `juggernaut.survivors` lists a recorded
run's survivors grouped and paged. `juggernaut.profile` shows where a run's time went.
`juggernaut.history` gives one line per run. `juggernaut.compare A B` compares two runs,
or a run and a Mutare or Stryker report. `juggernaut.advise` lists the mutants that need a
fresh boot or the integration tests, misclassified test files and seams. Its `--verify`
samples boot-set mutants warm and fresh, and `--warm-safe`, `--ack` and `--revoke` are for
people. `juggernaut.triage` handles equivalence claims, and `--ack` there is for a person.
`juggernaut.report` writes the dashboard. `juggernaut.server` runs the warm daemon.
`juggernaut.install` is the installer.

### 2.4 `.juggernaut.exs` keys that change cost or meaning

| Key (default) | Effect on cost | Effect on what is proved |
| --- | --- | --- |
| `paths` (`["lib"]`), `exclude` (`[]`) | the size of `--changed` and `--full` | what can be held to the bar at all |
| `core` (`[]`), `thresholds` (`core: 100, changed: 80, per: :file`) | core survivors are reconfirmed on a fresh worker (a recycle each) | `per: :file` stops a strong file carrying a weak one. notcomputer 0.2.0 let `revocation.ex` through at 77.4% on a combined 94.7% before the floor became per file |
| `no_coverage` (`:count`), `timeouts` (`:killed`) | none | the three projects use `:fail` and `:survived`. A timeout under host load then fails the gate (section 5) |
| `operators` (`:default` = all 47 families) | fewer families mean fewer mutants | a narrower proof. Never narrow it to go green |
| `raw_calls`, `skip_calls`, `arid_calls` | fewer invalid mutants | `arid_calls` applies only to the inner lane, and never to core |
| `workers` (`:auto` = `min(8, max(1, div(schedulers, worker_schedulers)))`), `worker_schedulers` (2), `spares` (`true`) | parallelism. Spares make a boot-lane kill where the app cannot start take 1.25 s, against 5.9 s (notbot R9.1) | none |
| `connections` (`budget: :none, per_worker: :auto`) | cuts the pool to `div(budget, per_worker)` workers | prevents `too_many_connections` harness errors on a shared Postgres |
| `timeout` (`multiplier: 3.0, min_ms: 1_000`), `test_lanes.integration.timeout` | deadlines per test and per job | raising them to go green weakens nothing on paper, but hides a slow mutant. Don't |
| `test_lanes` (`:integration` tag, `test/integration/**`) | integration tests run only for the mutants the unit tests miss | `integration_only` kills are reported apart |
| `worker_setup` (`:test_alias`) | per-worker `ecto.create`/`ecto.migrate`, retried 4 times | none |
| `lasting_supervisors`, `lasting_servers` | fewer probe restarts. On notcomputer, listing them took the probe from 5 min 41 s–7 min 17 s down to 1 min 35 s, and the wall from 519–693 s down to 258–260 s | listing a memo or cache in `lasting_servers` lets mutants survive (the memo fixture fails the gate) |
| `cache` (`true`), `cache_inputs` (`:tracked`) | reuse (section 2.5) | a reused result rests on unchanged code, tests and inputs |
| `strict_ignores`, `ignore_prefixes`, `refuse_env` | none | ignores are listed in every summary, and a credential in the environment refuses the run |

### 2.5 Reuse and caching: what the agent actually gets

Read from `Cache`, `Engine.Reuse` and `Cache.mode/3`:

- **Modes.** The gate reads and writes. The inner lane only reads. The release lane,
  `--no-cache` and `cache: false` do neither.
- **The cache is written only at a clean commit.** That means a gate run, at a commit, with
  `git status` clean under `paths`, the test paths, `config/`, `priv/` and `mix.lock`. With
  the default `cache_inputs: :tracked` it also needs **no modified tracked file anywhere**,
  and the tree must still be clean at the same commit when the run ends. An agent that runs
  the gate on its uncommitted work never leaves reusable results behind.
- **The whole cache is dropped when its globals change.** The globals are the config
  fingerprint (options, Juggernaut's code, Elixir/OTP, `mix.lock`), `config/`, test support
  and the helper, every file under `priv/`, and, under `cache_inputs: :tracked`, a digest of
  **every git-tracked file outside `paths` and the test paths**. So a commit that only edits
  `CHANGELOG.md`, `AGENTS.md`, `README.md`, `.gates.exs` or `docs/` drops every cached result.
  The owner's rules put a changelog entry in every user-facing commit, so under the default,
  reuse rarely carries across commits. All three projects keep the default. (Since then,
  0.5.0 left the documentation out of `:tracked`, and 0.5.2 counts every tracked file
  but the `.ex` files under `paths`, and the path dependencies inside the repository.)
- **A single entry stands** while the mutated function, every function its runs executed
  and the test files it rests on hash the same, and the tests have not been weakened since
  its commit. A survivor also needs current coverage to select no new test file.
- **A fresh clone is cold.** bin/ci and the release runs start with an empty
  `_build/juggernaut`.
- **Measured gain when it hits:** Juggernaut's self-run reused all 1,732 results, and the
  wall fell from 23.3 s to 11.6 s. The fixed phases still ran: compile 3.7 s, pool_boot
  5.1 s, probe 1.5 s (`docs/benchmarks.md`).

The projects add their own layer. notbot's and notcomputer's `gates.mutation` keep a
per-file verdict cache (`cover/mutation-cache.json`): a file whose content, gate
configuration and test infrastructure are unchanged is not mutated again by the
changed-file default. That layer is what makes "don't re-verify untouched code" hold
across a release branch today, not Juggernaut's per-mutant cache.

### 2.6 Warm, fresh and the boot set

Code that runs while the app starts (the boot set) cannot be judged on a warm worker,
because that worker booted with every mutant off. Each boot-set mutant is tried warm first.
A warm kill is only a strike, never a verdict. The mutant is then decided on a fresh boot in
the boot lane. A warm-safe declaration, which only a person makes from `advise` evidence,
lets the inner and gate lanes settle such a mutant warm. The release lane ignores
declarations. Cost on notbot: 430 `Bots.Config` boot-set mutants took a 14 min 37 s boot
lane (86% of a 1,018 s wall) before 0.3.0, and 3 min 12 s after it (wall 332 s). A boot job
that runs tests took 24.6 s at p50 before the fix. A boot kill, where the app fails to start,
takes 1.25 s.

## 3. Cost model, in measured numbers

```
wall ≈ prepare + compile + pool_boot + probe            (fixed per run)
     + Σ job time / workers + reconfirmations            (per mutant)
     + boot_lane                                         (per boot-set mutant)
     + cache write                                       (gate on a clean commit only)
```

### 3.1 Fixed cost per run

| Phase | Range measured | Notes |
| --- | --- | --- |
| prepare | 3–14 s | reads and hashes every tracked file outside the code (data digest); notbot 9–14 s |
| compile | 5–12 s incremental; 21–40 s cold sandbox; 87 s on a first run after an upgrade | the sandbox is rebuilt once after an upgrade |
| pool_boot | 9–37 s (Juggernaut 9–17, notbrain 9–11, notbot 13–28, notcomputer 21–37); about 0.25 s attached to a warm server | `worker_setup` (`ecto.create`/`migrate`) is inside it |
| probe | 1–2 s with a current coverage index; 9–59 s cold on notbot and notbrain; 95–229 s cold on notcomputer | probe restarts dominated notcomputer until `lasting_servers` |
| cache write | 1.3–9.7 s | only gate runs on a clean commit |

Small runs show it plainly (run histories of 2026-12-01, all at 8 workers):

| Run | Mutants | Fixed phases | Mutants phase | Share that was mutants |
| --- | ---: | ---: | ---: | ---: |
| notbot `20261201T005657Z-e321` (cold probe) | 55 | 101.5 s | 0.8 s | 0.8% |
| notbot `…T005903Z-97dc` (index warm) | 55 | 38.7 s | 0.3 s | 0.8% |
| notbrain `20261201T002319Z-0023` (cold sandbox) | 85 | 51.2 s | 6.9 s | 12% |
| notbrain `…T002457Z-e53d` (incremental) | 93 | 20.6 s | 0.4 s | 2% |
| notcomputer `20261201T004236Z-4c2c` | 63 | 106.2 s | 1.2 s | 1% |

**Lesson:** on these projects a run costs 20 s to 110 s before its first mutant. Running
the gate after every edit pays that each time. The inner lane on a warm server
(`--watch`, `mix juggernaut.server`) pays almost none of the pool boot, and only an
incremental compile and probe.

### 3.2 Per mutant, by how its tests were chosen (`selection`)

| Selection | p50 job time | Source |
| --- | ---: | --- |
| `tests` (only the tests that reach the mutant) | 45–58 ms | notbot R9.1, rounds 4–6 |
| `file` (code reached outside any one test: `setup_all`, a module's shared process) | 0.36–1.4 s | notbot rounds 4, 9 |
| `suite` (casts, timers, messages to processes) | 46 ms – 6.1 s; up to about 13 s in a run with many survivors [E] | notbot R9.1, round 6; the run below |
| `boot` with tests (boot lane) | 24.6 s (0.2), lower since 0.3.0 | notbot R9.1 |
| `boot` kill, app does not start | 1.25 s | notbot R9.1 |

Mutants-phase wall per mutant at 8 workers:

| Run | Mutants | Selection mix | Mutants phase | Per mutant |
| --- | ---: | --- | ---: | ---: |
| Juggernaut core, 0 survivors | 1,786 | mostly `tests` | 9–31 s | 5–17 ms |
| notcomputer core | 1,665 | tests 1,528, file 132, suite 5 | 12–21 s | 7–13 ms |
| notbrain core | 3,193 | mostly `tests` | 77–93 s | 24–29 ms |
| notcomputer adopt, 8 files | 2,973 | tests 2,508, file 424, suite 22, boot 13 | 207–256 s, plus a 96 s boot lane | 70–86 ms |
| notbot `20261126T164010Z-0a94`, 2 engine files | 1,014 | **suite 556**, tests 371; **163 survived** | **1,655 s (27.6 min)** | **1.6 s** |

**Lessons:**

1. **Selection decides cost**, by two orders of magnitude. Code reached only through
   processes runs whole files or the whole suite per mutant. `mix juggernaut.advise` names
   the seams that would turn `suite`/`file` into `tests`.
2. **Survivors cost the most.** A kill stops at the first failing test. A survivor runs
   every selected test, and in the gate a core survivor is run again on a fresh worker. In
   Juggernaut's self-run, the run with 302 survivors and 308 reconfirmations had a 302 s
   mutants phase. Once the gaps were closed (and 144 mutants had gone with simplified
   code), it took 10 s. The cost of a reconfirmation alone was not measured. Killing
   survivors as you go is also the fastest way to make the next run fast.
3. **Whole-tree arithmetic.** 19,901 mutants at notbrain's best case of 26 ms each is about
   9 min of mutant time [E]. But the rest of the tree is not the core: web code, processes
   and boot code fall back to `file`, `suite` and `boot`. At notbot's 1.6 s per mutant it
   would take about 9 h [E]. The 64 minutes measured sit between those two. **A whole tree
   cannot be planned from the core's speed.**

### 3.3 Reference walls

| What | Wall |
| --- | --- |
| notbot one-line edit, inner lane, warm server | first verdict 27.6 s, full verdict 36.6 s (`mutare --since`: 177 s / 202 s) |
| cold core gate: notbrain 17 files / notcomputer 10 / notbot 10 | 153–169 s / 258–326 s / 332 s |
| notcomputer gate on 59 files changed since v0.1.1 | 5,782 mutants |
| notcomputer release, 36 changed files (Mutare) | 6,423 mutants, 2 h 12 min; when 6 files failed, all 36 had to run again |
| whole tree | notbrain 19,901 mutants, stopped at 64 min; notcomputer 21,485, stopped at 7,816 |

## 4. Decision procedure

The skill carries this as a table. The rules behind it:

**After an edit (the loop).** `mix juggernaut --lane inner`, or `--lane inner --since HEAD`
for the uncommitted edit only. In a long session keep `mix juggernaut --watch` open, or run
`mix juggernaut.server` and attach. Kill each survivor before moving on, and confirm with
`mix juggernaut.check ID`, which re-runs one mutant and not the file. An inner pass is
advisory. It is not the gate.

**Before a handover.** Run the gate on the changed files: the project's wrapper if it has
one (`mix gates.mutation`, which applies the project's rules and its per-file cache), or
`mix juggernaut`. Size it first with `--dry-run --format agent` when the change touched
more than a few files. Commit first if the project's flow allows, so the run can write
reusable results. Report survivors left, and anything for a person.

**At a merge.** The project's `mix gates` (bin/ci on a fresh clone): the gate lane over the
files changed since the base. It is cold by construction.

**At a release.** The release lane over **the decision core plus the files changed since the
last release tag**, once:

```sh
mix juggernaut --lane release --files <each core file> --files <each file changed since the tag>
# or two runs, each paying the fixed cost:
JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release
mix juggernaut --lane release --files <each core file>
```

`--files` does not apply `exclude`, so leave excluded files out of the list. A project
wrapper should build the list (section 7). `--full` only when a person asks for a
whole-tree baseline, after a `--dry-run` count, stating the count and why.

**Sizing rule [E, from section 3].** In the loop, a run with more than a few hundred mutants
has the wrong scope. Above about 5,000 mutants, or a `--dry-run` with many files that are
not core, stop and ask a person, giving the count.

## 5. Reading a result

Read `summary.verdict` and `summary.exit_code` first. Precedence is 2, then 3, then 1, then
0: a run with any harness error exits 3 **even when mutants survived**, and its survivors
are still listed.

| Exit / verdict | Means | Agent does |
| --- | --- | --- |
| 0 `pass` | every rule held. In the inner lane, advisory only | still read `new_ignores`, `triage_claims` (state `unacked`, `lapsed`), `integration_only` and `not_scored`, and report any |
| 1 `fail` | `summary.failures`: `core` (a core file below 100), `changed` (a file below 80), `no_coverage` (under `:fail`) | kill the survivors in `survivors` (core first), confirm each with `verify` |
| 1 `incomplete` | mutants left `pending` by `--fail-fast` (on in `inner`), `--max-mutants` or `--budget` | not a pass and not done. Re-run without the cap, or narrower |
| 2 `error` (usage, config) | nothing scored: bad flags, flags that cannot be combined, a bad `.juggernaut.exs`, a base ref that does not resolve, an ignore warning under `strict_ignores`, credentials in the environment | fix the command or the config, never the tests |
| 3 `error` (infrastructure) | the harness could not judge. **Never a verdict about test strength, and not a failure of the change itself.** The baseline variant does mean the suite fails with no mutant | read `error.message`, follow the list below, report it. Do not change tests or thresholds for it. Do not retry more than once |

Exit 3 messages in 0.4.1, and what each one means:

| Message | Cause seen in the incidents | Action |
| --- | --- | --- |
| `checkout lock held by OS pid …` | another run, server or `--watch` on this checkout | wait. `--force-unlock` only when the holder's container is gone |
| `the coverage probe failed on FILE (worker N): tests fail during the probe` | the suite fails under Juggernaut with no mutant: nested `ExUnit.run` inheriting `only_test_ids`/`max_failures` (notbrain run 3); a test reading git, which the sandbox lacks (notbot `20261201T005446Z-90d0`, the `bin/ci` test); config-dependent compile (notcomputer R-0.2-1) | run `mix test FILE` alone. If it fails, the suite is red: fix that first. If it passes alone, it is test isolation under Juggernaut: fix the test and say so |
| `tests fail with every mutant off` / `flaky baseline` | a real or flaky failure in the baseline: `Code.require_file` twice in one worker (notbrain run 5) | as above |
| `the baseline drifts on a fresh worker` | state left between tests: named tables or processes made on first use (notbrain run 4) | create them at test boot; list a supervisor in `lasting_supervisors` only when its state is meant to last |
| `worker N failed to boot (setup)` with `ecto.create … killed` | the shared Postgres was full (notbrain run 2: 86–104 of 100 connections held by other jobs) | wait for the database; set `connections: [budget: N]`. Never two heavy jobs on one database |
| `a worker did not boot within N ms` | host load | re-run once on a quiet host |
| `harness_error` mutants in `not_scored` (a control failed) | an order-dependent or flaky test (notbot E9-1, 20 boot-lane kills) | report it with the ids |
| `git cannot list the files of …` | a worktree whose gitdir is not mounted in the container | fix the mount |

Survivor statuses: `survived`; `no_coverage` (no test reaches it: write one, or the code is
dead); `timeout` under `timeouts: :survived` (often a loop the mutant makes unbounded, and
dependent on load: notcomputer `usage/ledger.ex:115` timed out in four runs and was killed
in 8.7 s on a quiet host); `integration_only` kills (for pure code, add the unit test).

## 6. Anti-patterns, each with the incident that showed it

| Anti-pattern | Incident | Instead |
| --- | --- | --- |
| Whole-tree release run (`--full`) | notbrain release lane `--full`: 19,901 mutants, stopped at 64 min. notcomputer 0.1.0: stopped at 7,816 of 21,485. Mutare 7–22 h | the core plus the files changed since the last tag; `--full` only on a person's request after `--dry-run` |
| Reading exit 3 as a test failure, or retrying it in a loop | the exit 3 taken as a failing test; notbot R9.3 exit 3 from one flaky control | read `error.message` and the table above; report it |
| Ignoring survivors because the run "passed" overall | notcomputer 0.2.0: `revocation.ex` at 77.4% passed on a combined 94.7% | per-file floors (`per: :file`); read every survivor |
| Trusting whole-suite kills | Mutare's `--max-failures 1` made a nested `ExUnit.run` fail on its own, so 1,674 kills proved nothing, and 55 mutants called killed were undetected (notbrain) | Juggernaut controls each kill. Give a nested `ExUnit.run` its own configuration |
| Re-running whole files for every round of test-writing | notcomputer release: 36 files, 6,423 mutants, 2 h 12 min, all re-run when 6 failed | `--since HEAD` or `inner` while writing, `mix juggernaut.check ID` per survivor, then one gate run |
| Claiming fixes that no mutation run checked | notcomputer 0.1.0: "the fixes were not re-run through mutation" | `verify` each new test |
| Concurrent heavy jobs on one Postgres | Mutare: 201 of 203 harness errors were `too_many_connections`. notbrain run 2. Three notbrain gate attempts lost a worker | one heavy job at a time (the shared lock), and a `connections` budget |
| Overriding the VM to get through | notbrain's gate ran with `ELIXIR_ERL_OPTIONS="+S 8"` | STANDARDS forbid it. Use `connections: [budget:]` and `workers` |
| Trusting timeouts under host load | notbrain run 7: `select.ex:112` timed out at 580–1430% host CPU; four `Pack` mutants timed out in run 9 | re-run once on a quiet host before writing tests for a timeout |
| Treating an inner or `--since` pass as the gate | the inner lane keeps one mutant per line outside core and controls nothing; notcomputer's rule that a line-scoped run never records a verdict | the gate before a handover |
| Calling a capped run a pass | `--budget` or `--max-mutants` leave `pending`: exit 1 `incomplete` | finish, or narrow the scope |
| Expecting reuse on a dirty tree, or after a doc-only commit | the cache is written only at a clean commit, and any tracked-file change drops it (section 2.5) | commit, then run the gate |
| Listing a memo in `lasting_servers` to stop restarts | the memo fixture: `scale/1` mutants survive and the gate fails | list only state that no later test reads |
| An agent acknowledging a claim or declaring warm-safe | refused for any actor starting `agent` | suggest the command to the person |

## 7. What "release lane --full" should mean for the not projects

Today `STANDARDS.md` "Releases" says: "Before the tag: `bin/ci` on the release branch,
Juggernaut's release lane `--full`, …". notbrain's `mix gates.mutation --full` maps that to
`--lane release` over every file under `lib`, `credo` and `gates`. That is the 19,901-mutant
run. It contradicts the owner's scope rule and the projects' own records. notbrain 0.1.0
("There is no full-tree run": the core at 100% plus the files changed since the review
baseline) and notcomputer ("What every release must pass": mutation on the decision core and
the files changed since the last release tag) both scoped their releases that way.

What the release run should prove is that nothing reused or declared warm-safe hides a
survivor in the scope a release changes, plus the decision core. That means:

- **lane** `release`: no reuse, and every boot-set mutant on a fresh boot;
- **scope**: the core files ∪ the files changed since the last release tag, each whole;
- **never** the whole tree, unless a person asks for a baseline for a stated reason, after a
  `--dry-run` count.

**Recommended wording for `STANDARDS.md` "Gates"** (a bullet under the table, replacing the
current mutation bullet's scope words):

> - Mutation (Juggernaut) proves the tests, on the decision core and the files changed since
>   the last release tag; untouched code is not mutated again. Every core mutant is killed;
>   every other changed file reaches at least 80% on its own; uncovered mutants fail;
>   timeouts count as survivors. Every survivor is killed by a test or carries a written
>   reason beside the code. After each edit the inner lane runs on the changed lines; it is
>   advisory and never a verdict. Before a tag the release lane (nothing reused, every
>   boot-set mutant on a fresh boot) runs on the same scope. A whole-tree run (`--full`) is
>   made only when a person asks for one, after `--dry-run` has shown its size.

and in "Releases", replace "Juggernaut's release lane `--full`" with:

> Juggernaut's release lane on the decision core and the files changed since the last
> release tag (never `--full`)

The projects' wrappers then need a release mode (a project change, not made here). For
example, `mix gates.mutation --release` would run
`mix juggernaut --lane release --files <core> --files <changed since GATES_BASE, less excluded>`,
and `--full` would stay for a person's explicit baseline. Juggernaut can make this one flag
(proposal 1 below).

## 8. Where Juggernaut should change

Each proposal is small. None weakens a gate.

1. **`--core`: add the core to any scope.** `JUGGERNAUT_BASE=v0.2.0 mix juggernaut --lane
   release --core` would be the release run in one invocation: the changed files plus every
   file `core` names, by file glob, or by module for module patterns. Today it takes `--files`
   lists built by hand (and `exclude` does not apply to them) or two runs, each paying the
   fixed cost.
2. **A size guard before the run.** When a plan exceeds `plan_limit` (a new key, default
   about 5,000 [E]), refuse with exit 2, giving the count, the top files and an estimate from
   history (the p50 by selection of earlier runs), unless `--size-ok` is passed. `--dry-run`
   should print the same estimate. That would have turned the 64-minute run into a
   two-second question.
3. **Narrow the default cache inputs, or say why the cache missed.** Under
   `cache_inputs: :tracked`, a CHANGELOG or docs edit drops the whole cache, and a modified
   doc stops the run writing it. Leave `*.md`, `docs/**` and `.github/**` out of `:tracked`
   by default, and add `summary.reused.miss` (for example
   `"globals: data files changed: CHANGELOG.md"`) and `summary.cache_written` with the reason
   when false (`"tree dirty: lib/x.ex"`). Agents can then see why a run was cold.
4. **A category for exit 3.** Add `error.category` (`lock`, `probe`, `baseline`, `drift`,
   `worker_boot`, `database`, `git`, `harness`) and `error.retry` (true for the lock and host
   load) to the error document and to `summary.error`. Agents would then act on a key, not
   by matching message text. This is not the probe's missing reason, which
   `fix/probe-failure-reason` adds; it is the layer above it.
5. **Test-only changes in `--changed`.** A weakened test changes no source file, so the
   changed scope never re-runs the code it guarded (notcomputer DECISIONS records this gap).
   The coverage index already maps tests to functions. `--changed` could add the functions
   whose covering tests changed since the base, and the gate would then catch a weakened
   test at the next merge.
6. **Skip the pool when nothing needs it.** A run whose results all come from the cache and
   whose coverage index is current still boots the pool (5.1 s in the self-run, 10–37 s on
   the projects). It could boot the pool only when a job remains.
7. **`--since REF` with `--files`.** They cannot be combined today, so notbrain's wrapper
   filters the report afterwards (`MutationScope.scoped/2`). Intersect them in the plan.
8. **Docs: tests that need the checkout.** The sandbox has no `.git`, and the mirror holds
   metamutants. A test that shells out to git (notbot's `bin/ci` test) fails the probe with
   exit 3. Say so in the boot-set guide, next to the nested `ExUnit.run` note, and name it in
   the probe's message when the failure mentions `not a git repository`.

## 9. What changed in the skill

The new skill (in `Juggernaut.Install.skill/0`) keeps the old one's correct parts: the
lanes, the output fields, warm and fresh, the integration lane, upgrading, and never
acknowledging. It adds what the incidents showed was missing:

- the owner's scope rule, and a release run on the core plus the files changed since the
  last tag, with `--full` only on a person's request;
- sizing with `--dry-run` before any run bigger than an edit, and the cost per selection;
- the cache rules (clean commit only; a tracked-file change drops it);
- one table of exit codes with actions, and the exit 3 messages with their causes;
- `incomplete` is not a pass, and an inner pass is not the gate;
- what to put in a handover.

The `AGENTS.md` section says the same in fewer lines.
