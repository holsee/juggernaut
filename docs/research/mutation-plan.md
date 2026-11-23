# Revised plan: replace Mutare 0.5.1 with an in-house mutation runner, working name "Kill-loop", for notbot and notbrain

This is research only. No repo was edited, nothing was committed or installed, and no mutation run was started. This revision checked three critique facts against source:

- Mutare already turns type inference off and passes `--no-verification` (mutare `lib/mutare/sandbox/compiler_options.ex:16-24, 33-37, 110`).
- Its sandbox path is `System.tmp_dir!()` (`lib/mutare/sandbox.ex:288, 299`).
- `lib/notbot/config_commit.ex:27-30` memoises its value in `:persistent_term`.

The other line references come from the original plan and the three critiques, and were not re-checked here.

## What changed from the previous draft

**Rejected or only partly accepted:**

1. **"The fresh-peer boot lane is dearer than Mutare" (critique 1, A2).** Partly rejected. The boot lane now runs the whole suite, as Mutare does, and Mutare's suite run also requires every test file. So the cost is the same as Mutare's, not higher. The critique's main point is accepted: the boot lane gives no gain, and the D2 estimate no longer counts on one.
2. **"Run the control on every kill: it doubles the test work" (critique 1, A8).** Rejected for the gate and release lanes, because a false kill passes the gate. Accepted for the advisory inner lane, which now skips the control. A failing control now means "recycle the peer and rerun on a fresh one", not "in doubt" (critique 2, B5).
3. **Process-scoped activation, several mutants per VM (critique 3, item 15).** Weighed and rejected for now. Async tests and singleton processes that no test owns would need a global fallback, and mutants would then interfere with each other. Listed below as I33.

**Accepted:** every other critique is accepted. The main structural changes:

- **Window attribution is dropped.** Mutare's authors documented that method as unsafe. It is replaced by passing process labels along calls (the ServerCalls approach), keeping Mutare's rule that a hit from an unlabeled process sends the mutant to the whole file or suite.
- **New Stage A tunes Mutare first** (port ServerCalls, keep the sandbox between runs, one baseline run). It is the cheap test of the D2 and D3 hypotheses, and it gives a fair, same-commit baseline.
- **No in-memory per-module compile.** Compilation stays in Mix, inside a sandbox that is kept between runs, so incremental compile handles compile-time dependents.
- **Module pinning (I20) is dropped.**
- **The atomics switch (I4) is dropped** as a speed lever.
- **The per-test timeout (I15) is demoted.** No Timeout occurred in 0.1.0.
- **Per-job state is restored, not just checked:** app env, OS env and app-owned `persistent_term` values.
- **The cache footprint is recorded from the killing run itself** and hashed per function.
- **Parity is checked against a fresh Mutare run at a recorded commit**, not against the reports on disk, which carry no commit.

## 1. Diagnosis: where Mutare's time goes

**Main finding (measured):** compile is not the bottleneck. Mutare compiles one metamutant per file, once, with inference already off. The time goes to three costs that repeat.

**D1. A fresh `mix test` OS process for every mutant**

- Source: mutare `sandbox/command/invocation.ex:5-7, 165-172`. Each run also goes through the test alias with `ecto.create` and `ecto.migrate` (`notbot/mix.exs:117-125`).
- [M] notbot, selected-tests mutants: n=12,955, min 969 ms, median 1,776 ms, p90 2,887 ms, 29,748 worker-s.
- [M] notbrain: n=5,635, min 859 ms, median 1,223 ms.
- [E] Not measured: how much of that is boot and how much is test. Calling it "mostly boot" is an inference.

**D2. Whole-suite fallbacks**

- [M] notbot: 1,825 mutants (11.6%), median 13,450 ms, 47% of mutant worker time.
- [M] notbrain: 2,083 mutants (27%), 75% of mutant worker time.
- Cause (source):
  - Any hit from an unlabeled process sends the mutant to `:suite` (`runner/coverage_probe.ex:311-325`).
  - Mutare arms its recorder only in `test_helper`, after the app has started (`coverage/recorder.ex:472-490`).
- [M] The fallbacks fall into three groups. Their sizes are not measured.
  - **Boot or start-time sites.** Example: Catalog calls `Config.parse` at boot (`lib/notbot/bots/catalog.ex:97`). config.ex's 457 suite mutants have a median of only 1,514 ms. The release logs hold 264 "the target's application would not start with this mutation active" kills, 200 of them in config.ex. Duplicates across reruns are possible.
  - **Singleton call sites,** around 13-14 s each. Example: Comms.Policy runs inside the Gateway process (`lib/notbot/comms/gateway.ex:10, 35, 135`).
  - **Timer, cast and PubSub sites:** gateway, brain/client, ledger and others.
- [M] Precedent: notcomputer's 97-line ServerCalls extension cut fallbacks from 314 of 316 to 23, and the run from 1,092 s to 334 s (`notcomputer/CHANGELOG.md:71`). The extension is at `notcomputer/mutare_attribution/lib/notcomputer_mutare/server_calls.ex`.

**D3. Fixed cost on every invocation** (sandbox mirror, metamutant compile, 2 baselines and 1 probe, at `+S 2`)

- [M] notbot: about 3.5-3.8 min per run, 92.4 min over 24 runs, 41% of notbot's mutation wall time.
- [M] Small runs are almost all overhead:
  - B04: 38 mutants, 3m40 wall, 18 s of mutants.
  - R07: 89 mutants, 3m53 wall, 20 s.
- [M] Reruns: 40.9 of 71.7 min (57%) was overhead.
- [E] Inferred cause: `bin/dev:28` uses `docker run --rm` and mounts only /workspace, _build, deps and .hex, so the sandbox kept under `System.tmp_dir!()` is lost after every run.

**D4. Secondary costs**

- Poison recompiles: up to 25 rounds, each a whole-project compile (`runner/compile.ex:51`). Example: store.ex:97.
- DB connection churn: about 8 BEAMs each open and close a 4-connection pool per mutant. Two jobs at once exhaust connections (`docs/CONTRACTS.md:196`).
- [M] Effective parallelism was 7.4-8.0, so the 8 workers were saturated.
- [M] The whole release pass took 314.3 min, strictly serial.
- [M] The 3x-suite timeout cap never fired: there is no Timeout status in any report.

**D5. Correctness gap.** The tests that kill events.ex L48-49 were never selected (`docs/release-0.1.0-mutation.md:43`).

**D6. Probe skew [M]**

- The only serial suite run (gates5.log) took 889.1 s.
- Notbot.Bench.E5.TaskWriterTest accounts for 680.5 s of the 887.0 s of summed test time: L98 544,867 ms, L16 115,947 ms, L20 19,705 ms (gates5.log:2227-2229).
- 51 of 1,864 tests take 1 s or more, and they account for 791 s.

**D7. Baselines are not reproducible as stored [M]**

- The reports carry no commit field, and drive.sh records no SHA.
- 15 test files and 9 lib files changed during the release pass.
- [M] The only same-scope repeat is notbrain N06 against N06r: 606 mutants with identical statuses and testSelection. That puts the noise floor at roughly 0.

**Not measured anywhere:**

- the per-mutant split between boot and test time;
- how long compile, baseline and probe each take;
- Postgres max_connections;
- the size of each fallback group;
- the cost of a warm peer boot;
- the real full-tree mutant count (the "~50k" comes only from memory);
- any mutation row in an execution log.

## 2. Idea list

Each idea gives the mechanism, its effect, the risk and a verdict. Tags: M = measured, E = estimate.

**Stage A: tune Mutare first**

These give a cheap test of the hypotheses and a fair baseline.

- **A1. Port ServerCalls to notbot and notbrain through `.mutare.exs` `extensions:`.**
  - Effect: targets D2. E: large on the singleton call group, nothing on the boot and timer groups. M precedent: notcomputer.
  - Risk: low.
  - **ADOPT FIRST.**
- **A2. Keep Mutare's sandbox between runs** by pointing TMPDIR at a mounted volume, e.g. under `_build`.
  - Effect: tests the D3 inference. E: removes the mirror copy and most of the compile on reruns.
  - Needs a bin/dev change (Q6).
  - **ADOPT FIRST.**
- **A3. Use `--baseline-runs 1` in the gate lane.** `--since` already uses it. One argument. **ADOPT.**
- **A4. Contribute a persistent-worker mode upstream to Mutare**, as an alternative to a new package (Q1). **WEIGH.**

**Kill-loop engine**

- **I1. Warm `:peer` pool that re-enters ExUnit.**
  - Mechanism: per job, `ExUnit.configure(only_test_ids:, max_failures: 1, seed: <recorded>)` and `ExUnit.run(selected_modules_only)`.
    - Pass only the selected tests' modules: `ExUnit.run/1` re-adds each module and emits events for every excluded test (decompile notes at `exunit_decomp.txt:14-58, 200-300`).
  - Effect: removes D1. E: 2-10x on the selected-tests lane, not verified until S0 splits boot time from test time.
  - Risk: state leaks; re-entry after `:max_failures_reached` is unproven.
  - **ADOPT** (S3).
- **I2. Create and migrate once per peer; keep one pool open per peer.**
  - Effect: removes the alias work and the connection churn.
  - Risk: partition setup drift (N06), covered by I19.
  - **ADOPT.**
- **I3. Connection budget.**
  - Pool size comes from an env var in both `config/test.exs` files.
  - The budget counts every peer kind: warm, boot lane, confirmation, cold rerun and the idle server.
  - A DBConnection or Postgrex error at boot is a harness error, retried 4 times with backoff, and never a kill.
  - **ADOPT** (Q5, Q11).
- **I4. Atomics switch.** Its value is about zero: Mutare's `persistent_term` integer already avoids the global GC. **DROPPED** as a lever; keep Mutare's mechanism.
- **I5. Process-label attribution, replacing window attribution.**
  - Mechanism:
    - Sites record synchronously in the process that runs them, as Mutare does.
    - The label passes through `$callers` and, for GenServer calls, through the caller found from the `from` of the call (ServerCalls, generalised).
    - Hits from unlabeled processes (timers, casts, PubSub, polling) keep Mutare's rule: whole file if every hit is in one file's tests, otherwise suite.
    - `setup_all` and `on_exit` go to the whole file.
    - The probe runs concurrently, as Mutare's does. No serial probe is needed, so D6 does not apply.
  - Effect: targets the singleton-call group only. E: not counted until S5 measures the group sizes.
  - Risk: under-attribution gives false survivors. That is checked against the blocking class in S10.
  - **ADOPT** (S5).
- **I6. seq_trace and window attribution.** **REJECT.** Window attribution is the method Mutare rejected (`coverage.ex:64`, `coverage_probe.ex:14-16`); seq_trace is fragile and clashes with tests that trace.
- **I7. Boot lane.**
  - The recorder is armed before app start.
  - Every site in the boot set goes to the boot lane, even if tests also hit it.
  - The lane runs a fresh peer with the mutant set before app start, and runs the whole suite until a differential shows less is enough.
  - Effect: parity with Mutare's cost (about 264+ boot kills), no gain.
  - **ADOPT.** The in-VM restart variant stays LATER, behind a differential.
- **I8. Persistent sandbox mirror under the mounted `_build/killloop/sandbox`.**
  - Peers run there, never in /workspace. That protects the working tree from mutants that write files: 9 lib files call File.write, rm or rm_rf. It also keeps the clean-HEAD rule (`mutation_run.ex:151-158`).
  - Synced incrementally from lib, test, config and priv.
  - **ADOPT** (S2).
- **I9. Incremental metamutant compile through Mix in the persistent sandbox, replacing the in-memory per-module compile.**
  - Mix's manifest recompiles only changed modules and their compile-time dependents. That covers `__using__` and macros in `lib/notbot_web.ex` and `lib/notbot/core/schema.ex`, Phoenix `attr`/`slot`, and the `Application.compile_env` call at `router.ex:71`.
  - Changed beams are hot-loaded into warm peers between jobs with soft_purge; if a purge would kill a process, the peer is recycled.
  - Effect: removes most of D3's compile on reruns. E: the saving comes from caching, not from compiling in memory.
  - **ADOPT** (S6).
- **I10. Poison isolation per module, and the Ecto `^(case ...)` form.**
  - Must also handle the binding-drop case (`[d] -> []`), which a pin cannot fix.
  - **ADOPT** (S6).
- **I11. Diff planner: `git diff -U0` hunks mapped to the enclosing function clauses.**
  - Effect: inner-loop scope. M: Mutare's test phase for B04 and R07 was 18-20 s. The gain over today is the fixed cost (about 3.4 min) plus the warm-per-mutant factor, not the test phase.
  - **ADOPT** (S7).
- **I12. Per-mutant result cache.**
  - The footprint is recorded **from the killing run with the mutant active**, as the {module, fun/arity} set it executed, each hashed by function AST. It is not a per-module beam hash, which would invalidate every kill in the file.
  - Killed is reused while the killing test file and the footprint function hashes are unchanged.
  - Survived or NoCoverage is reused while no covering test changed and no new test covers the mutant.
  - Global invalidators: `weakening_patch?/2`, the config fingerprint, `priv/**`, `.devcontainer/Dockerfile` and mix.lock.
  - Written only on a clean HEAD. The inner lane only reads it. `--full` bypasses it.
  - Relationship to MutationCache: the per-file MutationCache (`cover/mutation-cache.json`) stays the first filter, and the per-mutant cache works inside a file it misses. On any doubt, nothing is reused.
  - Both caches are machine-local (`/cover/` is gitignored, `.gitignore:5`).
  - **ADOPT** (S7, property-tested).
- **I13. Stable site key:** {module, fun/arity, clause index, AST path, operator, replacement hash}. **ADOPT** with I12.
- **I14. Ordering and packing.**
  - The previous killer runs first, then the cheapest covering test.
  - Jobs are packed longest first (LPT) by recorded durations.
  - The probe is sharded by test id, not by module, so TaskWriterTest L98 does not decide the critical path.
  - **ADOPT.**
- **I15. Per-test deadline.** No measured speed value. **LATER**, as hygiene. Until then keep a conservative cap of 3x the pool's sharded baseline.
- **I16. Hang detection from site-hit counts.** **LATER.**
- **I17. Control run on kills in the gate and release lanes, on the same test set and seed.**
  - A failing control leads to a recycle and a fresh-peer rerun of that mutant; the verdict comes from the fresh peer.
  - The inner lane runs no control.
  - **ADOPT.**
- **I18. Restore between jobs, then check health.**
  - Restore, not just check:
    - app env snapshot per app;
    - `System.get_env`;
    - app-owned `persistent_term` keys and values (by app module prefix; e.g. `config_commit.ex:26-35`, `brain/client.ex:33, 126-127`).
  - Check, and recycle on drift:
    - registered names;
    - supervisor children and restart counts;
    - ETS table set, plus content checksums of named app tables (`reviews.ex:42`, `rotations.ex:17`, `secrets.ex:197`);
    - Logger level and handlers;
    - Ecto sandbox mode;
    - ExUnit config;
    - loaded-module set;
    - process and port counts.
  - A canary test runs every K jobs.
  - The false-positive rate is measured on pristine suites before any mutant runs.
  - **ADOPT** (S3).
- **I19. Mutare features carried over:**
  - flaky-baseline abort;
  - partition check (a sharded baseline proves every peer; this would have caught N06);
  - harness retries 2, boot retries 4;
  - suite_compile_error;
  - `kill_runs`;
  - a status mapping table, golden-tested: atom exhaustion is Killed; SIGKILL 137 and peer death from System.halt or :init.stop are classified explicitly; heap limited with a `+hmax` equivalent.
  - **ADOPT** (S3, S4).
- **I20. Pin each module's mutants to one worker.** **DROPPED.** It serialises single-file diffs. Every peer loads every schema, and the dispatcher range check stays.
- **I21. Arid-node rules and one mutant per line.** **Inner lane only**, never core (Q2). M (Google): median 820 to 77 to 7 mutants per changelist.
- **I22. Equivalent and duplicate detection (TCE).** **LATER**, report-only (Q3).
- **I23. Daemon and watch mode.**
  - One pool; attaching re-checks the secret-name and GATES_BASE refusals (`mutation_scope.ex:9, 53-72`), since bin/dev passes credential vars (`bin/dev:28`).
  - **ADOPT** (S9, Q9).
- **I24. Post-expansion abstract-form mutation.** **REJECT** as the primary layer: the mutant population would change and 0.1.0 parity would be lost.
- **I25. Ecto escaped-literal mutator.** **LATER.**
- **I26. `--shard k/n` with a merge step.** **LATER**; per-shard Postgres needs the operator's yes.
- **I27-I30. Sampling, E-selective operators, predictive mutation testing, weak and higher-order mutants.** **REJECT** for the gate.
- **I31. Dry-run mutant count for both repos.** **ADOPT** (S0).
- **I32. Execution-log row in both repos.** notbrain has no execution log yet.
  - Fields: commit plus dirty-tree hash, phase clocks, counts, recycles, kills in doubt, fallbacks by lane, peak pg_stat_activity.
  - **ADOPT.**
- **I33. Several mutants per VM through process-scoped activation.** **REJECT for now** (see the rejected critiques above).

## 3. Recommended architecture

**Layering**

- Unchanged: MutationScope, MutationVerdict, `MutationCache.weakening_patch?/2`, the clean-HEAD rules and the secret-name refusal.
- The only seam: the `mutare:` effect (`gates/mutation_run.ex:46`, called at :133) becomes `mutate: (plan -> status)`. `MutationScope.mutare_args/4` (`mutation_scope.ex:101-114`) becomes a plan builder.
- Packaging is Q1: a separate shared package, in-tree, or upstream.
- Runtime modules on the peer side live in a namespace that is never in mutation scope, so gates/ and credo/ mutants cannot mutate the runner.
- It runs only inside bin/dev.

**Components**

1. **Planner** (pure): diff to function targets; `--full` gives every function.
2. **Mutator**: Sourceror, source-level, all 45 Mutare families mapped, so the population is not chosen by kill rate. `# mutare:ignore[...]` keeps its prefix and family names as a compatibility contract, covering 36 annotations in notbot and 19 in notbrain. `--strict-ignores` is kept.
3. **Sandbox and schema** (I8, I9, I10): the persistent mirror, the incremental Mix compile with inference off and `--no-verification`, and hot-loading.
4. **Pool** (I1-I3, I18, I19):
   - N peers with cwd set to the sandbox, each with MIX_TEST_PARTITION=i set **before** its test files are required (`test/support/test_paths.ex:22` evaluates the partition at compile time; assert it).
   - test_helper reproduced exactly: `:credo` started, `assert_receive_timeout: 2_000`, Sandbox in `:manual` mode.
   - Each peer is proven by the sharded baseline (the partition check).
5. **Coverage index** (I5, I7): label attribution, the boot set, setup_all and on_exit sent to the whole file, and the unlabeled-to-file-or-suite rule. It is stored under `_build/killloop` and refreshed for each changed test file or footprint.
6. **Job runner**: ordering (I14); per job: restore, set the mutant, run, reset, control (gate lanes), health check; boot lane; status table.
7. **Result cache** (I12, I13).
8. **Reporter**:
   - mutation-testing-elements schema 1.0, plus testSelection `boot` and statusReason "reused: <key>".
   - Commit and dirty-tree hash in every report.
   - The verdict reads the merged set of cached and fresh results.
   - Writes the execution-log row.
9. **Server and watch mode** (I23): never two pools at once.

**Lanes**

- **Inner** (advisory):
  - changed functions only;
  - arid rules and one mutant per line;
  - cache read-only;
  - no control run;
  - survivors stream as they are found.
- **Gate**:
  - every operator, no arid rules;
  - cache on;
  - control on kills;
  - cold re-confirmation of survivors on core files;
  - the meaning of the gate is unchanged.
- **Release** (`--full`):
  - uncached;
  - one invocation instead of 24+8 batches;
  - one job at a time against nbdev-db.

**What a cold start costs (stated, not hidden)**

- A standalone gate run with no server pays N peer boots, N requires of the 178 test files, a sharded baseline and any stale probe refresh.
- The fixed cost is near zero only when the server is already warm.

## 4. Build slices

These are ordered and sized by what must be written and verified. There are no time estimates.

**S0. Measure** (read-only, or benchmarks the operator starts)

- Write a bin/dev script that measures:
  - a fresh `mix test --only` against a warm `ExUnit.run` for 10 recorded mutants (mutants off);
  - `ExUnit.run` with 1 module against all modules, with the snapshot on and off;
  - the cost of a cold peer boot;
  - memory per peer;
  - TaskWriterTest L98 in isolation;
  - the dry-run mutant count for both repos;
  - `SHOW max_connections`;
  - the baseline pass rate under the fixed seed across all 178 files.
- Also extract each report's commit, where possible, from drive.log and git history.
- Checkpoint: all of these recorded in both repos' execution logs.

**S1. Stage A: tune Mutare** (A1-A3)

- Write:
  - the ServerCalls port in both repos;
  - TMPDIR on a mounted volume (Q6);
  - `--baseline-runs 1` in the gate lane.
- Verify:
  - one operator-started, serialised Mutare run at a recorded commit on R01's core set and B04's set (Q7);
  - fallbacks split into boot, singleton-call and timer groups.
- Checkpoint: this report becomes **the parity baseline**, with N06/N06r as the noise-floor reference. Record the D2 and D3 deltas.

**S2. Persistent sandbox mirror for the new runner** (I8)

- Verify: a mutant that writes or deletes under cwd cannot touch /workspace, and HEAD stays clean before and after.

**S3. Warm-peer runner over Mutare's own metamutant and ids** (I1, I2, I3, I17, I18, I19)

- Verify:
  - the pristine suite twice in each peer, giving the recycle false-positive rate per 1,000 jobs;
  - a re-entry soak of alternating fail and pass jobs, including after max_failures;
  - a leaky-fixture recycle;
  - peak pg_stat_activity at or under the budget;
  - heap, ETS and atom growth per 1,000 jobs.
- Checkpoint: a row-by-row diff against S1's report, with the same ids. "Mutare Killed, Kill-loop Survived" on a core file is a **blocking** class. Every disagreement is confirmed cold: fresh process, mutant set, whole suite.

**S4. Reporter and gate wiring**

- Write the `mutare:` to `mutate:` swap, the plan builder, the status-table golden tests and the 49 test/gates references (notbot first, then notbrain).
- Verify: the existing gate tests pass after only the planned reference updates. The S3 report gives the same verdict as S1's.

**S5. Label attribution and boot lane** (I5, I7)

- Verify with fixtures: a GenServer call, a delayed cast, a timer, a boot-cached singleton, setup_all and on_exit. Determinism: run the probe twice and diff the site-to-test maps.
- Checkpoint:
  - fallback counts against S1 (not against the unattributed 0.1.0 runs);
  - no suite-lane kill in S1 becomes Survived;
  - events.ex L48-49's killing tests are now selected;
  - the boot-kill sites match.

**S6. Own mutator and incremental schema** (I9, I10, I13)

- Verify:
  - per-family inventory diff against Mutare on the 10 notbot and 17 notbrain core files, empty per family or each difference explained;
  - all 55 ignores resolve to the intended mutants;
  - store.ex:97, including the binding-drop case, compiles;
  - a zero-mutant schema passes the full suite;
  - known status changes listed up front (e.g. the 5 System.cmd harness errors in probe.ex become Killed).
- Checkpoint: fixed-cost phase time against D3, on R07's file set.

**S7. Diff planner and per-mutant cache** (I11, I12)

- Property tests:
  - an edit outside a function keeps its entries;
  - an edit to a function in the killing run's footprint invalidates that kill only;
  - a change to the killer test invalidates;
  - a weakening patch, priv/, the Dockerfile or the config fingerprint invalidates everything;
  - a deleted test removes its kills;
  - the inner lane never writes.
- Checkpoint: reuse ratio on a one-function edit and on a test-only edit; edit-to-verdict on replayed B04, R07, R11 and R13 diffs, against 3m40, 3m53, 4m13 and 4m46.

**S8. Lanes, LPT and inner-lane arid rules** (I14, I21)

- Verify: core files get every mutant in every lane; the gate-lane set equals S6's exhaustive set.

**S9. Server and watch mode** (I23)

- Verify:
  - an attached run gives the same result as a standalone run;
  - there is only ever one pool;
  - attaching re-checks the secret-name refusal.
- Checkpoint: save-to-first-verdict on a core file with zero peer boots, against the operator's target (Q12).

**S10. Differential and cutover**

- Run: replay the 0.1.0 scopes with `--full` at a recorded commit, one job at a time.
- Verify:
  - a stratified warm-against-cold differential: every mutant in modules that use `persistent_term`, ETS, app env, OS env or singletons, plus the 264 boot-kill sites, plus a random remainder;
  - a shuffled-order, shuffled-peer rerun;
  - core still at 100%;
  - the tool's own core passes CRAP (ideal 4, max 12) and 100% mutation, first under Mutare and then under itself.
- Migration checklist for both repos (frozen foundation files, Q13):
  - mix.exs: the dependency line, plus the `mutare: :test` preferred_envs entry (notbot :50, notbrain :48);
  - mix.lock;
  - `.mutare.exs` renamed to `.killloop.exs`. That changes the fingerprint, so all 28 cached files re-mutate once;
  - the gates.mutation.ex @verdict_inputs and @configuration lists (:36-37);
  - IsolatedTestPaths moduledocs;
  - CONTRACTS: notbot :195-196, notbrain :72-73 and :374-388;
  - CHANGELOG [Unreleased] in both repos;
  - docs/dependencies notes for `:peer`, ExUnit re-entry, `:code` purge and Sourceror;
  - memory and decision records: release-verification, the 0.1.0 decisions (call_routes carry over), code-quality-gates, board cards.
- The aliases `gates`, `gates.fast` and `precommit` need no change; precommit stays free of mutation. There is no CI to migrate.
- Whether Mutare stays as a dormant oracle is Q8.

**Metrics** (both tools, both repos):

- time to the first verdict line and to the full verdict;
- per-phase clocks;
- per-mutant percentiles by testSelection;
- fallback, boot-lane and reuse counts;
- recycles per 1,000 mutants;
- kills in doubt;
- peak pg_stat_activity against max_connections;
- memory per peer.

**Estimates (unverified until S0, S1 and S5):**

- 2-10x lower per-mutant cost on the selected-tests lane;
- the D2 gain limited to the singleton-call group (the boot group stays at Mutare's cost);
- fixed cost near zero only on a warm server.

## 5. Open questions for the operator

- **Q1.** Package form: a separate shared package (its own repo, CHANGELOG and SemVer), in-tree, or a persistent-worker mode contributed upstream to Mutare? Also its name.
- **Q2.** Arid rules in the inner lane only (recommended), or also in the gate? Ignored is outside @scored (`mutation_verdict.ex:25`), so the second option changes what the gate means.
- **Q3.** May TCE-proven equivalents ever leave the core denominator?
- **Q4.** Is an advisory sampled estimate for the full tree wanted at all?
- **Q5.** The pool_size change to an env var in both `config/test.exs` files, and the connection cap once S0 has read max_connections.
- **Q6.** The bin/dev change for a mounted TMPDIR or sandbox volume, and any compose or max_connections change. Each needs an explicit yes.
- **Q7.** Will you start serialised Mutare benchmark runs at a recorded commit, for S1 and later the cutover? Is "zero blocking-class disagreements, everything else confirmed cold" the cutover criterion?
- **Q8.** After cutover, does Mutare stay pinned as an oracle per release on core files, and as the engine for notcomputer until its port?
- **Q9.** Is a long-lived daemon that holds DB connections while idle acceptable?
- **Q10.** Order across repos: notbot first, then notbrain (recommended), then notcomputer.
- **Q11.** Confirm that a DB error at boot is never a kill. This changes a status relative to Mutare's behaviour under exhaustion.
- **Q12.** Set the inner-loop acceptance target, save-to-first-verdict on a B04-sized diff. This is a goal you set, not an estimate. Measured references: Mutare 3m40 wall, 18 s of mutants.
- **Q13.** Approve the changes to frozen foundation files: mix.exs, mix.lock, config/, `.mutare.exs`, gates/**, credo/**, test_helper.exs, test/gates/** (notbot CONTRACTS :21, notbrain :35).
- **Q14.** Does the "mutation as a merge gate" release rule accept per-mutant cache reuse, or must release-bound merges run uncached?

## Top ideas (ranked by speed bought)

1. **Persistent sandbox and incremental compile (A2, then I8 and I9).** Targets D3, which was measured at 41% of notbot's mutation wall time and 57% of rerun time. Small runs are about 95% overhead.
2. **Process-label attribution: port ServerCalls (A1), then generalise it (I5).** Targets D2, measured at 47% of notbot's and 75% of notbrain's mutant worker time. Precedent in notcomputer: fallbacks 314 to 23, run 1,092 s to 334 s. It does not help the boot group.
3. **Warm peer pool with create and migrate once (I1, I2).** Removes D1's measured floor of 0.86-1.7 s per mutant. The net gain is unverified until S0.
4. **Diff planner at function level plus the per-mutant cache (I11, I12).** Shrinks the inner loop and gate reruns to the changed functions.
5. **Daemon and watch mode (I23).** Pays pool boot and baseline once per session, so save-to-verdict needs no boot.
6. **Ordering and packing (I14).** Previous killer first, LPT by recorded duration, and probe sharding by test id, which removes the 680 s TaskWriterTest straggler from the critical path.
7. **Arid rules and one mutant per line in the inner lane (I21).** Google measured 820 to 7 mutants per changelist; advisory only.
8. **`--baseline-runs 1` in the gate lane (A3).** A one-argument change; it removes one of the two whole-suite baselines.

I wrote no new scratch files. The earlier research scratch is in C:/Users/holsee/AppData/Local/Temp/claude/e21ec4a12ed08e6b/a779dc71-8de8-49be-93fc-27170647430c/scratchpad/mut-research/
