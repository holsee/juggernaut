defmodule JuggernautTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Config
  alias Juggernaut.FixtureProject

  test "reports the version declared in mix.exs" do
    assert Juggernaut.version() == Mix.Project.config()[:version]
    assert {:ok, %Version{}} = Version.parse(Juggernaut.version())
  end

  # HOL-198: below 1.12.3 Sourceror lacks the range fixes the mutators rely on
  # (docs/dependencies/sourceror.md); 1.13 and later 1.x stay allowed.
  test "requires sourceror 1.12.3 or a later 1.x" do
    {:sourceror, requirement} = List.keyfind(Mix.Project.config()[:deps], :sourceror, 0)

    for version <- ~w(1.12.3 1.12.4 1.13.0 1.99.0),
        do: assert(Version.match?(version, requirement), version)

    for version <- ~w(1.12.0 1.12.2 2.0.0),
        do: refute(Version.match?(version, requirement), version)
  end

  test "the code id hashes Juggernaut's modules, so a change to any of them changes it" do
    {:ok, modules} = :application.get_key(:juggernaut, :modules)
    assert Juggernaut.code_id() == Juggernaut.code_id(modules)
    assert Juggernaut.code_id() =~ ~r/\A[0-9a-f]{64}\z/
    # The order modules are listed in does not count; which modules and their code do.
    assert Juggernaut.code_id(Enum.reverse(modules)) == Juggernaut.code_id()
    refute Juggernaut.code_id(tl(Enum.sort(modules))) == Juggernaut.code_id()
    refute Juggernaut.code_id([Juggernaut.Config]) == Juggernaut.code_id([Juggernaut.Cache])
  end

  # HOL-201: projects checked their cache inputs through the internal
  # Engine.Reuse.data_files/2 (notcomputer's proof that STANDARDS.md counts).
  @tag :tmp
  test "cache_inputs/1 lists what cached results rest on besides the code and the tests",
       %{tmp_dir: dir} do
    for {file, text} <- [
          {"mix.exs", "defmodule P.MixProject do\nend\n"},
          {"lib/p.ex", "defmodule P do\nend\n"},
          {"lib/p/limit.txt", "5\n"},
          {"test/p_test.exs", ~s|File.read!("STANDARDS.md")\n|},
          {"STANDARDS.md", "rules\n"},
          {"INTRO.md", "readme\n"},
          {"docs/guide.md", "guide\n"},
          {"shared/lib/s.ex", "defmodule S do\nend\n"}
        ] do
      path = Path.join(dir, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    FixtureProject.commit!(dir)
    {:ok, config} = Config.load(dir, %{})
    config = %{config | cache_env: ["FEATURE_LIMIT", "API_MODE", "FEATURE_LIMIT", "B_FLAG"]}
    deps = [Path.join(dir, "shared"), Path.join(dir, "../elsewhere")]

    assert Juggernaut.cache_inputs(%{root: dir, config: config, path_deps: deps}) == %{
             files: [
               ".gitignore",
               "STANDARDS.md",
               "lib/p/limit.txt",
               "mix.exs",
               "shared/lib/s.ex"
             ],
             env: ["API_MODE", "B_FLAG", "FEATURE_LIMIT"],
             unkeyed: ["../elsewhere"]
           }

    # :all_tracked keeps the documentation; a glob list takes only its files.
    all = %{config | cache_inputs: :all_tracked, cache_env: []}

    assert %{files: [".gitignore", "INTRO.md", "STANDARDS.md", "docs/guide.md" | _], env: []} =
             Juggernaut.cache_inputs(%{root: dir, config: all})

    globs = %{config | cache_inputs: ["lib/**/*.txt"]}

    assert %{files: ["lib/p/limit.txt"], unkeyed: []} =
             Juggernaut.cache_inputs(%{root: dir, config: globs})

    # A :git the caller passes is the one asked: here, one that finds no repository.
    no_git = fn _args, _root -> {:error, "fatal: not a git repository"} end
    assert %{files: []} = Juggernaut.cache_inputs(%{root: dir, config: config, git: no_git})
  end

  # Review C-5: called as the guide shows it, the current project's path dependencies are
  # listed (a VM of the project's own: `Juggernaut.CacheInputsMixTest`).
  @tag :tmp
  test "cache_inputs/1 lists the current project's path dependencies, when root is its own",
       %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "mix.exs"), "defmodule P.MixProject do\nend\n")
    FixtureProject.commit!(dir)
    {:ok, config} = Config.load(dir, %{})
    request = %{root: dir, config: config}
    deps = fn -> [Path.join(dir, "../elsewhere")] end
    unkeyed = fn project -> Juggernaut.cache_inputs(request, fn -> project end).unkeyed end

    assert unkeyed.({Path.join(dir, "mix.exs"), deps}) == ["../elsewhere"]
    assert unkeyed.({Path.join(dir, "other/mix.exs"), deps}) == []
    assert unkeyed.({nil, deps}) == []

    # A caller's own list is taken as it is.
    given = Map.put(request, :path_deps, [])

    assert Juggernaut.cache_inputs(given, fn -> {Path.join(dir, "mix.exs"), deps} end).unkeyed ==
             []
  end

  @tag :tmp
  test "run/1 and check/2 run a project; check needs a recorded run", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.load(dir, %{})
    request = %{root: dir, config: config, env: %{}}

    assert {:error, %Juggernaut.Error{type: :usage}} = Juggernaut.check(["abcd"], request)

    assert {:ok, run} =
             Juggernaut.run(
               Map.merge(request, %{lane: :gate, scope: %{kind: :full, ref: nil, files: []}})
             )

    assert run.summary.verdict == :pass and run.mutants == []
    assert {:error, %Juggernaut.Error{message: message}} = Juggernaut.check(["abcd"], request)
    assert message == ~s(unknown mutant id "abcd")
  end

  @tag :tmp
  test "run/1 and check/2 answer a usage error for a missing or unknown key", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "lib"))
    {:ok, config} = Config.load(dir, %{})
    scope = %{kind: :full, ref: nil, files: []}

    assert {:error, %Juggernaut.Error{type: :usage, message: missing}} =
             Juggernaut.run(%{root: dir, config: config, scope: scope})

    assert missing =~ "required :lane option not found"

    assert {:error, %Juggernaut.Error{type: :usage, message: unknown}} =
             Juggernaut.run(%{
               root: dir,
               config: config,
               lane: :gate,
               scope: scope,
               max_mutant: 1
             })

    assert unknown =~ "unknown options [:max_mutant]"

    assert {:error, %Juggernaut.Error{type: :usage, message: check_missing}} =
             Juggernaut.check(["abcd"], %{config: config})

    assert check_missing =~ "required :root option not found"
    refute File.exists?(Path.join(dir, "_build"))
  end

  test "check/2 answers a usage error for a request that is not a map" do
    for request <- [[root: "."], nil] do
      assert {:error, %Juggernaut.Error{type: :usage, message: message}} =
               Juggernaut.check(["abcd"], request)

      assert message == "invalid request: expected a map, got: #{inspect(request)}"
    end
  end
end
