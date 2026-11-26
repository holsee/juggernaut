# jason 1.4.5

Use: the history files under `_build/juggernaut/`, `--format agent|json`, NDJSON streaming,
and the mutation-testing-elements export.

Behaviour that matters:

- `Jason.encode/2` returns `{:error, %Jason.EncodeError{}}` on invalid UTF-8 in a binary
  (for example `<<255>>`); `encode!/2` raises. Source excerpts and test output we embed must
  be valid UTF-8, or be replaced first, or the report write fails.
- Structs are not encodable unless they derive or implement `Jason.Encoder`. We encode plain
  maps built for each output format, which also keeps the formats stable.
- Map key order is not guaranteed (maps over 32 keys are unordered). For stable agent output
  with the summary first, use `Jason.OrderedObject` or build the iodata in order.
- `decode/2` gives string keys unless `keys: :atoms`. Never use `:atoms` on files we did not
  write (atoms are never garbage collected); `keys: :atoms!` accepts only existing atoms.
- `pretty: true` pretty-prints; NDJSON lines must not be pretty-printed.
- `escape: :html_safe` (checked in `deps/jason/lib/encode.ex`, 1.4.5) escapes `/` as `\/`
  and U+2028/U+2029, so `</script>` cannot appear in the output. It leaves `<` as is, so a
  string holding `<!--<script>` could still switch an HTML parser into the "script data
  double escaped" state; the dashboard (`Juggernaut.Report.Html.encode/1`) therefore also
  writes every `<` as `<`. JSON has `<` only inside strings, so the result decodes to
  the same document.
