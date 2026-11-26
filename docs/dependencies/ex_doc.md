# ex_doc 0.40.4

Use: `mix docs` for the HexDocs site (dev only, `runtime: false`).

Behaviour that matters:

- 0.40.5 was 3 days old on 2026-11-23, so 0.40.4 is locked; the requirement is `~> 0.40`.
- Configured in `mix.exs` `docs/0`: `main: "readme"`, README and CHANGELOG as extras, and
  `source_ref` `v<version>` so source links point at the release tag.
- Output goes to `doc/` (git-ignored). Broken references are warnings, not errors.
