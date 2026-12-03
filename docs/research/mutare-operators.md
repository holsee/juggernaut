# Mutare 0.5.1 operator families, mapped to Juggernaut

What Mutare 0.5.1 mutates, how its ignore comments and call routes work, and what each
family is called in Juggernaut. Read from Mutare's source (MIT). A path below is relative
to `mutare/lib/mutare/` in the unpacked 0.5.1 package. Hexdocs:
<https://hexdocs.pm/mutare/0.5.1/Mutare.Mutators.html>.

## Count: 47 families, not 45

The registry `Mutare.Mutators.@registry` (`mutators.ex:22-70`) lists **47** families. All
are on by default (`mutators.ex:5`, `:89-100`). The research plan (section 3, item 2) says
"45"; the source has 47, and this mapping covers all 47. Three of the 47 are
implemented inside Mutare's transform rather than as
`mutate` callbacks: `guard_drop`, `rescue_type` and `clause_drop` (`mutators.ex:72-85`).

## Naming rule for Juggernaut

**Juggernaut keeps every Mutare family name, and every variant label, exactly.** The
names are a compatibility contract:

- notbot has 36 `# mutare:ignore` annotations that use family names and variant labels,
  for example `[integer:pred, integer:zero, relational:>=]` and
  `[convention, atom, tuple, return_value]`. notbrain has 19.
- notbot's report history (`cover/mutation.json`) records `mutatorName` as the family
  atom, and `compare --mutare` pairs mutants by it (see
  `docs/dependencies/mutation-testing-elements.md`).

So the "Juggernaut operator" column below equals the Mutare family, written as an atom in
`.juggernaut.exs` (`operators: [:arithmetic, ...]`) and as a bare word in ignore filters.
The category column is new: it is for docs and dashboard grouping, and `operators:` can
also accept a category (for example `operators: [:literal]`) without breaking the
names. A future Juggernaut-only operator gets a new name, never a reused one.

Variant labels name the **replacement**, not the original. For an operator swap,
`op_swap_variant/3` returns the new operator (`mutator.ex:561-576`), so `[relational:>=]`
suppresses the mutants that turn something into `>=`. Labels are matched
case-insensitively (`mutator.ex:578-583`).

## Families

Columns: the registry key and module (`file:line` of `name/0`); what it changes; ignore
variant labels; the Juggernaut operator and category; notes for the engine.
"Guard-safe" means Mutare also mutates the site inside `when`.

### Operators

| # | Mutare family (module) | What it changes | Variants | Juggernaut | Notes |
| --- | --- | --- | --- | --- | --- |
| 1 | `arithmetic` (`mutators/arithmetic.ex:46`) | `+`↔`-`, `*`↔`/`, `div`↔`rem`, unary `-x`→`x` | `+ - * / div rem` | `:arithmetic` (operator) | Skips `-0`, and `a*1`/`a/1` swaps; keeps `x+0.0` (signed zero). Guard-safe for `div`/`rem`. |
| 2 | `operand_swap` (`mutators/operand_swap.ex:98`) | Reverses the first two operands of non-commutative `-`, `/`, `**`, `<>`, `++`, `--`, `div`, `rem`; and of `Date`/`Time`/`DateTime`/`NaiveDateTime` `before?/after?/compare/diff`, `Version.compare/2`, `MapSet.difference/2`, `MapSet.subset?/2` | none | `:operand_swap` (operator) | Skips identical operands. Relational ops excluded (covered by `relational`). Piped `Kernel.++` etc. included. |
| 3 | `bitwise` (`mutators/bitwise.ex:60`) | `&&&`↔`\|\|\|` (`band`↔`bor`), `<<<`↔`>>>` (`bsl`↔`bsr`), `~~~x`→`x` (`bnot`) | `&&& \|\|\| <<< >>>` | `:bitwise` (operator) | No `bxor`. Shift by literal 0 skipped. Guard-safe. |
| 4 | `relational` (`mutators/relational.ex:35`) | `>`→`>=`,`<`; `>=`→`>`,`<=`; `<`→`<=`,`>`; `<=`→`<`,`>=`; `==`↔`!=`; `===`↔`!==`; `in`→`not in` | `> >= < <= == != === !==` | `:relational` (operator) | Boundary plus reversal. Equality under `not`/`!` is left to `logical`. Guard-safe. |
| 5 | `strict_equality` (`mutators/strict_equality.ex:26`) | `===`→`==`, `!==`→`!=` (one-way) | `== !=` | `:strict_equality` (operator) | Tests the int/float distinction. Guard-safe. |
| 6 | `logical` (`mutators/logical.ex:25`) | `and`↔`or`, `&&`↔`\|\|`, `not x`→`x`, `!x`→`x` | `and or && \|\|` | `:logical` (operator) | `not not x`: outer strip only. Strict pair guard-safe. |
| 7 | `conditional` (`mutators/conditional.ex:36`) | A boolean-typed comparison/membership/connective expression → `true` and `false` | `true false` | `:conditional` (condition) | Roughly doubles mutants at every condition. Guard-safe. |
| 8 | `if_condition` (`mutators/if_condition.ex:20`) | Each `if`/`unless`/`cond` condition that is not a boolean operator → `true` and `false` | none | `:if_condition` (condition) | Bindings in `if`/`unless` conditions are hoisted; a binding `cond` condition is skipped. |

### Literals

| # | Mutare family (module) | What it changes | Variants | Juggernaut | Notes |
| --- | --- | --- | --- | --- | --- |
| 9 | `integer` (`mutators/integer_literal.ex:104`) | `n` → `n+1`, `n-1`, `0` (deduplicated) | `zero succ pred` | `:integer` (literal) | Runtime positions only. Skips timeout/duration argument positions (`argument_marks`). Highest-volume family. |
| 10 | `boolean` (`mutators/boolean_literal.ex:23`) | `true`↔`false` | `negate` | `:boolean` (literal) | Runtime positions only. |
| 11 | `float` (`mutators/float_literal.ex:16`) | `x` → `x+1.0`, `x-1.0`, `0.0` | `zero succ pred` | `:float` (literal) | `:skip_arguments` option. |
| 12 | `string` (`mutators/string_literal.ex:22`) | String (plain or interpolated) → `""` and `"mutare"` | `empty sentinel` | `:string` (literal) | Pattern positions keep only the sentinel. Juggernaut should use its own sentinel (`"juggernaut"`), so a parity compare matches on the operator and the `empty`/`sentinel` label, not the replacement text. |
| 13 | `string_sigil` (`mutators/string_sigil_literal.ex:24`) | `~s`/`~S` → `""` and `"mutare"` | `empty sentinel` | `:string_sigil` (literal) | Runtime positions only. |
| 14 | `charlist` (`mutators/charlist_literal.ex:24`) | `~c"…"`/`~C` (and interpolated `'…'`) → `~c""` and `~c"mutare"` | `empty sentinel` | `:charlist` (literal) | A plain `'…'` gets only the sentinel here (`list` gives the empty one). |
| 15 | `word_list` (`mutators/word_list_literal.ex:25`) | `~w`/`~W` → `~w()` and `~w(mutare)` | `empty sentinel` | `:word_list` (literal) | Interpolated `~w` skipped. Empty variant dropped on a guard `in` RHS. |
| 16 | `atom` (`mutators/atom_literal.ex:38`) | Literal atom → `:mutare` | none | `:atom` (literal) | Excludes `true/false/nil`, the convention atoms, block keys, struct fields, `for` options, and `:infinity` in timeout positions. `call_option_keys:` option. |
| 17 | `convention` (`mutators/convention_atom.ex:45`) | `{:ok,_}`↔`{:error,_}`, `{:cont,_}`↔`{:halt,_}`, `:lt`↔`:gt` | none | `:convention` (literal) | `pairs:` option adds project pairs. Skips `:ok` as the tail of a unit-returning function. Also in patterns. |
| 18 | `list` (`mutators/list.ex:18`) | `++`↔`--`; a non-empty list literal → `[]` | `++ -- empty` | `:list` (literal) | Collapse dropped on a guard `in` RHS. |
| 19 | `map` (`mutators/map_literal.ex:15`) | A non-empty `%{…}` → `%{}` | none | `:map` (literal) | Not map updates, struct field maps, or a guard `in` RHS. |
| 20 | `tuple` (`mutators/tuple_literal.ex:14`) | A non-empty tuple → `{}` | none | `:tuple` (literal) | Two AST shapes: a 2-tuple is a raw tuple in a `:__block__`. Patterns skipped. |
| 21 | `bitstring` (`mutators/bitstring_literal.ex:18`) | A non-empty `<<…>>` → `<<>>` | none | `:bitstring` (literal) | Not interpolated strings, sigil contents or patterns. |
| 22 | `bitstring_spec` (`mutators/bitstring_spec.ex:30`) | `utf8`/`utf16`/`utf32` → each other encoding; `big`↔`little` for utf16/32 (bare adds `little`) | none | `:bitstring_spec` (literal) | Runtime constructors only. Literal candidates with equal bytes are dropped. |
| 23 | `regex` (`mutators/regex_literal.ex:63`) | `~r`: whole pattern → `~r//` and `~r/mutare/`; anchors, character classes, dots, alternation branches, modifiers, quantifiers and bounds | `pattern anchor class dot quantifier laziness alternation modifier` | `:regex` (literal) | Largest family (690 lines). Non-interpolated sigils only. |
| 24 | `datetime` (`mutators/date_time_literal.ex:32`) | `~D`/`~N`/`~U` +1 day, `~T` +1 second | none | `:datetime` (literal) | Shifts backwards at year 9999. Each candidate is re-parsed. |
| 25 | `alias` (`mutators/alias_literal.ex:23`) | A module alias used as a value → `Mutare.Mutant` | none | `:alias` (literal) | Not call heads, struct names, directives or `defimpl` targets. Juggernaut's sentinel: a module guaranteed not to exist (for example `Juggernaut.Mutant`). |

### Calls

| # | Mutare family (module) | What it changes | Variants | Juggernaut | Notes |
| --- | --- | --- | --- | --- | --- |
| 26 | `collection` (`mutators/collection.ex:78`) | Renames to the complement: `Enum.filter`↔`reject`, `all?`↔`any?`, `min`↔`max`, `min_by`↔`max_by`, `take`↔`drop` (also `_while`, `_every`), `sum`↔`product`; `Map`/`Keyword` `filter`↔`reject`, `take`↔`drop`; `List.first`↔`last`, `foldl`↔`foldr`; `MapSet.filter`↔`reject`; `Stream` equivalents | none | `:collection` (call) | Name only, arity kept. Aliased and imported calls; a shadowing alias does not match. |
| 27 | `collection_arity` (`mutators/collection_arity.ex:37`) | `Enum.sort/1,2`→`reverse/1`, `reverse/1`→`sort/1`, `sort_by/2,3`→`reverse/1`, `count/2`→`count/1`, `count_until/3`→`/2`, `Access.get_and_update/3`→`Access.get/2` | none | `:collection_arity` (call) | Drops arguments. Piped calls included. |
| 28 | `string_call` (`mutators/string_call.ex:69`) | `String.starts_with?`↔`ends_with?`, `upcase`↔`downcase`, `trim_leading`↔`trim_trailing`, `replace_prefix`↔`replace_suffix`, `replace_leading`↔`replace_trailing`, `pad_leading`↔`pad_trailing`, `first`↔`last`, `graphemes`↔`codepoints`; `:string` and `:binary` pairs; `String.equivalent?(a,b)`→`a == b` | none | `:string_call` (call) | |
| 29 | `string_byte` (`mutators/string_byte.ex:19`) | `String.length(s)` → `byte_size(s)` (one-way) | none | `:string_byte` (call) | Shows whether non-ASCII input is tested. |
| 30 | `map_keyword` (`mutators/map_keyword.ex:44`) | `Map`/`Keyword` `/3`: `put`↔`put_new`, `put`↔`replace`, `put_new`↔`replace`, `replace`↔`replace!` | none | `:map_keyword` (call) | Used 4 times in notbot ignores. |
| 31 | `keyword_delete` (`mutators/keyword_delete.ex:26`) | `Keyword.delete/2`↔`Keyword.delete_first/2` | none | `:keyword_delete` (call) | |
| 32 | `map_set` (`mutators/map_set.ex:26`) | `MapSet.union`↔`MapSet.intersection` | none | `:map_set` (call) | Non-commutative `MapSet` calls belong to `operand_swap`. |
| 33 | `period_boundary` (`mutators/period_boundary.ex:32`) | `Date.beginning_of_month`↔`end_of_month`, `beginning_of_week`↔`end_of_week`, `NaiveDateTime.beginning_of_day`↔`end_of_day` | none | `:period_boundary` (call) | |
| 34 | `temporal_order` (`mutators/temporal_order.ex:26`) | `before?`↔`after?` on `Date`, `Time`, `DateTime`, `NaiveDateTime` | none | `:temporal_order` (call) | |
| 35 | `call_removal` (`mutators/call_removal.ex:146`) | Replaces a type-preserving transform call with its first argument: `Enum.sort/sort_by/reverse/shuffle/uniq/dedup/intersperse`, `Stream` equivalents, `List.flatten`, `Map`/`Keyword` `delete/drop/take`, `List.delete...`, `String.trim.../downcase/upcase/capitalize/reverse/normalize/pad.../slice`, `URI` codecs, period boundaries, `abs`, `binary_part`/`binary_slice`, Erlang `:string` transforms | none | `:call_removal` (call) | A pipe stage is removed (`xs \|> Enum.sort()` → `xs`). Guard-safe for `abs`. |
| 36 | `default_drop` (`mutators/default_drop.ex:93`) | Drops a trailing optional argument so the default applies: `Map.get/3`→`/2`, `Keyword.get/3`, `Access.get/3`, `pop`, `Enum.at/3`, `List.keyfind/4`, `_lazy`→non-lazy; `Float.round/ceil/floor/2`, `Integer` base, `Enum.join/2`, `String.pad_*/3`, `String.trim*/2` | none | `:default_drop` (call) | Skipped when the literal already equals the default. |
| 37 | `mode_swap` (`mutators/mode_swap.ex:207`) | Mode and unit atoms in stdlib calls: time units, truncate precision, clock units, unix units, shift keys, week start; `String` case modes, `normalize` forms, ISO 8601 `:extended`↔`:basic`, `URI` encodings; sort `:asc`↔`:desc`; `Base` `case:`, `Regex` `return:` and `on:` | none | `:mode_swap` (call) | Adjacent replacements in ordered sets; at most 2 per position. |
| 38 | `numeric` (`mutators/numeric.ex:59`) | `min`↔`max`, `round`↔`trunc`, `ceil`↔`floor`, `Float.ceil`↔`Float.floor`, `Float.max_finite`↔`min_finite` | none | `:numeric` (call) | Kernel forms guard-safe. |
| 39 | `math` (`mutators/math.ex:44`) | `:math.pi()`→`3.0`, `tau()`→`6.0`, `sin`↔`cos`, `asin`↔`acos`, `sinh`↔`cosh`, `asinh`↔`acosh`, `log`/`log2`/`log10` to each other | none | `:math` (call) | |
| 40 | `integer_call` (`mutators/integer_call.ex:27`) | `Integer.mod`↔`floor_div`, `Integer.is_even`↔`is_odd` | none | `:integer_call` (call) | Guard-safe. |

### Functions, clauses and patterns

| # | Mutare family (module) | What it changes | Variants | Juggernaut | Notes |
| --- | --- | --- | --- | --- | --- |
| 41 | `return_value` (`mutators/return_value.ex:62`) | Each `def`/`defp`/`fn` return path → an empty/zero and a sentinel value by shape: numeric `0`/`1`; `<>` `""`/`"mutare"`; list `[]`/`[:mutare]`; other `nil`/`:mutare` | `empty sentinel` | `:return_value` (function) | Excludes literal tails (left to the literal families), boolean expressions, `nil`, unit-returning functions (all paths `:ok`/`nil`, not callbacks), `try`'s `after`, and `quote`. Drops a replacement that a node-level family already produces. 40 of notbot's 205 reported mutants. |
| 42 | `pattern_swap` (`mutators/pattern_swap.ex:26`) | Swaps two distinct variables inside a tuple, list, map or keyword value, or bitstring segment, in a pattern | none | `:pattern_swap` (pattern) | Skips `_`-prefixed names and size-referenced segment values. |
| 43 | `pattern_wildcard` (`mutators/pattern_wildcard.ex:26`) | A repeated pattern variable → `_` (removes the equality constraint) | none | `:pattern_wildcard` (pattern) | Twice and unused elsewhere: both occurrences in one mutant. Otherwise one mutant per occurrence. |
| 44 | `rescue_type` (`mutators/rescue_type.ex:22`) | Narrows `rescue e in [A, B]` to one type; drops one of several `rescue` clauses | none | `:rescue_type` (clause) | Implemented in Mutare's transform (`mutators.ex:81-85`). |
| 45 | `guard_drop` (`mutators/guard_drop.ex:29`) | Removes a clause's `when` guard (`def`, `defp`, `case`, `receive`, `fn`) | none | `:guard_drop` (clause) | Only when no other enabled family mutates inside the guard, so it depends on the active operator set. Implemented in the transform. |
| 46 | `clause_drop` (`mutators/clause_drop.ex:29`) | Removes one body-bearing clause of a multi-clause `def`/`defp` | none | `:clause_drop` (clause) | At least two body clauses must remain; bodiless heads are never dropped (that would be a compile error). Implemented in the transform. |
| 47 | `genserver` (`mutators/gen_server.ex:31`) | Turns a `handle_call`/`handle_cast`/`handle_info`/`handle_continue` return into another valid OTP return: `{:reply,r,s}`→`{:noreply,s}`, `{:noreply,s}`→`{:stop,:normal,s}`, `{:stop,…}`→`{:noreply,…}` or `{:reply,…}` | none | `:genserver` (otp) | Only in modules that use or declare `GenServer`. `init/1` excluded. |

### Families that mutate in pattern positions

Most families mutate runtime positions only. `convention`, `atom` (in `case`, `receive`
and `fn` patterns), `string` (sentinel only), `pattern_swap` and `pattern_wildcard` also
mutate in patterns. `tuple`, `bitstring`, `bitstring_spec`, `integer`, `boolean` and
`string_sigil` explicitly do not. Juggernaut's mutator must model the same position
distinction (Mutare's `Transform.Tag`).

## Ignore comment syntax

Defined in `ignore.ex:1-82`. Juggernaut accepts the same grammar under each prefix in
`ignore_prefixes` (default `["juggernaut:ignore", "mutare:ignore"]`).

- **Verbs**, matched by `~r/\A#\s*mutare:ignore(?:-(?<scope>file|start|end))?(?![\w-])(?<rest>.*)/s`
  (`ignore.ex:98`):
  - `# mutare:ignore` applies to one line of code. On a code line, it covers that line.
    On its own line, it covers the next code line, reading through intervening comment
    lines. A blank line ends the comment block, and the directive then suppresses nothing
    (with a warning) (`ignore.ex:6-16`).
  - `# mutare:ignore-start` ... `# mutare:ignore-end` cover every line from the start
    comment to the end comment, both included. Regions do not nest. An unpaired or nested
    marker is a hard error, not a warning. Text after `-end` is prose (`ignore.ex:38-50`).
  - `# mutare:ignore-file`, anywhere in the file, covers the whole file (`ignore.ex:52-56`).
- **Filter and reason**: `rest` may start with `[...]`, a comma-separated list of
  `family` or `family:label` (`@filter`, `ignore.ex:118`). Everything after it is the
  reason, stored and shown in reports. Without a filter, all mutants on the line are
  suppressed.
- **Precedence**: when several directives match, the most specific filter wins
  (`family:label` over `family` over none). On a tie, the narrowest scope wins (line, then
  region, then file) (`ignore.ex:54`).
- **Errors and warnings** (`ignore.ex:74-80`):
  - An unknown label for a known family (built-in, even disabled, or active custom) is an
    error.
  - An unknown family, an empty `[]`, or a malformed filter matches nothing. It "fails
    safe": the mutant still runs.
  - Any directive that suppresses nothing warns, and so does any comment that starts
    `# mutare:` but is not a known verb (`ingore`, `mutare: ignore`).
  - `--strict-ignores` turns those warnings into a non-zero exit (Mutare raises a Mix
    error). DESIGN.md must pick the Juggernaut exit code; 2 (usage) fits best.
- Only real comments count: the `#` must start the comment (prose that mentions
  `mutare:` mid-comment is not a directive).
- A directive on an earlier line of a multi-line expression suppresses nothing. It must sit
  on, or directly above, the line that holds the mutated code (for a pipe, above the
  `|>` step) (`ignore.ex:18-26`).
- Ignored mutants stay in the report with their id and reason, are not scored, and are
  not compiled into the metamutant (`ignore.ex:3`).
- notbot uses the line form, family and label filters, multi-family filters, and one
  `-start`/`-end` region (`lib/notbot/commands/apply/send.ex:139-150`). It does not use
  `-file`.

## Call routes (`call_routes:` in `.mutare.exs`)

Defined in `call_routing.ex:1-120` and README "Call routes".

- An entry is `{Module, :fun, arity, treatment}` or `{Module, :fun, treatment}` (any
  arity). `:*` is a wildcard for the module or the function. More specific entries win.
- Treatments a config file may use:
  - `:skip`, for the whole call only: never descend into it, and never offer the call
    node. It takes a piped upstream with it;
  - per position: `:expression` (the default), `:lazy_expression`, `:raw` (leave the
    argument as written), `:interior`, `:pattern`, `:binding_pattern`;
  - a keyed refinement `[leading, key: treatment]` for a literal keyword argument.

  `:interpolated`, `{:keyword, …}` and `:hosted` are adapter-only (from a module, not
  config).
- Shorthand `{Module, :fun, :raw}` (as notbot writes it) means every position `:raw`.
- A route on a structural form (`if`, `|>`, `case`, `fn`, ...) accepts only `:skip`.
  Definitions and directives are not routable.
- A module-specific route does not match an unqualified local call inside the defining
  module. `{:*, :fun, arity, ...}` does.
- A route that matches no call in a full scan is a warning.
- `argument_marks:` (`{M, :f, arity, positions, :timeout}`) labels positions for
  value-dependent handling. Integer literals there are skipped, and `:infinity` is kept.
- notbot's `.mutare.exs` routes exactly three Ecto macros raw:
  `{Ecto.Query, :from, :raw}`, `{Ecto.Schema, :schema, :raw}` and
  `{Ecto.Schema, :embedded_schema, :raw}`. Its comment says "do not widen this list".

**Juggernaut mapping.** The spec's `raw_calls` key covers Mutare's `:raw` (all
positions) and `:skip`. Since 0.5.2 (HOL-172) a `raw_calls` entry without positions
differs from Mutare's whole `:raw` on a pipe: Mutare keeps the piped first argument, and
the pipe upstream of it, as written, where the entry mutates them; the entry listing
every position, 0 included, is Mutare's `:raw`. Proposed shape: `raw_calls: [{Ecto.Query, :from}, {Ecto.Schema,
:schema}, {Ecto.Schema, :embedded_schema}]` for every arity, with `{M, :f, arity}` and
`{M, :f, arity, [positions]}` forms for precision, and `skip_calls:` for whole-call skips.
An importer for `.mutare.exs` `call_routes` would accept the `:raw` and `:skip` forms and
reject the others with a clear message. Positional `:pattern`/`:lazy_expression` routes
would be a later addition, when a consumer needs them.

## Statuses

Mutare's eight statuses (`killed`, `timeout`, `atom_exhausted`, `survived`,
`no_coverage`, `ignored`, `poisoned`, `harness_error`), what each counts for, and how
they map to the mutation-testing-elements schema and to Juggernaut's statuses and kill
kinds are in `docs/dependencies/mutation-testing-elements.md`. In short:

- Juggernaut's `compile` kind replaces `poisoned`.
- Exit 3 and the `RuntimeError` schema status replace `harness_error`.
- `atom_exhausted` becomes a `crash` kill kind with its reason.
- Unlike Mutare, `no_coverage` counts against the score (Stryker's definition).

## Juggernaut E2 differences

What slice E2 builds differently from Mutare 0.5.1, family by family. Everything else
follows the tables above; each family has a golden test in
`test/juggernaut/operators_test.exs`. Measured on a copy of notbot at 84d4297 with the
`.juggernaut.exs` of `DESIGN.md` §13: `mix juggernaut --dry-run --full` lists 30,435
mutants over 286 files in 10.3 s [M] (inventory only, in the `juggernaut-dev` image; the
inner lane, one mutant per line outside core files, lists 10,203 in 8.9 s [M]), and every
one of notbot's 36 `mutare:ignore` comments ignores at least one mutant (70 in all),
with no ignore warning. A per-family count against a Mutare report is slice N1.

| Family | Difference | Why |
| --- | --- | --- |
| `regex` | Reduced: whole pattern, anchor removal, `\d`/`\w`/`\s`/`\b` complements and class negation, `.`↔`\.`, `+`↔`*` and quantifier removal, `?` → `+`/`*`/none, added lazy suffix, top-level alternation, modifier removal. Not made: anchor exchanges, range endpoints, scoped dotall, bound changes, branches inside groups. | Mutare's 690-line family; the rest is follow-up work. Every candidate still compiles with `Regex.compile/2`. |
| `mode_swap` | Reduced: time units in `System`, `DateTime`, `NaiveDateTime`, `Time` calls, and `:asc`↔`:desc` in `Enum.sort/2`, `Enum.sort_by/3`. Not made: `String` case/normalise modes, ISO 8601 formats, `URI` encodings, `Base` and `Regex` options, shift keys, week starts. | Follow-up work. |
| `bitstring_spec` | A candidate whose bytes equal the original's for a literal value is not dropped. | Equivalent mutants; triage them. |
| `pattern_wildcard` | Always one mutant per occurrence (Mutare makes one two-occurrence mutant when the variable appears twice and nowhere else). | One site per mutant keeps the key and the switch simple (E3). |
| `pattern_swap` | Bitstring segment values are not swapped. | Follow-up work. |
| `if_condition` | A condition that binds (`if x = f()`) is not mutated (Mutare hoists the binding). | A replacement there leaves the variable unbound. |
| `relational` | Equality under `not`/`!` is still mutated. | Mutare leaves it to `logical`; a duplicate at worst. |
| `alias` | Sentinel `Juggernaut.Sentinel` (not `Juggernaut.Mutant`, which exists). | `DESIGN.md` §8.1. |
| `rescue_type` | `e in [A, B]` narrows to `e in A` (Mutare's spelling may differ). | Same family and site; parity compares by family. |
| `guard_drop` | A clause with several patterns (`fn a, b when g ->`) is not offered. | Its replacement is not one node. |
| all literal families | Also in guards (as Mutare, whose "runtime" includes guards). | notbot ignores an `integer` mutant in a guard. |
| `atom` | Keyword keys are sites (`open?:` → `juggernaut:`), except block keys and struct fields. | As Mutare; notbot ignores an `atom` mutant on a map key. |
| capture bodies | A replacement that drops a `&N` from a capture body is not made. | It would not compile. |
| `call_removal` and call renames on a pipe | Reported at the stage (`|> Enum.sort()`), not the whole pipe. | Where Mutare reads the stage's ignore comment. |
| `integer`, `float` | A step that lands on zero is labelled `zero`. | Mutare's labelling; `[integer:zero]` on a literal `1` must match. |
| `integer`, `float` | Under a unary minus, `succ` and `pred` name the change to the written value: `-3` → `-4` is `pred`, `-0.05` → `-(-0.95)` is `succ`. | A label must say what the mutant does to the code as read; a `[integer:pred]` filter on a negative literal means the value going down. |

Not built in E2 (any family): Mutare's `argument_marks:` and `call_option_keys:`
options, `:lazy_expression`/`:interior`/`:pattern` call-route treatments (DESIGN keeps
`raw_calls`/`skip_calls` only), and Mutare's custom-mutator API.
