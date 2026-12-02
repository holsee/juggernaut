# Boot set, seams and warm-safe declarations

Code that runs while the app starts (the boot set) is judged on a fresh boot per
mutant, since a warm worker booted with every mutant off. `mix juggernaut.advise` says
where that and other fallbacks come from: each mutant's category (`unit`, `startup`,
`integration`), test files that behave unlike their lane (`test_lanes`), and seams, the
code changes that would let specific tests judge the code on a warm worker. For each
boot-set function it compares the warm and fresh results the runs recorded (a gate
run records both for every boot-set mutant; `--verify` samples more). When every pair
agrees a person may declare the function warm-safe:

```sh
mix juggernaut.advise --warm-safe MyApp.Limits.limit/1 --reason "checked against constants"
```

The declaration goes in `.juggernaut.warm_safe.json` (commit it). The inner and gate
lanes then settle that function's boot-set mutants warm; the release lane always boots
them fresh. It lapses when the function changes, waits for `--ack` on core code, and is
refused, like an ack, to an actor whose name starts with `agent`.

## Tests that run ExUnit themselves

A test that calls `ExUnit.run/0` (a conformance runner, say) inherits the ExUnit
configuration of the job it runs in, and Juggernaut sets `only_test_ids` and
`max_failures` there to run the job's tests. The nested run then runs only the job's
selection, and stops at its first failure. Give the nested run its own configuration
(`ExUnit.configure/1` before it, and the old configuration put back after it).

## Tests that run git

Every job runs in the sandbox, `_build/juggernaut/sandbox/`: a mirror of the files git
lists for the project, with the mutants compiled in, and no `.git`. The tests run with the
sandbox as their working directory, so a test that runs `git` without a repository of its
own (`System.cmd("git", args)` with no `cd:`, a script that calls git, `git rev-parse
--show-toplevel` to find the project root) does not get the answer it gets under
`mix test`:

- When `_build` is a filesystem of its own (a Docker volume, as in most devcontainers),
  git stops at the mount: `fatal: not a git repository (or any parent up to mount point
  ...)`, `Stopping at filesystem boundary (GIT_DISCOVERY_ACROSS_FILESYSTEM not set)`.
  The test fails with every mutant off, and the run exits 3 (`the coverage probe failed
  on FILE`).
- Otherwise git walks up to the project's own repository. The test passes, but git
  answers about the checkout, not the sandbox: `--show-toplevel` names the project root,
  and `git ls-files` run in the sandbox lists nothing. The same test can then pass on a
  host and fail in a container.

Write such tests so they need no repository but their own:

1. Pass the path in. Code that runs git takes the repository directory as an argument,
   and the test makes one: `git init` in a `@tag :tmp_dir` directory, commit what it
   needs, and run git there (`System.cmd("git", args, cd: dir)`). It behaves the same
   under `mix test`, in the sandbox and in CI.
2. Set a ceiling. Set `GIT_CEILING_DIRECTORIES` to the directory above the test's
   repository, so a command run in the wrong place fails instead of reaching the
   project's repository, and unset any `GIT_DIR`, `GIT_WORK_TREE` or `GIT_INDEX_FILE`
   the suite inherited (a git hook sets them).
3. Cross the mount only where that is the intent. A test that must read the enclosing
   checkout (one that checks the release script, say) can set
   `GIT_DISCOVERY_ACROSS_FILESYSTEM=1` on its own command, knowing that git then reads
   the project's checkout and not the sandbox. To set it for every worker, add it to
   `env` in `.juggernaut.exs`, keeping the default entry, which a list given there
   replaces:

   ```elixir
   env: [
     {"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"},
     {"GIT_DISCOVERY_ACROSS_FILESYSTEM", "1"}
   ]
   ```
