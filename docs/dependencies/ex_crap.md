# ex_crap 0.1.1

Use: the CRAP gate (`mix gates.crap`, development tooling under `gates/`, ported from
notbot). Dev and test only, `runtime: false`.

Behaviour that matters:

- Score per function: `complexity^2 * (1 - coverage/100)^3 + complexity`. A fully covered
  function scores its complexity; an uncovered one scores `c^2 + c`. With the maximum of 12
  an uncovered function of complexity 3 sits exactly at the limit (the check is strict `>`,
  so 12 passes) and complexity 4 fails.
- `ExCrap.project_report(root, coverdata, source_path: path)` (marked `@doc false`; the same
  call notbot's gate uses) returns `{:ok, rows}`, or an error when the path has no source
  files, no analysable functions, or the coverdata cannot be read. The gate raises on
  anything but `{:ok, rows}`, and a row without a numeric score fails.
- Coverage comes from `:cover.import/1` of `cover/default.coverdata`, written by
  `mix test --cover --export-coverage default`. Each path imports again, so scoring two paths
  prints `already imported ... Not importing again!` warnings; they are harmless.
- A function with no coverage entry (for example one in a module listed in `test_coverage`
  `ignore_modules`) is scored as 0% covered, so ignored modules must stay simple.
