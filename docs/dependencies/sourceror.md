# sourceror 1.13.0

Use: the source-level mutator. Each file is parsed once and walked; mutated functions are
rendered back to source for the metamutant schemata and for the diffs shown to people and
agents.

Behaviour that matters:

- `Sourceror.parse_string/2` returns `{:ok, ast} | {:error, term()}`; `parse_string!/2`
  raises. Only the `:line`, `:column` and `:indentation` options are honoured; others are
  dropped silently.
- Parsing uses `Code.string_to_quoted_with_comments` with a `literal_encoder` (literals are
  wrapped as `{:__block__, meta, [literal]}`), `token_metadata: true` and `unescape: false`.
  A literal `1` is therefore not the bare integer in the AST: mutators must unwrap
  `:__block__` literals, and `meta` carries `:token` and `:delimiter` (string quoting is kept).
- Comments are merged into node metadata (`:leading_comments`, `:trailing_comments`). This is
  how `# juggernaut:ignore` and `# mutare:ignore` annotations are found next to a node.
- `Sourceror.to_string/2` formats with the Elixir formatter, so whitespace in the output is
  normalised: diffs must compare rendered-from-AST with rendered-from-AST, never with the
  raw file text.
- `get_range/2` gives start and end line and column; it needs the token metadata above.
- `prewalk/2,3` and `postwalk/2,3` are `Macro` walks (with an optional accumulator) that keep
  the extra metadata.
- Failure mode: a file that does not parse is `{:error, _}`. Juggernaut reports it as a
  usage or config error for that file (exit code 2), never as a mutant verdict.
