<h1 align="center">Juggernaut</h1>

<p align="center">
  <img src="https://raw.githubusercontent.com/holsee/juggernaut/main/assets/juggernaut.png" width="280" alt="Juggernaut logo: a dark armoured helmet with a glowing purple Elixir droplet on its brow">
</p>

<p align="center">
  <b>Fast mutation testing for Elixir, built for people and for coding agents.</b>
</p>

<p align="center">
  <a href="https://hex.pm/packages/juggernaut"><img src="https://img.shields.io/hexpm/v/juggernaut?color=7B2FBE" alt="Hex version"></a>
  <a href="https://hexdocs.pm/juggernaut"><img src="https://img.shields.io/badge/docs-hexdocs-7B2FBE" alt="Documentation on HexDocs"></a>
  <img src="https://img.shields.io/badge/elixir-1.20-4B275F" alt="Elixir 1.20">
  <img src="https://img.shields.io/badge/OTP-29-4B275F" alt="OTP 29">
  <a href="https://github.com/holsee/juggernaut/blob/main/LICENSE"><img src="https://img.shields.io/badge/licence-MIT-4B275F" alt="MIT licence"></a>
</p>

<p align="center">
  <a href="#quick-start">Quick start</a> ·
  <a href="#why-juggernaut">Why Juggernaut</a> ·
  <a href="#what-gets-mutated">What gets mutated</a> ·
  <a href="#for-coding-agents">For coding agents</a> ·
  <a href="#the-dashboard">Dashboard</a> ·
  <a href="https://hexdocs.pm/juggernaut">Docs</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/holsee/juggernaut/main/assets/dashboard-dark.png">
  <img src="https://raw.githubusercontent.com/holsee/juggernaut/main/assets/dashboard-light.png" alt="The Juggernaut dashboard: a gate run's verdict, mutant counts, scores, wall time and the score of each changed file against its threshold">
</picture>

Juggernaut changes your code in small ways (a `>` becomes `>=`, a `true` becomes `false`,
a clause is dropped) and checks that your tests notice. Each change is a *mutant*; a
mutant your tests fail on is *killed*, one they pass with has *survived*: a place where
the tests do not pin the behaviour down. Coverage tells you a line ran; mutation testing
tells you whether a test would notice if it were wrong.

## Why Juggernaut

- **11.7x faster than Mutare** on a cold gate of ten core files (3,899 s to 332 s), with
  the same 2,052 mutants killed. It compiles every mutant of a file once, switched on and
  off at run time, keeps a warm pool of test nodes instead of starting `mix test` per
  mutant, and runs only the tests that reach each mutant.
- **6.4x faster to a first verdict on a one-line change** (177 s to 28 s, measured at 0.2):
  `--since` mutates only the clauses that changed.
- **The same verdicts.** Paired mutant by mutant against Mutare on 2,002 mutants: no
  blocking differences.
- **Reuses what has not changed.** The edit loop (`--watch` without `--lane`, the inner
  lane) reuses every cached result, and a run the cache answers whole there boots no pool
  at all; the warm server keeps the pool booted between runs. A gate reuses the
  survivors, whose jobs do not run (a survivor's job runs every test that reaches it),
  but counts no cached kill: it measures each one again, its recorded killer first so it
  usually ends at that test, after the same baseline a `--no-cache` run runs. A gate
  whose results are mostly kills costs close to a `--no-cache` one.
- **Built for coding agents.** `--format agent` is one compact JSON document with each
  survivor's diff, source, the tests that ran and the command that re-checks it.
  `mix juggernaut.install --agents` writes the agent's instructions and skill.
- **Shows its working.** Every run is recorded: what changed, where the time went and how
  much reuse saved, each figure labelled as measured or recorded. The dashboard is one
  HTML file that makes no network requests.

It is the mutation gate of three Elixir and Phoenix projects, and of Juggernaut itself
(1,786 of 1,786 mutants killed). Every figure above comes from recorded runs in
[docs/benchmarks.md](https://github.com/holsee/juggernaut/blob/main/docs/benchmarks.md),
which also records the caveats: single runs on a shared host vary by about 5%.

## Quick start

```sh
mix igniter.install juggernaut   # or add the dependency by hand (below)
mix juggernaut                   # gate the functions changed against your base branch
mix juggernaut.explain ID        # one survivor in full, and why no test caught it
```

Write the test that tells the mutant from your code, then `mix juggernaut.check ID` to see
it killed. For a faster loop, `mix juggernaut --since HEAD~1` mutates only the clauses you
changed, and `mix juggernaut --watch` runs the inner lane (or the lane given) on every save.

Status: `0.6.1`, pre-1.0. Elixir 1.20, OTP 29.

## Install

With [Igniter](https://hex.pm/packages/igniter) in the project:

```sh
mix igniter.install juggernaut
```

This adds `{:juggernaut, "~> 0.6", only: [:dev, :test], runtime: false}`, writes a
`.juggernaut.exs` (Ecto projects get the Ecto query and schema macros as `raw_calls`), and ignores
`/_build/juggernaut/` unless `_build` is ignored already. Running it again changes
nothing. Options of `mix juggernaut.install`:

- `--agents` writes a marked section into `AGENTS.md` telling coding agents how to use
  Juggernaut (replaced in place on later runs; keep your own text outside the markers, as
  a section holding other text, or with no end marker, is left alone and the task stops
  with exit 2 naming the lines to move), and the agent skill
  `.claude/skills/juggernaut/SKILL.md`: how to choose a lane, read the agent output,
  kill survivors, tell when a fresh boot or the integration tests are needed, and what an
  agent never does (written again when it differs from the installed version's).
- `--from-mutare` converts the call routes of an existing `.mutare.exs`.

Without Igniter, add the dependency to `mix.exs` by hand:

```elixir
def deps do
  [
    {:juggernaut, "~> 0.6", only: [:dev, :test], runtime: false}
  ]
end
```

Everything else works without Igniter: `.juggernaut.exs` is optional, and
`mix juggernaut.install --agents` writes the agent guidance. The rest of the installer
then says how to add Igniter and exits 2.

Umbrella projects are not supported: one app of an umbrella cannot run on its own yet. Plain
apps can run from the umbrella root, with their code named in `paths` in `.juggernaut.exs`
(`paths: ["apps/my_app/lib"]`) and their tests in `test_paths` in the root `mix.exs`
(`test_paths: ["apps/my_app/test"]`). With the tests named only in `.juggernaut.exs`, no test
is loaded and every mutant is reported as `no_coverage`.

Upgrading from an earlier version, or using a read-only path dependency: see the
[upgrading guide](guides/upgrading.md).

## Configure

`.juggernaut.exs` is optional; every key has a default. The common ones:

```elixir
[
  paths: ["lib"],                                # what to mutate
  core: [MyApp.Billing, "lib/my_app/auth/**"],   # held to the core threshold
  thresholds: [core: 100, changed: 80, per: :file],
  base: "main",                                  # the git ref "changed" is measured against
  workers: :auto,                                # pool size
  timeouts: :killed,                             # :survived counts a kill only by timeout as a survivor
  no_coverage: :count,                           # :fail fails the gate on any mutant no test reaches
  raw_calls: [{Ecto.Query, :from}],              # arguments never mutated (Ecto: the guide lists them)
  env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}],  # per worker
  cache: true
]
```

The file is validated: a wrong key or value names the key, its path and what was
expected, and exits 2. Each worker gets its own `MIX_TEST_PARTITION`, so a Phoenix or Ecto
project's test database is per worker; the steps of your `test` alias (such as
`ecto.create`, `ecto.migrate`) run once per worker before its first job. Those databases are
kept for the next run; a throwaway checkout (a CI clone) should drop them when it is done
([how](guides/configuration.md#worker-databases-outlast-the-run)). A run refuses to
start while credential-like variables (`*_API_KEY`, `*TOKEN*`, `AWS_*`, ...) are set,
printing only their names (`refuse_env`). Every key, with its default, is described in
the [configuration guide](guides/configuration.md).

To keep a mutant out on purpose, say why in a comment:

```elixir
# juggernaut:ignore[string:empty] the empty suffix is covered by the parser tests
def suffix(text), do: text <> "!"

# juggernaut:ignore-start[collection] the order of words does not matter here
...
# juggernaut:ignore-end
```

`mutare:ignore` comments are read too, but that is deprecated: a run that honours one
warns (code `deprecated_ignore_prefix`), as 1.0 drops it from the default
`ignore_prefixes`. Rename them to `juggernaut:ignore` with a reason, or list
`"mutare:ignore"` in `ignore_prefixes` to keep them. New ignores are listed in every summary.

## What gets mutated

Juggernaut has 47 operator families, all on by default. Each mutant changes one thing in
your code; a test that fails then has killed it. The family is the name a report shows
(`mutatorName` in the JSON) and the name an ignore filter takes (`string`, or
`string:empty` for one variant). To run only some, list families or categories under
`operators:` in `.juggernaut.exs` (`:default` and `:all` both mean every family).

Unless a row says otherwise, a family mutates running code only: *guards* means it also
mutates inside `when`, *patterns* inside patterns.

| Category | Family | What it changes (before → after) |
| --- | --- | --- |
| operator | `arithmetic` (guards) | `+` → `-`, `-` → `+`, `*` → `/`, `/` → `*`, `div` ↔ `rem`, `-x` → `x`; not `a * 1`, `a / 1` |
| operator | `operand_swap` | `a - b` → `b - a`, for `-` `/` `**` `<>` `++` `--`, `div`, `rem`, `Date.compare/2` and the other date and time comparisons, `Version.compare/2`, `MapSet.difference/2`, `MapSet.subset?/2` |
| operator | `bitwise` (guards) | `&&&` ↔ `\|\|\|`, `<<<` ↔ `>>>`, `band` ↔ `bor`, `bsl` ↔ `bsr`, `~~~x` → `x` |
| operator | `relational` (guards) | `>` → `>=`, `<`; `>=` → `>`, `<=`; `<` → `<=`, `>`; `<=` → `<`, `>=`; `==` ↔ `!=`; `===` ↔ `!==`; `a in b` → `not(a in b)` |
| operator | `strict_equality` (guards) | `===` → `==`, `!==` → `!=` |
| operator | `logical` (guards) | `and` ↔ `or`, `&&` ↔ `\|\|`, `not x` → `x`, `!x` → `x` |
| condition | `conditional` (guards) | a comparison or boolean expression → `true`, and → `false` |
| condition | `if_condition` | the condition of `if`, `unless` or a `cond` clause → `true`, and → `false` |
| literal | `integer` (guards) | `5` → `6`, `4`, `0`; `1` → `2`, `0`; `0` → `1`, `-1`; not in timeouts |
| literal | `boolean` (guards) | `true` ↔ `false` |
| literal | `float` (guards) | `1.5` → `2.5`, `0.5`, `0.0` |
| literal | `string` (guards, patterns) | `"abc"` → `""`, `"juggernaut"` (in a pattern, only `"juggernaut"`) |
| literal | `string_sigil` (guards) | `~s(abc)` → `""`, `"juggernaut"` |
| literal | `charlist` (guards) | `~c"abc"` → `~c""`, `~c"juggernaut"` |
| literal | `word_list` (guards) | `~w(a b)` → `~w()`, `~w(juggernaut)` |
| literal | `atom` (guards; patterns of `case`, `receive`, `fn`, `with` and `for` clauses, not function heads) | `:foo` → `:juggernaut`, `foo: 1` → `juggernaut: 1`; never `true`, `false`, `nil`, `:ok`, `:error`, `:cont`, `:halt`, `:lt`, `:gt` |
| literal | `convention` (guards, patterns) | `{:ok, x}` ↔ `{:error, x}`, `{:cont, a}` ↔ `{:halt, a}`, `:lt` ↔ `:gt` |
| literal | `list` (guards) | `a ++ b` ↔ `a -- b`, `[1, 2]` → `[]` |
| literal | `map` (guards) | `%{a: 1}` → `%{}`; not map updates or patterns |
| literal | `tuple` (guards) | `{:ok, x}` → `{}`; not patterns |
| literal | `bitstring` (guards) | `<<1, 2>>` → `<<>>`; not strings or patterns |
| literal | `bitstring_spec` | `x::utf8` → `x::utf16`, `x::utf32`, and the other encodings and endiannesses |
| literal | `regex` | `~r/^a+\d$/`: the whole pattern (`~r//`, `~r/juggernaut/`), an anchor dropped, a class flipped (`\d` ↔ `\D`, `[..]` ↔ `[^..]`), `.` ↔ `\.`, a quantifier changed, made lazy, a branch or a modifier dropped; only candidates that compile |
| literal | `datetime` | `~D[2024-01-31]` → `~D[2024-02-01]` (`~N`, `~U` too), `~T[12:00:00]` → `~T[12:00:01]` |
| literal | `alias` | a module used as a value, `Foo.Bar` → `Juggernaut.Sentinel` |
| call | `collection` | `Enum`: `filter` ↔ `reject`, `all?` ↔ `any?`, `min` ↔ `max`, `min_by` ↔ `max_by`, `take` ↔ `drop`, `take_while` ↔ `drop_while`, `take_every` ↔ `drop_every`, `sum` ↔ `product`; the matching pairs on `Map`, `Keyword`, `Stream`, `MapSet`; `List.first` ↔ `List.last`, `List.foldl` ↔ `List.foldr` |
| call | `collection_arity` | `Enum.sort(xs)` → `Enum.reverse(xs)` (and `sort_by`), `Enum.reverse(xs)` → `Enum.sort(xs)`, `Enum.count(xs, f)` → `Enum.count(xs)`, `Access.get_and_update(d, k, f)` → `Access.get(d, k)` |
| call | `string_call` | `String`: `starts_with?` ↔ `ends_with?`, `upcase` ↔ `downcase`, `first` ↔ `last`, the `_leading` ↔ `_trailing` and `_prefix` ↔ `_suffix` pairs, `graphemes` ↔ `codepoints`; `String.equivalent?(a, b)` → `a == b` |
| call | `string_byte` | `String.length(s)` → `byte_size(s)` |
| call | `map_keyword` | `Map` and `Keyword` at arity 3: `put` → `put_new`, `replace`; `put_new` → `put`, `replace`; `replace` → `put`, `put_new`, `replace!` |
| call | `keyword_delete` | `Keyword.delete/2` ↔ `Keyword.delete_first/2` |
| call | `map_set` | `MapSet.union` ↔ `MapSet.intersection` |
| call | `period_boundary` | `Date.beginning_of_month` ↔ `end_of_month`, `beginning_of_week` ↔ `end_of_week`, `NaiveDateTime.beginning_of_day` ↔ `end_of_day` |
| call | `temporal_order` | `before?` ↔ `after?` on `Date`, `Time`, `DateTime`, `NaiveDateTime` |
| call | `call_removal` (in guards, only `abs`) | a transforming call replaced by its first argument: `Enum.sort(xs)` → `xs`, `xs \|> String.trim()` → `xs` (`Enum`, `Stream`, `List`, `Map`, `Keyword`, `String`, `URI` and Kernel transforms) |
| call | `default_drop` | a trailing optional argument dropped: `Map.get(m, k, 0)` → `Map.get(m, k)`, `Enum.join(xs, ", ")` → `Enum.join(xs)`; not when it already equals the default |
| call | `mode_swap` | a time unit moved to its neighbours: `System.monotonic_time(:millisecond)` → `:second`, `:microsecond`; `Enum.sort(xs, :asc)` ↔ `:desc` |
| call | `numeric` (guards) | `min` ↔ `max`, `round` ↔ `trunc`, `ceil` ↔ `floor`, `Float.ceil` ↔ `Float.floor` |
| call | `math` | `:math.sin` ↔ `:math.cos` and the other trigonometric pairs; `log`, `log2` and `log10` each → the other two; `:math.pi()` → `3.0` |
| call | `integer_call` (guards) | `Integer.mod` ↔ `Integer.floor_div`, `Integer.is_even` ↔ `Integer.is_odd` |
| function | `return_value` | each return path of a function that is not a literal, a boolean expression, a control form or a raise: an arithmetic result (`a + b`, `div(a, b)`, `abs(x)`) → `0`, `1`; `a <> b` → `""`, `"juggernaut"`; `a ++ b` → `[]`, `[:juggernaut]`; anything else → `nil`, `:juggernaut` |
| pattern | `pattern_swap` (patterns only) | two variables swapped: `{a, b}` → `{b, a}`, `%{x: a, y: b}` → `%{x: b, y: a}` |
| pattern | `pattern_wildcard` (patterns only) | a repeated variable loosened: `{x, x}` → `{_, x}`, `{x, _}` |
| clause | `rescue_type` | `rescue e in [A, B]` → `e in A`, and `e in B`; one of several `rescue` clauses dropped |
| clause | `guard_drop` (guards only) | `def f(x) when is_list(x)` → `def f(x)`, and the same in `case`, `receive`, `fn`; only when no other mutant lies inside the guard |
| clause | `clause_drop` | one clause of a multi-clause `def` or `defp` removed |
| otp | `genserver` | the replies of `handle_call`, `handle_cast`, `handle_info`, `handle_continue`: `{:reply, r, s}` → `{:noreply, s}`, `{:noreply, s}` → `{:stop, :normal, s}`, `{:stop, reason, s}` → `{:noreply, s}` |

### What is never mutated

Juggernaut mutates the function clauses written at a module's top level (`def`, `defp` and
the like). Code that only becomes a function at compile time, or never runs as one,
offers no mutant:

- functions that a `for` or an `if` in the module body defines;
- functions defined through a project's own `def`-like macros;
- the code inside a `__using__` quote (it is mutated in no module that `use`s it);
- `defguard` bodies;
- struct defaults (`defstruct`) and schema field defaults (Ecto's `field ..., default:`);
- EEx templates and HEEx (`~H`).

Nor is the grammar of `Ecto.Query`'s macros, whose mutants would not compile: a binding
(`o in "orders"`, where only the source is mutated), a binding list (`[o]`), a join's
qualifier (`:inner`), and the keys of `from/2`'s clauses, a join's options, an ordering
(`asc:`, `desc:`) and an update (`set:`). Inside a query, neither is a fragment's SQL
(`fragment("lower(?)", o.name)`) nor the unit of `ago`, `from_now`, `datetime_add` or
`date_add` (`"day"`). The expressions under those keys are mutated unless the macro is in
`raw_calls`.

A test can stop checking such code and no run will notice. A file in scope with no
scored mutant fails no rule, so a core file made only of such code passes with
`Mutants 0`: check what a scope plans with `--dry-run`.

## Run

```sh
mix juggernaut                          # gate: functions in files changed vs base, and the code changed tests cover
mix juggernaut --full                   # every file under paths
mix juggernaut --files lib/my_app/billing.ex
mix juggernaut --since HEAD~3           # only the clauses changed since a ref
mix juggernaut --since main --files lib/my_app/billing.ex   # only its clauses changed since main
mix juggernaut --lane release --core --since v0.3.0   # before a tag: the core, plus the clauses changed since it
JUGGERNAUT_BASE=v0.3.0 mix juggernaut --lane release --core   # wider: the files changed since it whole, plus what changed tests cover
JUGGERNAUT_BASE=v0.3.0 mix juggernaut --lane release --core --fail-on-empty   # the same, failing if it measured nothing
mix juggernaut --lane inner             # fast, advisory: changed clauses, fail fast, only timeout kills controlled
mix juggernaut --lane release --full    # everything, nothing reused
mix juggernaut --dry-run --full         # list the mutants and estimate the time; run nothing
```

The default scope also takes the functions that each test file changed since the base
was ever seen to cover (from the coverage index, `_build/juggernaut/coverage`), so a
commit that weakens a test without touching the code still runs the code it guarded,
however often the gate runs and whatever ran before it. Every run adds what it sees to
the index, but a run over some files (the default scope, `--files`, `--core`, `--since`)
learns nothing of what a test covers in the others. Only a `--full` run does. Build a
whole index on the base with

```sh
mix juggernaut --full --max-mutants 1   # exits 1 (incomplete): it probes every test, then runs one mutant
```

and again now and then, such as at each release, and after a source file moved there or the
config changed what is mutated (a changed test is warned of until then): see
[the coverage index](guides/configuration.md#the-coverage-index).

A changed test whose content at the base no `--full` run probed, as in a fresh clone, is
not known, so it is followed by name too: it gives its conventional source file
(`test/a/b_test.exs` gives `lib/a/b.ex`), whole, or nothing when no source file has its
name. That is a guess, so the run warns of each such test (`test_followed_by_name`) and
lists it, with the files its name gave, in every summary. A renamed test whose old path
the index has seen is followed by that path instead, with no warning. `--require-index`
(or `require_index: true` in `.juggernaut.exs`; `--no-require-index` turns it off for one
run) refuses, with exit 2, such a test that existed at the base when no `--full` run
probed any content of it but the current one: what it covered is lost. A test added since
the base had none to lose, so it is followed by name, never refused and not warned of.
`--since` follows no tests, so it is unaffected.

A change that can weaken every test without touching a source or test file (test support
or another non-test file under the test paths, the config, `mix.exs`, `mix.lock`,
`.juggernaut.exs` or `.gates.exs`) adds the core, as `--core` would, with a warning naming
the file. The [upgrading guide](guides/upgrading.md) lists the changes that still do not,
such as fakes in a path dependency.

`--core` adds the decision core (`core` in `.juggernaut.exs`) to any scope: every file a
core glob names, whole, and the core modules' functions (the whole file when every module
in it is core). A release run on the core plus the files changed since the last tag is
one command. It is a usage error when `core` is empty or one of its patterns names no file
under `paths` (less `exclude`).

Lanes: `inner` for the edit loop (advisory, reads the cache), `gate` (the default: every
operator, kills re-checked without the mutant, core survivors re-checked on a fresh
worker, cache read and written on a clean committed tree), `release` (no reuse).

A plan of more than `plan_limit` mutants (default 5,000) is refused before anything
compiles, with exit 2, the count, the largest files and an estimate of the time from your
run history; narrow the scope, or pass `--size-ok` to run it anyway. `--dry-run` prints
the same estimate, which is a lower bound: it leaves out the boot lane when the recorded
runs had none.

Every mutant of a file is compiled at once. When that fails and the errors cannot be pinned
on mutants, the file's mutants are compiled in groups to find those that do not compile,
within a budget of `bisect` compiles per function (default 32), so a function whose
mutants do not compile cannot use up the budget of the others in its file, and of
`bisect_file` compiles for the whole file (default 128), so a file of many such functions
cannot hold up the build. A mutant proven
not to compile is a compile error; those not proven either way when the budget runs out
are *unproven*, as are those whose function cannot be lifted. Neither is scored, but the
code behind an unproven mutant was never tested, so the summary counts unproven mutants
per file (an `Unproven` row) and the run lists them on stderr, core files first, in every
format, and a core file with one fails the gate (the rule `unproven`): a core score never
rests on code no test was shown to catch. `unproven: :warn` only warns, as 0.5.2 did. The
usual cause is a macro's own language being mutated, such as an Ecto query: list the macro
in `raw_calls` (see the [configuration guide](guides/configuration.md#what-to-mutate)).
A mutant is also unproven when its worker died by a signal twice (the OOM killer, a CI
timeout, `pkill`), or when a kill that rests only on a timeout did not repeat when it was
confirmed or could not be checked; those can make the run incomplete (exit 1) when the
run would fail with them counted as survived.

Other flags: `--fail-fast`, `--max-mutants N` and `--budget 5m` (what is left is reported
as not run, never dropped silently), `--workers N`, `--no-cache` (neither reads nor writes
the cache; the release lane never does, so there it changes nothing), `--seed N`, `--page N`
and `--per-page N`, `--output PATH`, `--strict-ignores`, `--require-index`, `--no-server`, `--size-ok`, and `--fail-on-empty` (exit 1 for a run that
scored no mutant, a core file that scored none, or a `--changed` or `--since` run that
compared HEAD with itself, its base HEAD and nothing uncommitted; for a release run that must test something). It is off by default in every lane,
the release lane too: on by default it would fail a release run that passed on 0.5.2 when
the core holds a file of only structs. Add it to your release command to turn it on. `mix
help juggernaut` lists them all; every task takes `--help`.

Output formats (`--format`, or `JUGGERNAUT_FORMAT`):

| Format | For |
| --- | --- |
| `human` | the terminal: a progress line, each survivor as it is found (diff, tests that ran, the command that re-checks it), then the summary |
| `agent` | one compact JSON document for coding agents (below) |
| `json` | the [mutation-testing-elements](https://github.com/stryker-mutator/mutation-testing-elements) report |
| `markdown` | pull requests and CI step summaries |
| `github` | GitHub Actions annotations on the survivors' lines |

`--stream` writes one JSON event per line as the run goes (with `--format agent` the last
line is the agent document). Machine formats write only their document to stdout.

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | the gate passed, or a read-only task succeeded |
| 1 | the gate failed, or the run is incomplete (mutants left unrun, or left unproven where the gate would fail with them survived) |
| 2 | usage or configuration error: nothing was scored |
| 3 | infrastructure or harness error: never a verdict |
| 143, 131 | stopped by SIGTERM (`docker stop`, a cancelled job) or SIGQUIT: never a verdict |

Stop a run with SIGTERM, not SIGINT: without a terminal, SIGINT ends it with status 0, which
is then not a pass (see the [agent output guide](guides/agent-output.md)).

## Tasks

| Task | What it does |
| --- | --- |
| `mix juggernaut` | run and gate (above) |
| `mix juggernaut.check ID...` | run the named mutants again now, typically after adding a test; exit 0 when all are killed (or not scored: ignored, equivalent, or `compile_error`, which no test ran against), exit 1 when one survived, no test covers it, or it was not decided (`unproven`, `pending`), with the reason |
| `mix juggernaut.explain ID` | one mutant in full: diff, source, status and kill kind, the killing test or the tests that passed, why they were chosen, the nearest miss |
| `mix juggernaut.survivors` | a recorded run's survivors, grouped (`--group-by file\|module\|operator`), paged, `--core-only` |
| `mix juggernaut.history` | one line per run, newest first, with trends of score, mutants, wall time and reuse |
| `mix juggernaut.profile [RUN]` | where a run's time went: phases, job time by test selection, fallbacks, slow tests, workers, recycles, reuse |
| `mix juggernaut.compare A B` | two runs mutant by mutant; `--mutare REPORT.json` compares with a Mutare or Stryker report |
| `mix juggernaut.report` | writes the HTML dashboard (below) |
| `mix juggernaut.triage ID --equivalent --reason TEXT` | records that a survivor is equivalent; `--list`, `--revoke ID`, `--ack ID --as NAME` |
| `mix juggernaut.advise [RUN]` | which mutants need a fresh boot or the integration tests, test files that behave unlike their lane, the code seams that would make them cheaper; `--verify` runs boot-set mutants warm and fresh; `--warm-safe`, `--ack`, `--revoke`, `--declarations` manage warm-safe declarations |
| `mix juggernaut.server` | the warm server (below); `--status`, `--stop` |
| `mix juggernaut.install` | the Igniter installer (above) |

A mutant id looks like `Grant.check/2:relational:4be1c09`. Any task accepts the whole id,
its hash (`4be1c09`) or a unique prefix of four or more characters. `--run` takes a run
id, `latest` (the default) or `latest~N`.

Triage claims live in `.juggernaut.triage.json`, which you commit. A claim lapses when the
function it is about changes. A claim on core code needs a human's `--ack`; an
acknowledgement from an actor whose name starts with `agent` is refused.

Code that runs while the app starts (the boot set) is judged on a fresh boot per mutant.
`mix juggernaut.advise` says which mutants need one, and how to declare a function
warm-safe: see [boot set, seams and warm-safe declarations](guides/boot-set.md), which
also covers tests that call `ExUnit.run/0` themselves.

## The warm server and `--watch`

```sh
mix juggernaut.server            # in one terminal; Ctrl-C, --stop or --idle-timeout ends it
mix juggernaut --files lib/a.ex  # elsewhere: attaches; same output and exit code but for the known warm gaps
mix juggernaut --watch           # starts or attaches; a run on every saved change, inner lane unless --lane
```

The server keeps one pool of workers between runs. The workers boot with the first run
and afterwards only load the code a later run's compile changed, so a run attached to a
warm server skips the pool boot (measured on the `plain_lib` fixture: 1.7 s cold, 2 ms
warm). Requests queue first in, first out, and a client waiting behind another is told
its position. The server holds the checkout's lock, so there is never a second pool: a
`--no-server` run while it is up exits 3. It listens on 127.0.0.1 only, and every request
carries the token in `_build/juggernaut/server/token`. Each request loads
`.juggernaut.exs` again and checks the client's variable names against `refuse_env`; a
change to `.juggernaut.exs`, `mix.lock`, `mix.exs`, anything under `config/` or `priv/`
(git-ignored files included), a test file, a data file, a named document, an in-repo path
dependency or a `cache_env` value gets a fresh pool, so an attached run always sees the
same config as a standalone one. A worker boots again, instead of loading the new code,
when a changed module ran as it started, was loaded from memory (`Mimic.copy/1`), or is one
a test file was compiled against (a macro, a struct, a doctested module, its docs
included); when a module was added to the project or deleted; and when a file a test file
read as it compiled changed (a document it doctests, an `@external_resource`): a warm run
measures what a fresh one would. An edit that adds or removes a mutant renumbers the
mutants of the files after it in the run, so a worker whose start ran one of those files,
or whose test files were compiled against one, boots again too; the recycle says
`renumbered`.

A warm run never writes the cache (in the gate or inner lane it reads it; the release lane
and `--no-cache` read nothing): every run on a pool reused from an earlier request, in any
lane, reports `cache_written` false with the reason `a warm run does not
write the cache`, and only the run that booted the pool writes as a cold run does. A
`--watch` run with no lane given is in the inner lane. A warm verdict is for the edit
loop: before any verdict run (the gate, the release lane before a tag, `--no-cache`),
stop the server (`mix juggernaut.server --stop`), or take the verdict from CI. Known
gaps, where a warm run gives a result a fresh one would not, include a module moved to
another file with its code unchanged, an edit to a persisted attribute (one read through
`__info__(:attributes)`), project code that `config/runtime.exs` calls, and a document a
`doctest_file` wildcard newly matches.

## Use with an AI agent

Juggernaut ships an [agent skill](https://github.com/holsee/juggernaut/blob/main/skills/juggernaut/SKILL.md) that tells a coding agent
which run to make when, how to size it, how to read the result and every exit code, and
how to kill survivors. Install it either way; both give the same file.

```sh
# From the Hex package, with the AGENTS.md section (.claude/skills/juggernaut/SKILL.md):
mix juggernaut.install --agents

# From GitHub, for any agent the GitHub CLI supports (gh 2.102 or later, preview):
gh skill install holsee/juggernaut juggernaut --agent claude-code
```

`mix juggernaut.install --agents` writes the skill of the Juggernaut version you depend
on, and writes it again after an upgrade. `gh skill install` takes the skill of the latest
tagged release (pin one with `juggernaut@v0.6.1`), adds its own tracking metadata to the
frontmatter, and `gh skill update juggernaut` refreshes it.

## For coding agents

Set `JUGGERNAUT_FORMAT=agent` (and `JUGGERNAUT_ACTOR=agent:<name>`, recorded with each
run). The loop:

1. `mix juggernaut --lane inner` after an edit (or keep `mix juggernaut --watch` open).
2. Read `summary` first: `verdict`, `exit_code`, `counts`, `failures` (each rule that
   failed, with file and threshold), `new_ignores`, `triage_claims`.
3. For each entry of `survivors`: `diff`, `excerpt` (the function's source), `tests_ran`
   (tests that ran with the mutant on and passed, with `file:line`),
   `suggested_test_file` (`nearest_miss` is always `null` today). Write the test that
   tells the two versions apart.
4. Run the survivor's `verify` command (`mix juggernaut.check <hash> --format agent`):
   exit 0 means the new test kills it; exit 1 with `status: "unproven"` or `"pending"`
   means it was not decided, and `reason` says why. With a server running it answers from
   the warm pool.
5. If `page.more` is not 0, `page.next` is the command for the next page: nothing is cut
   silently. `not_scored` lists the mutants that could not be judged (compile or harness
   errors, unproven mutants, mutants left unrun) with the reason.
6. `mix juggernaut.advise --format agent` when runs are slow or survivors sit behind
   `suite`, `file` or `boot` selections: its `seams` and `misclassified` say what to
   change; `next` holds the commands an agent may run, `for_a_person` those it must not.

Scope runs to the decision core and what changed. Before anything bigger than an edit,
count the mutants with `--dry-run`, and take a plan over `plan_limit` to a person rather
than pass `--size-ok`; before a tag, run
`mix juggernaut --lane release --core --since <last tag>` (the core plus the clauses
changed since the tag; it misses a weakened test, which the wider
`JUGGERNAUT_BASE=<last tag> mix juggernaut --lane release --core` catches by taking the
changed files whole and the code changed tests cover, at more mutants), and leave `--full` (every file) to a person who asks for it. A run
cut by `--budget` or `--max-mutants` is `incomplete`, never a pass.

Before any verdict run (the gate before a handover or merge, the release lane before a
tag, or `--no-cache`), stop the server with `mix juggernaut.server --stop`, or take the
verdict from CI. Do it every time: a run on a reused server pool says so
(`cache_written.reason` is `a warm run does not write the cache`) only once it has run.

Exit 3 is never a verdict about your tests: report it rather than change tests for it.
Do not add ignore comments or triage claims to make a gate pass without saying so; both
are listed in every summary for the people who review it.

Every key of the agent documents, the error document and the `--stream` events is
described in the [agent output guide](guides/agent-output.md).

## The dashboard

`mix juggernaut.report` writes `_build/juggernaut/report/index.html` (or `--output`): one
file with its styles, script and data inline that makes no network requests, so it can
be opened anywhere or attached to a CI build. Light and dark themes follow your system
(or the toggle), and it works on a phone.

- **Overview**: the verdict against each gate rule (as the run judged it), counts, kill
  kinds, survivors with the ones new since the previous run first, new ignores, triage
  claims, and trends of score, mutants, wall time and reuse over the history.
- **Code map**: files and their functions coloured by the share of survivors, core
  marked. Click a function to see its mutants.
- **Mutants**: filter by status, operator, file or function; the selected mutant's diff,
  status, kill kind, the tests that ran and its re-check command, and the source with a
  marker on each mutated line, opened at the mutant's line. Link to one with
  `index.html#inspector/<hash>`.
- **Tests**: tests that run in mutant jobs but never kill anything, and slow killers.
- **Performance**: phase clocks for this run and over the history, per-mutant job time by
  how its tests were chosen, fallbacks to a whole file or the suite and their causes,
  worker load, recycles and reuse.

Each figure says whether it was measured by the run or recorded by an earlier one.
Screenshots of every page and format, from real runs of the `genserver_app` fixture, are
in [docs/screenshots](https://github.com/holsee/juggernaut/tree/main/docs/screenshots).

## Data

Everything lives under `_build/juggernaut/`: `history/runs.ndjson` (one line per run:
commit, dirty-tree hash, config fingerprint, actor, phase clocks, counts), `runs/<id>/`
(every mutant and result of a run), `cache/` (reusable results), `coverage/`, `sandbox/`
(the mirror the mutants are compiled in; your working tree is never written) and
`server/`. Runs and phases emit `:telemetry` events under `[:juggernaut, ...]`
(`Juggernaut.Telemetry`). Every run says why its cache missed (`summary.reused.miss`) and what
it wrote (`summary.cache_written`); a commit that only touches the documentation (root
`*.md`, `docs/`, `.github/`) keeps the cache.

## Licence

MIT; see [LICENSE](LICENSE). Code adapted from Mutare 0.5.1 keeps its notice in
[NOTICE](NOTICE).

## Development

To work on Juggernaut itself, see [CONTRIBUTING.md](https://github.com/holsee/juggernaut/blob/main/CONTRIBUTING.md).
