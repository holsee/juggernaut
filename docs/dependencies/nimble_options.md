# nimble_options 1.2.0

Use: validating `.juggernaut.exs` and the options of the mix tasks and the public API, and
generating the option docs from the same schema.

Behaviour that matters:

- `NimbleOptions.validate(opts, schema)` returns `{:ok, validated}` or
  `{:error, %NimbleOptions.ValidationError{key:, keys_path:, value:, message:}}`;
  `validate!/2` raises the error. Unknown keys are an error (reported together), which is
  what we want: a misspelt key in `.juggernaut.exs` must never be silently ignored.
- `validate` fills in defaults; a `:required` key without a value is an error.
- Accepts keyword lists or maps; the input shape is kept.
- Types we rely on: `:keyword_list` and `:non_empty_keyword_list` (with `:keys`),
  `{:list, subtype}`, `{:in, choices}`, `{:or, subtypes}`, `:pos_integer`, `:boolean`,
  `:string`, and `{:custom, mod, fun, args}`.
- `NimbleOptions.new!/1` compiles a schema once (keep it in a module attribute);
  `docs/2` renders Markdown for `@moduledoc`.
- `keys_path` names the nested key, so a config error can say exactly which key is wrong.
- Published 2026-11-02, 21 days before it was locked.
