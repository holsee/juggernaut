# Dependencies

One note per direct dependency, written before the code relies on it: what we use it for,
the version locked, and the defaults, limits and failure modes that matter to Juggernaut.

Rule: only well-established Hex packages, at versions published at least two weeks before
they are locked. On 2026-11-23 that excluded telemetry 1.4.3 (2026-11-16), ex_doc 0.40.5
(2026-11-20) and, transitively, finch 0.25.0, nimble_pool 1.2.0 and rewrite 1.3.1, so the
lock holds telemetry 1.4.2, ex_doc 0.40.4, finch 0.24.0, nimble_pool 1.1.0 and rewrite 1.3.0.
The requirements in `mix.exs` stay loose (`~>`), as a library's should, so a consumer such as
notbot (telemetry 1.4.3) resolves without conflict; the lock is what our own builds use.

| Package | Locked | Published | Scope |
| --- | --- | --- | --- |
| [sourceror](sourceror.md) | 1.13.0 | 2026-10-22 | runtime |
| [nimble_options](nimble_options.md) | 1.2.0 | 2026-11-02 | runtime |
| [telemetry](telemetry.md) | 1.4.2 | 2026-05-11 | runtime |
| [jason](jason.md) | 1.4.5 | 2026-05-05 | runtime |
| [igniter](igniter.md) | 0.8.5 | 2026-10-25 | optional (installer only) |
| [credo](credo.md) | 1.7.19 | 2026-06-05 | dev, test |
| [ex_crap](ex_crap.md) | 0.1.1 | 2026-10-08 | dev, test |
| [ex_doc](ex_doc.md) | 0.40.4 | 2026-09-03 | dev |

Fixture-only packages (`test/fixtures/ecto_app`, never Juggernaut's own): see
[fixtures](fixtures.md). OTP and Elixir features with notes: [peer](peer.md),
[exunit](exunit.md), [code-loading](code-loading.md), [mix-compile](mix-compile.md),
[cover](cover.md), [sys-debug](sys-debug.md) (`:sys` debug functions and process
provenance), [trace-call-count](trace-call-count.md) (call counting in a trace session),
[gen-tcp](gen-tcp.md) (the server socket and token check).

Transitive packages locked (all published before 2026-11-09): boundary 0.12.0, bunt 1.0.0,
earmark_parser 1.4.46, ex_ast 0.16.0, file_system 1.1.1, finch 0.24.0, glob_ex 0.1.12,
hpax 1.1.0, makeup 1.2.3, makeup_elixir 1.0.1, makeup_erlang 1.1.0, mime 2.0.7, mint 1.11.0,
nimble_parsec 1.4.2, nimble_pool 1.1.0, owl 0.13.1, req 0.7.5, rewrite 1.3.0, spitfire 0.4.3,
text_diff 0.1.0.

To check a new lock, list each `{:hex, name, version}` in `mix.lock` and read
`https://hex.pm/api/packages/<name>/releases/<version>` (`inserted_at`). To hold a
transitive package back, pin it as a temporary top-level dependency, run `mix deps.get`,
then remove the pin: the lock keeps the older version while it satisfies the requirements.
