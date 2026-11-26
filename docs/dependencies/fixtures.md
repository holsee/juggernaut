# Fixture dependencies (ecto_app)

Use: `test/fixtures/ecto_app`, the Ecto project the pool tests boot (E4). These are
dependencies of the fixture only, locked in `test/fixtures/ecto_app/mix.lock`, never of
Juggernaut itself. Versions are pinned as notbot pins them, so the fixture runs what the
first consumer runs.

| Package | Locked | Published (hex.pm `inserted_at`) |
| --- | --- | --- |
| ecto_sql | 3.14.0 | 2026-05-19 |
| postgrex | 0.22.4 | 2026-08-07 |
| ecto | 3.14.3 | 2026-11-04 |
| db_connection | 2.10.2 | 2026-07-06 |
| decimal | 3.2.0 | 2026-10-10 |

All were published at least two weeks before 2026-11-23. The rest of the fixture's lock is
Juggernaut's own (it depends on Juggernaut by path).

Sources: `deps/ecto_sql/lib/ecto/adapters/sql/sandbox.ex` and
`deps/db_connection/lib/db_connection/ownership.ex` at these versions (exunit.md has the
SQL sandbox across repeated runs). [M] marks a measured value, one run each, in
`juggernaut-dev` against nbdev-db.

Behaviour that matters:

- Fetching: `mix deps.get` with `HEX_OFFLINE=1` and the lock resolves from the Hex cache
  (`/root/.hex`, the shared `nb-hex` volume) with no network [M]. The test fetches into
  `_build/test/fixture_deps/ecto_app`, once per build volume; compiling these deps in the
  sandbox is the slow part of the first run.
- Database name: `config/test.exs` builds it from `MIX_TEST_PARTITION` when the config is
  evaluated, so the worker's env must be set before `loadconfig` (`:peer` `env:`).
- `ecto.create` on a database that exists is a no-op and `ecto.migrate` with nothing to
  run is quick [M: 68-69 ms for both at boot]. A port nothing listens on makes
  `ecto.create` raise (`Mix.Error`) each time; the boot retries it, then fails at the
  `setup` stage [M].
- The repo's `config/0` names the database the partition check compares across workers.
- `Sandbox.start_owner!/2` starts an unlinked `Agent` labelled `{:sql_sandbox_owner, _}`
  (sandbox.ex:453): it outlives a test that never stops it, which the health check counts.
- Pool: `pool_size: 2` per worker in the fixture. notbot's `schedulers_online * 2` under
  `+S 2` is 4 per worker.
- Logs: a connection that fails to connect logs `Postgrex.Protocol ... failed to connect`
  errors from the pool's processes; in a worker they go to its output device, never to
  the controller's stdout.
