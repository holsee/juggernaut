# igniter 0.8.5

Use: `mix juggernaut.install` only. The installer adds the dependency (through
`mix igniter.install juggernaut`), `.juggernaut.exs`, `.gitignore` entries and a test
helper hook if one is needed, and, with `--agents`, an AGENTS.md section. Nothing in
Juggernaut uses Igniter at run time.

Locked 0.8.5, published 2026-10-25 (`deps/igniter/CHANGELOG.md`); requirement
`{:igniter, "~> 0.8", optional: true}`. Mutare 0.5.1 uses the same requirement and pattern.

Sources: <https://hexdocs.pm/igniter/0.8.5/readme.html>,
<https://hexdocs.pm/igniter/0.8.5/Igniter.Mix.Task.html>,
<https://hexdocs.pm/igniter/0.8.5/Igniter.Test.html>,
<https://github.com/ash-project/igniter/tree/v0.8.5>. A `file:line` reference is to
`deps/igniter/` at 0.8.5 unless it starts with `mutare/`.

## Shipping an installer from a library

- **Name.** `mix igniter.install juggernaut` adds the dependency, fetches it, then runs the
  task named `juggernaut.install`. `installer?/0` is true when the task name ends in
  `.install` (`lib/mix/task.ex:127`).
- **Optional dependency.** Igniter is optional for the user. The installer module is
  compiled only when Igniter is present, with a fallback task otherwise. This is the shape
  `mix igniter.gen.task` generates (`lib/mix/tasks/igniter.gen.task.ex:209-266`):

  ```elixir
  if Code.ensure_loaded?(Igniter) do
    defmodule Mix.Tasks.Juggernaut.Install do
      use Igniter.Mix.Task
      @impl Igniter.Mix.Task
      def info(_argv, _composing_task), do: %Igniter.Mix.Task.Info{...}
      @impl Igniter.Mix.Task
      def igniter(igniter), do: ...
    end
  else
    defmodule Mix.Tasks.Juggernaut.Install do
      use Mix.Task
      def run(_argv) do
        Mix.shell().error("mix juggernaut.install needs igniter ...")
        exit({:shutdown, 1})
      end
    end
  end
  ```

  The generated fallback exits with status 1. Our spec says a usage error exits 2, so ours
  should use `exit({:shutdown, 2})`. Both branches need `@shortdoc`, and the missing branch
  appends "Install `igniter` to use" to it (`:271-287`). Mutare does the same
  (`mutare/lib/mix/tasks/mutare.install.ex:1`).
- **Our own compile.** Because the module is conditional, Juggernaut's own test and CI
  builds must have Igniter (it is in our `deps` as `optional: true`, so it is fetched). A
  build without it must also compile: `mix compile --warnings-as-errors` with Igniter
  removed is a release check.
- **Environment of the user's dependency.** `Igniter.Mix.Task.Info` has `only:` and
  `dep_opts:` for installers (`lib/mix/task/info.ex:17-18`). Mutare uses
  `only: [:dev, :test], dep_opts: [runtime: false]`
  (`mutare/lib/mix/tasks/mutare.install.ex:57-62`). With `runtime: false`, Juggernaut's
  modules are still compiled and on the code path in `:test`, but Mix does not start the
  `:juggernaut` application. Anything the test helper hook needs must therefore start
  explicitly, including `:telemetry` (see telemetry.md).

## `Igniter.Mix.Task` behaviour

- Callbacks (`lib/mix/task.ex:24-66`): `info/2` returns `%Igniter.Mix.Task.Info{}`, and
  `igniter/1` takes and returns an `%Igniter{}` (`igniter/2` is deprecated).
  `supports_umbrella?/0` defaults to `false`, and an umbrella project raises
  (`:83-87`). `parse_argv/1` and `installer?/0` are overridable.
- `Info` fields (`lib/mix/task/info.ex:11-25` and `:93-108`): `schema` (an `OptionParser`
  schema; use switches, not strict), `defaults`, `required`, `aliases`, `positional`,
  `group`, `composes`, `installs`, `adds_deps`, `only`, `dep_opts`, `example` and
  `extra_args?`. Options are read in `igniter/1` as `igniter.args.options`, and positional
  arguments as `igniter.args.positional`.
- Our `--agents` flag is `schema: [agents: :boolean]`, `defaults: [agents: false]`.
- Global switches are merged into every task (`lib/mix/task/info.ex:76-90`): `--dry-run`,
  `--yes`, `--yes-to-deps`, `--verbose`, `--only`, `--check`, `--scribe`. They need no
  declaration, and our own options must not reuse these names.
- `run/1` (`lib/mix/task.ex:79-121`) runs `Mix.Task.run("compile")` first (except for
  `igniter.upgrade`). Then it starts `:rewrite`, validates argv, builds the igniter, calls
  our `igniter/1`, and finishes with `Igniter.do_or_dry_run/2`.

## Writing, confirming and `--check`

- `do_or_dry_run/2` (`lib/igniter.ex:1163`) shows the diff and asks before writing unless
  `--yes` is given. Agents and CI pass `--yes`.
- `--check` writes nothing, and exits through `System.halt/1` (`lib/igniter.ex:1310-1356`):
  - 2 if warnings would be emitted;
  - 3 if there are issues, or tasks, moves or removals are pending;
  - 1 if files would change.

  This lets CI assert "already installed". These codes are Igniter's, not ours. Our docs
  must not present them as Juggernaut's exit codes.
- The installer must be **idempotent**: a second run on an installed project must produce
  no changes, so `--check` exits 0. Each edit below is written to detect its own previous
  application.

## Edits we need

- **New file, kept if present.** `Igniter.create_new_file(igniter, ".juggernaut.exs",
  contents, on_exists: :skip)` (`lib/igniter.ex:862-874`). `on_exists` is `:error` (the
  default; blocks the write), `:warning`, `:skip` or `:overwrite`. An existing
  `.juggernaut.exs` is the user's. Like Mutare, we leave it and add a notice
  (`Igniter.add_notice/2`, `:416`) with the keys we would recommend.
- **`.gitignore`.** Igniter 0.8.5 has no gitignore helper (no module under
  `lib/igniter/project/` handles it). Use `Igniter.create_or_update_file(igniter,
  ".gitignore", initial, updater)` (`:786`). The updater gets a `Rewrite.Source` and
  returns an updated source, or `{:error | :warning | :notice, msg}` (`:624-660`). Append
  `/_build/juggernaut/`-style lines only when they are absent. `Igniter.Test.test_project/1`
  ships a default `.gitignore` (`lib/igniter/test.ex:856`), so tests cover the update path.
- **Test helper hook.** `Igniter.update_file(igniter, "test/test_helper.exs", updater)`,
  or `update_elixir_file/3` with a zipper (`:564`). Insert only when the hook is absent.
- **Formatter.** `Igniter.Project.Formatter.import_dep(igniter, :juggernaut)`
  (`lib/igniter/project/formatter.ex:21`) adds `:juggernaut` to `import_deps`, creating a
  default `.formatter.exs` if there is none. We need this only if Juggernaut exports
  formatter rules (for example `locals_without_parens` for a DSL). Today it does not.
- **AGENTS.md** (with `--agents`): `create_or_update_file/4` with a marked section
  (for example `<!-- juggernaut:start -->` ... `<!-- juggernaut:end -->`) that is replaced
  in place, so a re-run stays idempotent.
- **Dependency detection.** `Igniter.Project.Deps.has_dep?(igniter, :ecto_sql)`
  (`lib/igniter/project/deps.ex:181`) can drive defaults, for example suggesting Ecto
  `raw_calls`, as Mutare's installer does for its companions
  (`mutare/lib/mix/tasks/mutare.install.ex:65-90`).
- `Igniter.compose_task/3` (`lib/igniter.ex:485-560`) runs another Igniter task inside
  ours. List such tasks in `Info.composes`.

- **Reading a file without writing it (failure mode).** Igniter's write step,
  `Igniter.prepare_for_write/1` (`lib/igniter.ex:1809`), runs
  `Igniter.Project.Module.move_files/2` over every `.ex`/`.exs` source the igniter holds
  and asks each for `:quoted` (`lib/igniter/project/module.ex:744`). A `.exs` included with
  `source_handler: Rewrite.Source` (plain text) has no `:quoted`, so the write raises
  `Rewrite.SourceKeyError` and nothing is written. Including it with the default
  `Rewrite.Source.Ex` handler instead parses it at once with `Sourceror.parse_string!/2`
  (`lib/igniter.ex:1791`), which raises on a file that does not parse. To read a file such
  as `.mutare.exs` as data, include it as text on a copy of the igniter, read the content
  and carry on with the original igniter. `Igniter.Test.apply_igniter!/1` calls
  `prepare_for_write/1` (`lib/igniter/test.ex:163`); the `assert_*` helpers do not, so
  only a test that applies the igniter catches this.

## Testing installers

- `Igniter.Test.test_project(files: %{path => contents}, app_name: :test)`
  (`lib/igniter/test.ex:40-57`) builds an in-memory new Mix project (with `mix.exs`,
  `.formatter.exs`, `.gitignore` and so on) in test mode. It cannot install new
  dependencies (`:16-22`).
- Run our task against it with
  `test_project() |> Igniter.compose_task("juggernaut.install", ["--agents"])`. Then assert
  with:
  - `assert_creates(igniter, path, contents_or_fun)` (`:649`);
  - `assert_has_patch(igniter, path, patch)` (`:501`);
  - `assert_unchanged(igniter, path_or_paths)` (`:534`);
  - `assert_has_notice/2` (`:334`) and `assert_has_warning/2` (`:376`);
  - `apply_igniter!/1` (`:139`), to apply and then run the task again, which proves
    idempotency.
- `Igniter.Test` imports `ExUnit.Assertions`, so it is test-only. It is part of the
  Igniter package, which we have only as an optional dependency, so it is available in our
  test environment and nowhere else.

## Transitive weight and limits

- Igniter brings ex_ast, glob_ex, owl, req (with finch, mint, hpax, mime and nimble_pool),
  rewrite, sourceror, spitfire and text_diff (see `mix.lock`). They are present in our dev
  and test builds only because Igniter is. Juggernaut must never use any module that comes
  only through Igniter. (Sourceror is our own direct dependency, so it is exempt.)
- Igniter's `Deps.add_dep` may query the Hex API (`lib/igniter/project/deps.ex:881`), and
  `mix igniter.install` fetches packages. An installer run can therefore need network
  access; our tests must use `test_project/1`, which does not.
