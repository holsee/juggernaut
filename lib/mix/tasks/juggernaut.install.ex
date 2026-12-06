if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Juggernaut.Install do
    @shortdoc "Installs Juggernaut: config file, .gitignore entry, optional agent guidance"

    @moduledoc """
    Sets a project up for Juggernaut.

        mix igniter.install juggernaut
        mix juggernaut.install [--agents] [--from-mutare]

    `mix igniter.install juggernaut` adds
    `{:juggernaut, "~> X.Y", only: [:dev, :test], runtime: false}` and then runs this task,
    which:

      * creates `.juggernaut.exs` with small defaults; an existing one is kept, and the
        recommended keys are shown as a notice instead. When the project depends on
        `ecto_sql`, `raw_calls` lists `Ecto.Query`'s `from`, the query macros a pipe
        chains after it (`join`, `where`, `or_where`, `select`, `select_merge`,
        `order_by`, `group_by`, `having`, `or_having`, `distinct`, `preload`, `update`,
        `windows`, `dynamic`), and `Ecto.Schema`'s `schema` and `embedded_schema`
        (compile-time macros whose arguments cannot be mutated), the configuration
        guide's example list. A query macro lists every argument position but 0, the
        query it is given, so the code that builds a query is mutated whether it is
        piped in or written in the brackets.
        `test_lanes` names the integration tests: the `:integration` tag, plus the
        conventional integration tags the test files set (`:external`, `:e2e`, `:db`,
        ...), which a notice lists;
      * appends `/_build/juggernaut/` to `.gitignore` unless `_build` is already ignored;
      * with `--agents`, writes a marked section to `AGENTS.md` telling coding agents how to
        use Juggernaut, replacing the section in place on later runs when it is one
        Juggernaut wrote. A section holding other text, an edited copy of Juggernaut's
        (lines removed or reordered), or a start marker with no end marker, is left alone:
        a warning says what it holds and what to do, the other files are still written,
        and the run then exits 2 (under `mix igniter.install`, a queued task fails, so
        that run exits non-zero too). And the agent skill
        `.claude/skills/juggernaut/SKILL.md` (how to use it, choose a lane, read its output,
        and tell when a fresh boot or the integration tests are needed), written again
        whenever it differs from this version's (the same bytes as `skills/juggernaut/SKILL.md`
        in Juggernaut's repository, which `gh skill install holsee/juggernaut juggernaut`
        installs);
      * with `--from-mutare`, converts the `call_routes` of `.mutare.exs` to `raw_calls`
        and `skip_calls`, warning about any it cannot convert. A `:raw` route without an
        arity becomes a whole entry, which, unlike Mutare, mutates the value piped into
        the call; a notice names each such route.

    No test helper change is needed. A second run changes nothing. Igniter's own flags
    (`--yes`, `--dry-run`, `--check`) apply; their exit codes are Igniter's.
    """

    use Igniter.Mix.Task

    alias Igniter.Project.Deps
    alias Juggernaut.Config.Mutare
    alias Juggernaut.Install

    @config ".juggernaut.exs"
    @mutare ".mutare.exs"
    @agents "AGENTS.md"

    @impl Mix.Task
    def run(argv) do
      super(argv)
      halt_if_refused(argv, File.cwd!(), Mix.shell())
    end

    @doc """
    What `run/1` does once Igniter has written: with `--agents`, exits 2 when the project
    at `root` keeps an `AGENTS.md` the install refused, telling `shell` why. The refusal
    was a warning, which Igniter exits 0 on (HOL-194). `:ok` otherwise.
    """
    @spec halt_if_refused([String.t()], Path.t(), module()) :: :ok | no_return()
    def halt_if_refused(argv, root, shell),
      do: if("--agents" in argv, do: Install.halt_if_refused(root, shell), else: :ok)

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :juggernaut,
        example: "mix igniter.install juggernaut --agents",
        only: [:dev, :test],
        dep_opts: [runtime: false],
        schema: [agents: :boolean, from_mutare: :boolean],
        defaults: [agents: false, from_mutare: false]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      options = igniter.args.options
      {igniter, conversion} = from_mutare(igniter, options[:from_mutare])
      {igniter, tags} = integration_tags(igniter)

      contents =
        Install.config_file(
          # juggernaut:ignore[operand_swap] the lists share no key, so their order does not matter
          [ecto?: Deps.has_dep?(igniter, :ecto_sql), integration_tags: tags] ++ conversion
        )

      igniter
      |> config(contents)
      |> gitignore()
      |> agents(options[:agents])
    end

    # The conventional integration tags the test files set (`Install.integration_tags/1`).
    # The glob loads the test files a real run has not read yet. Igniter's test mode
    # matches globs against absolute paths and loads every file up front, so no unit test
    # can tell this glob from another; the real install was checked by hand (HOL-139).
    defp integration_tags(igniter) do
      # juggernaut:ignore[string] no test can load this glob (see above)
      igniter = Igniter.include_glob(igniter, "test/**/*_test.exs")

      tags =
        igniter.rewrite
        |> Rewrite.sources()
        |> Enum.filter(&test_file?(&1.path))
        |> Enum.map(&Rewrite.Source.get(&1, :content))
        |> Install.integration_tags()

      case tags -- [:integration] do
        [] ->
          {igniter, tags}

        found ->
          notice =
            "test_lanes: the test files tag integration tests with " <>
              Enum.map_join(found, ", ", &inspect/1) <>
              "; those tests run only for the mutants the unit tests leave alive"

          {Igniter.add_notice(igniter, notice), tags}
      end
    end

    defp test_file?(path),
      do: String.starts_with?(path, "test/") and String.ends_with?(path, "_test.exs")

    defp from_mutare(igniter, false), do: {igniter, []}

    defp from_mutare(igniter, true) do
      if Igniter.exists?(igniter, @mutare) do
        convert(igniter, Mutare.parse(read_untracked(igniter, @mutare)))
      else
        {Igniter.add_warning(igniter, "--from-mutare: no .mutare.exs found; nothing converted"),
         []}
      end
    end

    # Reads a file as text without leaving it in the igniter: Igniter's write step parses
    # every `.exs` source it holds (`Igniter.Project.Module.move_files/2` asks for
    # `:quoted`), which a plain-text source lacks and a file that does not parse fails.
    # `include_existing_file/3` keeps a source the igniter already holds.
    defp read_untracked(igniter, path) do
      igniter
      |> Igniter.include_existing_file(path, source_handler: Rewrite.Source)
      |> Map.fetch!(:rewrite)
      |> Rewrite.source!(path)
      |> Rewrite.Source.get(:content)
    end

    defp convert(igniter, {:error, message}), do: {Igniter.add_warning(igniter, message), []}

    defp convert(igniter, {:ok, term}) do
      conversion = Mutare.convert(term)
      igniter = Enum.reduce(conversion.warnings, igniter, &Igniter.add_warning(&2, &1))
      igniter = Enum.reduce(conversion.notes, igniter, &Igniter.add_notice(&2, &1))
      {igniter, raw_calls: conversion.raw_calls, skip_calls: conversion.skip_calls}
    end

    defp config(igniter, contents) do
      if Igniter.exists?(igniter, @config) do
        Igniter.add_notice(
          igniter,
          "#{@config} already exists and was kept. Recommended contents:\n\n#{contents}"
        )
      else
        Igniter.create_new_file(igniter, @config, contents)
      end
    end

    defp gitignore(igniter) do
      {:ok, initial} = Install.gitignore("")

      Igniter.create_or_update_file(
        igniter,
        ".gitignore",
        String.trim_leading(initial),
        fn source ->
          case Install.gitignore(Rewrite.Source.get(source, :content)) do
            {:ok, contents} -> Rewrite.Source.update(source, :content, contents)
            :unchanged -> source
          end
        end
      )
    end

    defp agents(igniter, false), do: igniter

    defp agents(igniter, true) do
      igniter
      |> agents_file()
      |> Igniter.create_or_update_file(Install.skill_path(), Install.skill(), fn source ->
        case Install.skill_file(Rewrite.Source.get(source, :content)) do
          {:ok, contents} -> Rewrite.Source.update(source, :content, contents)
          :unchanged -> source
        end
      end)
    end

    # A refused AGENTS.md is a warning, not an issue: an issue stops Igniter writing any
    # file, the skill too. Igniter exits 0 on a warning, so the run exits 2 after it: run/1
    # does, and under another task (`mix igniter.install`), which does not call run/1, a
    # task queued after the writes does (Igniter then fails with its own exit code).
    defp agents_file(igniter) do
      current = if Igniter.exists?(igniter, @agents), do: read_untracked(igniter, @agents)

      case Install.agents(current) do
        {:ok, contents} ->
          # `Rewrite.Source.update/3` leaves a source whose content is unchanged as it is.
          Igniter.create_or_update_file(
            igniter,
            @agents,
            contents,
            &Rewrite.Source.update(&1, :content, contents)
          )

        {:error, refusal} ->
          igniter
          |> Igniter.add_warning("#{@agents}: " <> Install.agents_refusal(refusal))
          |> queue_refusal()
      end
    end

    defp queue_refusal(%{parent: nil} = igniter), do: igniter
    defp queue_refusal(igniter), do: Igniter.add_task(igniter, "juggernaut.install.refused")
  end
else
  defmodule Mix.Tasks.Juggernaut.Install do
    @shortdoc "Installs Juggernaut | Install `igniter` to use"

    @moduledoc """
    Sets a project up for Juggernaut. Needs Igniter: run `mix igniter.install juggernaut`,
    or add `{:igniter, "~> 0.8", only: [:dev, :test]}` and run this task again.

    Without Igniter, `mix juggernaut.install --agents` alone still writes the agent
    guidance (the `AGENTS.md` section and `.claude/skills/juggernaut/SKILL.md`), as it
    does with Igniter, so a project can refresh them after an upgrade.
    """

    use Mix.Task

    @impl Mix.Task
    defdelegate run(argv), to: Juggernaut.Install.WithoutIgniter
  end
end
