# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0/).

## [Unreleased]

### Added

- The `juggernaut` Mix project: an Elixir 1.20 library with package metadata, HexDocs
  configuration and `Juggernaut.version/0`. Runtime dependencies are sourceror,
  nimble_options, telemetry and jason, with igniter optional for the installer; the
  behaviour relied on from each is recorded in `docs/dependencies/`.
- `.juggernaut.exs`, an optional configuration file with small defaults, validated on
  load: a file that is not a keyword list, a key given twice, unknown keys (reported
  together), invalid values (with their nested path) and source paths that do not exist
  are configuration errors (exit 2) naming the file. `JUGGERNAUT_BASE` overrides `base`.
  `refuse_env` (default: credential-like names) refuses to run when matching variables are
  set, naming them without their values.
