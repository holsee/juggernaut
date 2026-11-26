# Mix incremental compilation and compiler options (Elixir 1.20.5)

Use: compiling the sandbox mirror under `_build/juggernaut/sandbox` incrementally, compiling
metamutant schemata, and deciding which files a change makes stale. These are part of Mix
and Elixir, not Hex dependencies.

Sources:

- `mix help compile.elixir` and `mix help compile` (Elixir 1.20.5).
- <https://hexdocs.pm/mix/Mix.Tasks.Compile.Elixir.html>
- <https://hexdocs.pm/mix/Mix.Tasks.Xref.html>
- <https://hexdocs.pm/elixir/Code.html#put_compiler_option/2>
- Experiments: run in `juggernaut-dev` on throwaway projects under `/tmp`. [M] marks a
  measured value. Each timing comes from two runs.

## Manifests

- Per app: `_build/<env>/lib/<app>/.mix/` holds `compile.elixir` (the source, module and
  dependency graph), `compile.elixir_scm` and `compile.app_cache` [M].
- The manifest is internal and versioned. Do not parse it; ask `mix xref` instead.
- A file counts as changed only if its mtime moved **and** its content differs [M]. A
  `touch` alone recompiled nothing. Syncing the sandbox with copied mtimes is therefore safe,
  but it must copy changed contents.
- **Absolute paths:**
  - Beams store absolute source paths, so moving the project root triggers a full build.
    [M] Copying a compiled project to another directory recompiled every file.
  - `--no-check-cwd` (since 1.19.2) skips that check.
  - The sandbox mirror must therefore live at a **stable path** and be compiled in place.
    Do not seed it by copying the user's `_build` into it unless `--no-check-cwd` is used.

## Dependencies between files (what goes stale)

[M] Project: `A` requires `B` and uses the macro `B.twice` (a compile-time dependency); `R`
calls `B.helper/0` (a runtime dependency); `E` builds `%S{}` (an export dependency).

- Changing the body of `B.helper` recompiled **b.ex and a.ex**. A compile-time dependency
  recompiles its dependents whenever the file changes, even if the change does not touch the
  macro. `r.ex` was not recompiled.
- Changing the body of `S.f` (exports unchanged) recompiled only s.ex.
- Adding `S.g` (exports changed) recompiled s.ex, then e.ex **in a second pass** ("Compiling
  1 file" twice).
- What this means:
  - A mutant in a module that others depend on at compile time (macros, `require`,
    `import`, module bodies that call it, `@behaviour`/`use` targets) makes those
    dependents compile it in.
  - The mutant source must also never change exports, or `use`/struct users go stale.
  - Metamutant schemata keep exports unchanged by design.
  - Poison isolation (mutants inside Ecto macros and the like) stays per module.
- `mix xref graph --label compile-connected` lists files with transitive compile-time
  dependencies. It printed nothing for the tiny project [M]. Use
  `mix xref graph --sink FILE --label compile` to ask what recompiles when FILE changes.
- `@external_resource` and `__mix_recompile__?/0` can force recompiles. Account for them, so
  that a `priv` change counts as a cache invalidator.

## Compiler options

- `Code.compiler_options/0` defaults in 1.20.5 [M]:
  - `infer_signatures: [:elixir]`
  - `debug_info: true`
  - `docs: true`
  - `ignore_module_conflict: false`
  - `on_undefined_variable: :raise`
  - `relative_paths: true`
  - `parser_options: [columns: true]`
- Turning inference off: set `infer_signatures: false` through `elixirc_options` in the
  project, or with `Code.put_compiler_option(:infer_signatures, false)` for `Code.compile_*`
  calls in our own VM.
  - [M] `Code.put_compiler_option/2` before `mix compile` does **not** work: the Elixir
    compiler task takes `infer_signatures` from the project's `elixirc_options` (default
    on) and writes it back with `Code.compiler_options/1`. A module body evaluated during
    the compile read `[:elixir]`. Juggernaut's compile script replaces the pushed project
    config (`Mix.ProjectStack.pop/0` then `push/3`, Mix internals, checked by a test
    that reads the option during a real compile); with that, the module body read `false`. The option name changed across 1.18-1.20, so validate it against
  `Code.compiler_options/0` at start-up rather than hard-coding it blindly.
- `mix compile --no-verification` skips verification: unused-function, deprecation and type
  checks. The help text says it "must be used solely for debugging alongside `MIX_DEBUG=1`".
  - Juggernaut may use it only on the **sandbox** compile, where warnings are not wanted.
  - Never pass it through to the user's own compile.
  - Treat it as unsupported behaviour, and keep a fallback (re-run without it) if it starts
    erroring in a later Elixir.
- [M] Full build of 400 small modules, whose functions call one another:

  | Settings | Run 1 | Run 2 |
  | --- | --- | --- |
  | Default | 669 ms | 656 ms |
  | `--no-verification` | 649 ms | 644 ms |
  | `infer_signatures: false` | 675 ms | 662 ms |
  | Both | 727 ms | 659 ms |

  - Mix start-up on a no-op build is about 316-328 ms, so the real compile is about 330 ms.
  - At this size the options make **no measurable difference**.
  - The benefit on notbot is not measured here. The research plan already records that
    Mutare compiles once with inference off, and that compile is not its bottleneck. Measure
    it on the notbot sandbox before claiming any gain.
- [M] An incremental compile after changing one function body took 342 ms in total, of which
  about 320 ms is Mix start-up. For metamutants this argues for compiling inside a
  long-lived VM (`Kernel.ParallelCompiler` or `Mix.Task.run("compile")` in the server)
  rather than shelling out to `mix compile` every time.
- `ignore_module_conflict: true` silences "redefining module" warnings when we compile a
  module again in our own VM. Set it only around our own compiles.

## Findings from the E3 sandbox (Elixir 1.20.5)

- [M] **A same-size rewrite within the same second is not recompiled.** Project with
  `def f, do: 18`, compiled, then rewritten to `def f, do: 21` (same size) at once:
  `mix compile` printed nothing and `A.f()` still returned 18. Setting the mtime to a
  date in the past (2000-01-01) with new content did recompile. So Mix looks at a file
  again when its mtime or size differs from what it recorded, not only when it is
  newer, and then compares the digest. The sandbox sync therefore moves a rewritten
  file's mtime whenever writing left it unchanged.
- [M] `Code.compiler_options/0` returns a **map** in 1.20.5 (the defaults table above
  was read from it); code that expects a keyword list fails.
- [M] `mix compile --no-verification` prints "--no-verification flag is only
  recommended with MIX_DEBUG=1" and otherwise works.
- [M] Scripted compile: `elixir -e <script>` that calls `Mix.start/0`,
  `Mix.Local.append_archives/0`, `Mix.Local.append_paths/0`,
  `Code.compile_file("mix.exs")` and `Mix.Task.run("compile", [..., "--return-errors"])`
  returns `{:ok | :noop | :error, [%Mix.Task.Compiler.Diagnostic{}]}`, with `file`
  (absolute), `position` (`{line, column}`, a line, or `0`), `message` and `severity`.
  An undefined variable came back as its own error diagnostic plus a summary
  ("cannot compile module ... (errors have been logged)") with position 0; a syntax
  error came back as one diagnostic whose message holds the whole report.
- [M] **Aliases.** `Mix.Task.run("compile", args)` runs a project alias of `compile` when
  there is one and returns the alias's result: with `aliases: [compile: ["compile", fn _
  -> :ok end]]` it returned `:ok`, not `{status, diagnostics}` (E3 review). The sandbox
  compile calls the task module, `Mix.Tasks.Compile.run(args)`, which returns the
  diagnostics with or without an alias (and does not run the alias's extra steps).
- [M] **Dependencies write into their own directory.** Compiling phoenix runs its
  `compile` alias, which `File.cp!`s templates into `deps/phoenix/priv/templates`; with
  the project's `deps/` mounted read-only that failed ("read-only file system", E3
  review). So `MIX_DEPS_PATH` must point at a writable directory the project does not
  own: the sandbox mirrors `deps/` into `_build/juggernaut/sandbox_deps`.
- [M] A second `compile` with nothing stale returned `:ok` (not always `:noop`) while
  re-printing earlier warnings; "Compiling N files" in the output is what shows work.
- [M] **Code path pruning.** A path added with `Code.append_path/1` or `elixir -pa`
  before Mix loads the project is gone by the time the project compiles or tests run
  (`Juggernaut.Peer.Switch` was "not available"). A module loaded explicitly with
  `:code.load_abs/1` after `Mix.Task.run("loadpaths")` (or before `mix test` starts)
  stays loaded.
- [M] Compile-time code reaches project functions: notbot's compile evaluated
  `Notbot.Engine.outcomes/0` from a module body, so a metamutant's switch module must be
  loadable in the compiling VM.
- [M] A test config that reads an environment variable (notbot's
  `MIX_TEST_PARTITION`) makes `mix test` recompile the project when that variable
  differs from the compile's.
- [M] Cold compile of the `plain_lib` sandbox with its dependencies (Juggernaut,
  Sourceror, Jason, NimbleOptions, Telemetry) took about 3 s; a new plain sandbox of
  notbot (1,286 files mirrored, its dependencies compiled into it) about 19.5 s.
- [M] (E4) A peer that loads the sandbox's `mix.exs` with the same `elixirc_options` as the
  sandbox compile (inference off) and runs `app.config` compiles nothing: the project's
  beam mtimes are unchanged. It still replays the warnings of earlier compiles.

## Compiling again in one VM (the compile server)

- Mix runs a task once per VM: a second `Mix.Tasks.Compile.run/1` in the same VM needs
  the compile tasks re-enabled first. IEx's `recompile` (decompiled from Elixir 1.20.5's
  `IEx.Helpers`) calls `Mix.Task.Compiler.reenable(config[:compilers] || Mix.compilers())`,
  which re-enables `compile`, `compile.all` and each `compile.<compiler>`; Juggernaut's
  server also re-enables `compile.protocols`. `loadpaths` stays done, which is the point.
- [M] On the `ecto_app` sandbox (a loaded host): a fresh `elixir` subprocess spent 74 to
  511 ms loading `mix.exs` and 1.45 to 2.65 s in `loadpaths`, then 0.2 s compiling; in
  one VM, each later compile of one changed file took 60 to 130 ms.
- Staleness (Elixir 1.20.5's `Mix.Compilers.Elixir`, decompiled): a source is stale when
  its size differs from the one recorded, or its mtime differs from the recorded one and
  its digest differs. mtimes are in seconds, so a same-size rewrite within the second of
  the last compile is missed [M] (a server run saw `:noop` after such a rewrite). Moving
  the mtime to any other value, an earlier one too, makes Mix read the digest;
  `Juggernaut.Sandbox.Sync` sets `old - 1`. A *future* mtime is not an option:
  `Mix.Utils.last_modified_and_size/1` warns that it "was set to the future, resetting
  to now" and touches the file.
- The recorded project and config mtimes live in the manifest, not in its file mtime.
- Beams built by the server and by one subprocess per compile were byte-identical once
  stripped (`:beam_lib.strip/1`), compared in the same sandbox path: beams carry their
  absolute source path, so two sandbox paths always differ [M].
