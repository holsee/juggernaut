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
        `ecto_sql`, `raw_calls` lists `Ecto.Query.from` and `Ecto.Schema.schema` and
        `embedded_schema` (compile-time macros whose arguments cannot be mutated).
        `test_lanes` names the integration tests: the `:integration` tag, plus the
        conventional integration tags the test files set (`:external`, `:e2e`, `:db`,
        ...), which a notice lists;
      * appends `/_build/juggernaut/` to `.gitignore` unless `_build` is already ignored;
      * with `--agents`, writes a marked section to `AGENTS.md` telling coding agents how to
        use Juggernaut, replacing the section in place on later runs, and the agent skill
        `.claude/skills/juggernaut/SKILL.md` (how to use it, choose a lane, read its output,
        and tell when a fresh boot or the integration tests are needed), written again
        whenever it differs from this version's (the same bytes as `skills/juggernaut/SKILL.md`
        in Juggernaut's repository, which `gh skill install holsee/juggernaut juggernaut`
        installs);
      * with `--from-mutare`, converts the `call_routes` of `.mutare.exs` to `raw_calls`
        and `skip_calls`, warning about any it cannot convert.

    No test helper change is needed. A second run changes nothing. Igniter's own flags
    (`--yes`, `--dry-run`, `--check`) apply; their exit codes are Igniter's.
    """

    use Igniter.Mix.Task

    alias Igniter.Project.Deps
    alias Juggernaut.Config.Mutare
    alias Juggernaut.Install

    @config ".juggernaut.exs"
    @mutare ".mutare.exs"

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
          [ecto?: Deps.has_dep?(igniter, :ecto_sql), integration_tags: tags] ++ conversion
        )

      igniter
      |> config(contents)
      |> gitignore()
      |> agents(options[:agents])
    end

    # The conventional integration tags the test files set (`Install.integration_tags/1`).
    defp integration_tags(igniter) do
      igniter = Igniter.include_glob(igniter, "test/**/*_test.exs")

      tags =
        igniter.rewrite
        |> Rewrite.sources()
        |> Enum.filter(&String.match?(&1.path, ~r{\Atest/.*_test\.exs\z}))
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
    defp read_untracked(igniter, path) do
      if Rewrite.has_source?(igniter.rewrite, path) do
        igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)
      else
        igniter
        |> Igniter.include_existing_file(path, source_handler: Rewrite.Source)
        |> Map.fetch!(:rewrite)
        |> Rewrite.source!(path)
        |> Rewrite.Source.get(:content)
      end
    end

    defp convert(igniter, {:error, message}), do: {Igniter.add_warning(igniter, message), []}

    defp convert(igniter, {:ok, term}) do
      conversion = Mutare.convert(term)
      igniter = Enum.reduce(conversion.warnings, igniter, &Igniter.add_warning(&2, &1))
      {igniter, raw_calls: conversion.raw_calls, skip_calls: conversion.skip_calls}
    end

    defp config(igniter, contents) do
      if Igniter.exists?(igniter, @config) do
        Igniter.add_notice(
          igniter,
          "#{@config} already exists and was kept. Recommended contents:\n\n#{contents}"
        )
      else
        Igniter.create_new_file(igniter, @config, contents, on_exists: :skip)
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
      |> Igniter.create_or_update_file("AGENTS.md", Install.agents(nil), fn source ->
        current = Rewrite.Source.get(source, :content)
        updated = Install.agents(current)
        if updated == current, do: source, else: Rewrite.Source.update(source, :content, updated)
      end)
      |> Igniter.create_or_update_file(Install.skill_path(), Install.skill(), fn source ->
        case Install.skill_file(Rewrite.Source.get(source, :content)) do
          {:ok, contents} -> Rewrite.Source.update(source, :content, contents)
          :unchanged -> source
        end
      end)
    end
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

    alias Juggernaut.CLI.ExitCode
    alias Juggernaut.Install

    @impl Mix.Task
    def run(["--agents"]) do
      for {path, change} <- Install.write_agents(File.cwd!()),
          do: Mix.shell().info("#{path}: #{change}")
    end

    def run(_argv) do
      Mix.shell().error(Install.igniter_missing_message())
      ExitCode.halt(2)
    end
  end
end
