# nimble_options 1.2.0

Use: validating `.juggernaut.exs`, the mix task options after `OptionParser`, and the public
API's options. The option docs are generated from the same schema.

Locked 1.2.0, published 2026-11-02 (21 days before it was locked); requirement `~> 1.1`.

Sources: <https://hexdocs.pm/nimble_options/1.2.0/NimbleOptions.html>,
<https://github.com/dashbitco/nimble_options/tree/v1.2.0>. A `file:line` reference is to
`deps/nimble_options/` at 1.2.0. Claims marked "checked" were run in the `juggernaut-dev`
image.

## API

- `NimbleOptions.validate(opts, schema)` returns `{:ok, validated}` or
  `{:error, %NimbleOptions.ValidationError{}}`. `validate!/2` raises the error
  (`lib/nimble_options.ex:346-370`).
- `NimbleOptions.new!/1` validates the schema itself and wraps it (`:376-384`). Passing a raw
  keyword schema to `validate/2` calls `new!/1` again on every call (`:353-355`). Build the
  schema once into a module attribute: `@schema NimbleOptions.new!(...)`.
- `NimbleOptions.docs/2` renders Markdown for `@moduledoc` (`:424-432`).
  `option_typespec/1` builds an `@type` from the schema (`:479-489`).
- Input may be a keyword list or a map, and the shape is kept: a map in gives a map out
  (checked).

## Schema keys per option (`lib/nimble_options.ex:2-90`)

- `type` (default `:any`), `required` (default `false`), `default` (validated against
  `type`), `keys` (a nested schema for `:keyword_list`, `:non_empty_keyword_list` and
  `:map`, with `:*` meaning any key), `deprecated` (a message; using the option warns with
  `IO.warn`, `:584-586`), `doc`, `subsection`, `type_doc`, `type_spec` (1.1.0+), and
  `redact` (1.2.0+; hides the value in error messages and in `inspect`).

## Types we rely on (`lib/nimble_options.ex:112-200`)

- `:keyword_list` and `:non_empty_keyword_list` with `:keys`, `{:list, subtype}`,
  `{:in, choices}` (a list or a `Range`, for example `0..100` for thresholds),
  `{:or, subtypes}`, `:pos_integer`, `:non_neg_integer`, `:boolean`, `:string`, `:atom`,
  `:timeout`, `{:tuple, types}` and `{:custom, mod, fun, args}`.
- `{:custom, mod, fun, args}` calls `apply(mod, fun, [value | args])`, which must return
  `{:ok, value}` or `{:error, message}`. Use it for globs, git refs and the `operators`
  list (`:default` or a list of known operator names). The generated typespec for a custom
  type is `term()` unless `type_spec` is given.
- `{:or, ...}` tries subtypes in order and uses the first that matches. Inside `{:or, ...}`
  and `{:list, ...}`, keyword lists with keys are written `{:keyword_list, keys}`.
- `{:list, subtype}` stops at the **first** invalid element.

## Behaviour that matters

- **Unknown keys are an error, reported together.** The message is
  `unknown options [:wokers, :foo], valid options are: [...]` (checked;
  `lib/nimble_options.ex:524-537`). A misspelt key in `.juggernaut.exs` is therefore never
  silently ignored.
- **Duplicate keys are rejected with a misleading message.**
  `[workers: 1, workers: 2]` fails as `unknown options [:workers]` (checked). Detect
  duplicates ourselves first and say "key given twice".
- **Non-keyword input raises instead of returning an error.** `validate(["x"], schema)`
  raises `ArgumentError` from `Keyword.keys/1` (checked; through
  `validate_unknown_options/2`, `:515` and `:524`). `.juggernaut.exs` evaluates to an
  arbitrary term, so check `Keyword.keyword?/1` (or `is_map/1`) before validating, and
  report a non-list as a config error (exit 2), not a crash (exit 3).
- **Nested defaults apply only when the parent is present.** With `thresholds:
  [type: :keyword_list, keys: [core: [default: 100]]]` and no `:thresholds` given, the
  result has no `:thresholds` at all. Giving the parent `default: []` makes the nested
  defaults fill in: `[thresholds: [core: 100]]` (checked). Every nested group in our schema
  needs `default: []`.
- **Error fields.** A `ValidationError` has `:key` (an atom, or a list when several keys
  fail together), `:keys_path` (the parents of a nested key) and `:value`
  (`lib/nimble_options/validation_error.ex:11-35`). `Exception.message/1` appends
  ` (in options [:thresholds])` for a nested key. For example, `thresholds: [core: 200]`
  gives `invalid value for :core option: expected one of 0..100, got: 200 (in options
  [:thresholds])` (checked). Config errors should be printed with the file name and this
  message, then exit 2.
- `validate` returns the options with defaults filled in, and it does not reorder or
  otherwise change values unless a `{:custom, ...}` or `{:or, ...}` subtype casts them.
- **`:map` means atom keys.** `type: :map` rejects a map with non-atom keys (`invalid map
  in :inventory option: invalid value for map key: expected atom`, checked); a map keyed
  by anything else needs `{:map, :any, :any}`. A `nil` value is a value: drop `nil`s first
  when `nil` should mean "not given", or a required key given as `nil` passes.
- Pure functions: no processes and no application to start.
