# sourceror 1.13.0

Use: the source-level mutator. Each file is parsed once, and mutation sites are found by
walking the AST. The metamutant (every mutant of a module behind one integer switch) is
rendered back to source and compiled. The diff shown to people and agents is a text patch
of the original file over the site's range.

Locked 1.13.0, published 2026-10-22 (`deps/sourceror/CHANGELOG.md`); requirement `>= 1.12.3 and < 2.0.0` (0.5.2, HOL-198: the floor has the `get_start_position` default fix of 1.12.2 and the ranges for special atoms and docs of 1.12.3; `~> 1.12.3` would leave out 1.13).
Mutare 0.5.1 pins `~> 1.12.3`, so the Mutare notes below were learnt on the same line.

Sources: <https://hexdocs.pm/sourceror/1.13.0/Sourceror.html>,
<https://hexdocs.pm/sourceror/1.13.0/Sourceror.Zipper.html>,
<https://github.com/doorgan/sourceror/tree/v1.13.0>. A `file:line` reference is to
`deps/sourceror/` at 1.13.0 unless it starts with `mutare/`, which is Mutare 0.5.1's source
(MIT). Claims marked "checked" were run in the `juggernaut-dev` image (Elixir 1.20.5).

## Parsing

- `Sourceror.parse_string/2` returns `{:ok, ast} | {:error, term}`; `parse_string!/2`
  raises (`lib/sourceror.ex:124-146`). Only `:line`, `:column` and `:indentation` are
  honoured. Every other option is dropped silently (`Keyword.take`, `lib/sourceror.ex:126`).
- The error term is the parser's, `{[line: l, column: c], {message, detail}, token}`
  (checked). Juggernaut reports it as a usage error for that file (exit code 2), never as
  a mutant verdict.
- The parser options are fixed (`lib/sourceror.ex:189-198`). `literal_encoder` wraps every
  literal as `{:__block__, meta, [literal]}`. The other options are `token_metadata: true`,
  `unescape: false`, `columns: true` and `emit_warnings: false`, so parsing never prints
  compiler warnings.
- Consequences to code for:
  - A literal `1` is `{:__block__, [token: "1", line: _, column: _], [1]}`, not `1`.
    Mutators must unwrap literal blocks. Integer and float literals keep their source
    spelling in `:token`, strings keep `:delimiter`, and keyword keys carry
    `format: :keyword`.
  - Keyword keys, `do:` included, are wrapped too:
    `{{:__block__, [format: :keyword], [:do]}, body}`.
  - **The Sourceror AST does not compile.** `Code.compile_quoted/1` on a parsed `defmodule`
    raises `no function clause matching in Kernel.defmodule/2`, because the `do:` key is a
    block, not an atom (checked). So the metamutant is either rendered to source and
    compiled from that text (as Mutare does, `mutare/lib/mutare/transform/render.ex:20-27`),
    or normalised back to plain AST first.

## Comments and ignore annotations

- Comments are merged into node metadata as `:leading_comments` and `:trailing_comments`.
  Each comment is a map with `:line`, `:column`, `:text`, `:previous_eol_count` and
  `:next_eol_count` (`lib/sourceror/comments.ex:8-60`).
- A comment on the lines before a node and a comment at the end of the same line both land
  on the **first node that starts on that line**. For `def f(a), do: a + 1 # x` the comment
  is on the `def`, not on the `+` (checked). Comments before an `end` become the
  `:trailing_comments` of the enclosing form.
- So ignore annotations (`# juggernaut:ignore`, `# mutare:ignore`) must be resolved by
  **line**, not by the node that carries the comment. Collect every comment's `:line` and
  `:text` once per file, then match each site by its line. Mutare does the same, in one
  walk per file (`mutare/lib/mutare/ignore.ex:122-135`).
- Text inside a string, such as `"# mutare:ignore"`, is not a comment and is never seen.
- `Sourceror.to_string/2` re-emits the comments attached to the subtree, and moves a
  trailing comment onto its own line above the node (checked). A mutated node reuses the
  original operands, so their comments come with it. Strip comment metadata before
  rendering a mutant (Mutare's `AST.strip_comments/1`, `mutare/lib/mutare/ast.ex:61-70`).

## Positions and ranges

- `Sourceror.get_range/2` returns `%Sourceror.Range{start: [line:, column:], end: [line:,
  column:]}` or `nil` (`lib/sourceror.ex:834-837`). Lines and columns start at 1, and the
  end is the position just after the text (`lib/sourceror/range.ex:3-6`). That matches
  mutation-testing-elements' `location` (start inclusive, end exclusive). Checked: for
  `a + 1` at column 17, the range is columns 17 to 22.
- `include_comments: true` widens the range over leading and trailing comments.
- `get_start_position/2`, `get_end_position/2`, `get_line/2` and `get_column/2` read single
  positions. A node without metadata returns the default (fixed in 1.12.2).
- Range defects that corrupt a rendered diff. Mutare documents and corrects them in
  `mutare/lib/mutare/transform/node_range.ex:1-80`. We must handle each one, or adapt
  Mutare's code with its MIT notice in `NOTICE`:
  1. A parenthesised node's range includes the parentheses written around it, so patching
     `(a + b)` with `a - b` drops them.
  2. `(fn x -> x end).(1)` and `(a).b` are ranged from inside the callee's parentheses.
  3. A sigil or interpolated string with an escaped **closing** delimiter after its last
     interpolation (`~r/a\/b/`) is ranged one column short for each such escape.

  These affect only the reported location and diff, never what runs. Each needs a test.

## Rendering

- `Sourceror.to_string/2` formats with the Elixir formatter, so whitespace is normalised.
  The default line length is 98 (`lib/sourceror.ex:316-358`). A diff must therefore patch
  the original text over the site's range (`patch_string/2`), or compare rendered output
  with rendered output, never rendered output with the raw file.
- **It reads the project's `.formatter.exs` on every call** unless `locals_without_parens`
  is given: `Mix.Tasks.Format.formatter_for_file("elixir.ex")` (`lib/sourceror.ex:376`
  and `:1114-1122`). That evaluates the user's formatter config, with its `import_deps` and
  plugins, in our process, on every call. Always pass `locals_without_parens: []`
  (Mutare's `render_opts/1`, `mutare/lib/mutare/ast.ex:53-59`).
- Formatter failures Mutare had to work around (`mutare/lib/mutare/transform/render.ex`).
  Each needs a regression test in Juggernaut's renderer:
  - A bare `case` used as a `key: value` value crashes the formatter. Wrapping it in a
    one-expression `:__block__` fixes it (`:29-36`).
  - Block-wrapped keyword keys must be unwrapped to plain atoms before generated code is
    rendered (`:64-79`).
  - A call whose last keyword list starts with `do:` and also holds an ordinary key renders
    as a broken do-block (`:81-110`).
  - `for` options written after `do:` render inside the body (`:112-145`).

## Patching

- `Sourceror.patch_string(string, patches)` applies `%Sourceror.Patch{range:, change:,
  preserve_indentation: true}` patches bottom-up (`lib/sourceror.ex:893-1016`).
  **Overlapping ranges are not checked**: the caller must never pass two patches whose
  ranges overlap. `change` is a string, or a function of the replaced text.
  `preserve_indentation` (default `true`) re-indents the lines after the first.
- `Sourceror.Patch.new/3`, `rename_call/2` and `replace/2` build patches from nodes
  (`lib/sourceror/patch.ex:27-160`).

## Walking and zippers

- `prewalk/2,3` and `postwalk/2,3` are `Macro` traversals that keep Sourceror's metadata
  (`lib/sourceror.ex:386-440`).
- `Sourceror.Zipper` (`lib/sourceror/zipper.ex`) provides `zip/1`, `next/1`, `skip/2`,
  `up/1`, `down/1`, `left/1`, `right/1`, `node/1`, `replace/2`, `update/2`, `remove/1`,
  `find/3`, `find_all/3` (returns `[]` for `nil` since 1.13.0), `traverse/2,3`,
  `traverse_while/2,3`, `within/2`, `subtree/1` and `at/2` (focus by position).
- **AST paths.** `Zipper.path_to_ancestor/2` returns a list of child indices
  (`lib/sourceror/zipper.ex:377`), and `follow_path/2` replays it (`:425`). This can supply
  the "AST path" in the stable mutant id. The path is taken relative to the enclosing
  function clause, so edits elsewhere in the file do not change it. Children are numbered
  by `Zipper.children/1` (`:62-66`):
  - a call with an atom head: its arguments;
  - a remote call: its head first, then its arguments;
  - a 2-tuple: both elements.

  Because literals are wrapped in `:__block__`, a path into a literal has one extra step.
  The id format must be defined on this shape and pinned by tests.
- `Sourceror.FastZipper` is a record-based zipper. It is marked experimental and is not
  compatible with `Sourceror.Zipper` (`lib/sourceror/fast_zipper.ex:1-10`). Use it only
  if a profile shows that the walk is the bottleneck.

## Other behaviour that matters

- `Sourceror.Identifier` provides operator predicates (`is_unary_op/1`, `is_binary_op/1`,
  `is_pipeline_op/1`) for classifying mutation sites.
- Sourceror supports Elixir `~> 1.12`, and picks version-dependent code paths at compile
  time (`lib/sourceror.ex:148-170`). Its behaviour can therefore differ between the Elixir
  that compiled Juggernaut and the target project's. We run both on Elixir 1.20.5.
- It is a pure library, with no processes and no application to start. It is safe to call
  from any node.

## Found while building the mutator (E2, checked in the `juggernaut-dev` image)

- A **literal or variable written in parentheses** (`(true)`, `(y)`) carries `parens:`
  metadata but `get_range/2` ranges it *inside* the parentheses; an operator in
  parentheses (`(a + b)`) is ranged over them. An operator whose last operand is such a
  node (`a and (true)`) is ranged short of the closing parenthesis. `Juggernaut.Diff`
  widens both to the parentheses.
- A **parenthesised unary operator** (`(not y) or z`) becomes `{:__block__, [], [not_node]}`
  with no position or `parens:` metadata at all; the parentheses are only in the text.
  `Juggernaut.Diff` finds them there.
- `a not in b` is `{:not, _, [{:in, _, [a, b]}]}`, ranged from the `not`.
- A **heredoc**'s range does not reach its closing delimiter; it is found in the text.
- An **operator whose last operand is a multi-line string, charlist or sigil**
  (`x == "a\nb"`, `x == ~w(a\n b)`) is ranged past that operand's end, over the text that
  follows it on the last line (`, 2]`). `Juggernaut.Diff` ends such an operator where the
  operand's own (scanned) end is.
- A **number under a unary minus** (`-0.05`) is `{:-, _, [0.05]}`; the literal's range
  starts after the minus. A negative replacement written there reads `--0.95`, which
  does not parse, so `Juggernaut.Diff.separate_sign/3` writes `-(-0.95)`.
- An **atom key written with `=>`** (`nil => x`, `:a => x`) is a plain literal with no
  `format: :keyword`; only a key with that format is rendered as `key:`.
- A **keyword key** (`open?:`, `"a b":`) is `{:__block__, [format: :keyword], [atom]}`
  and its range includes the colon. Rendering such a node alone gives `:atom`, so a key
  replacement is rendered with `Macro.inspect_atom(:key, atom)`. A `do ... end` block's
  keys have no `format:`.
- The **escaped delimiter** inside a string or sigil is unescaped in the AST:
  `~r/a\/b/` has the content `"a/b"`. Rendering that content with the same delimiter is
  wrong, so generated sigils pick a delimiter the content does not contain
  (`Juggernaut.Operators.Helpers.sigil/3`).
- `x |> case do ... end` is `{:case, _, [[do: clauses]]}`: one argument, the subject being
  the piped value.
- Single-quoted charlists parse (as `{:__block__, [delimiter: "'"], [charlist]}`) but
  `Sourceror.to_string/2` renders them as `~c"..."`; Elixir 1.20 warns about the quoted
  form, so the mutator parses comments with `emit_warnings: false`.
