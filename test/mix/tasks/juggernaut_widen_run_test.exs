defmodule Mix.Tasks.JuggernautWidenRunTest do
  @moduledoc """
  A commit that changes only test support, config, `.juggernaut.exs`, `.gates.exs`,
  `mix.exs` or `mix.lock` widens the default `--changed` scope to the core (HOL-212), end
  to end on a copy of `test/fixtures/plain_lib` committed to a git repository of its own.
  Each such change can weaken what every test checks (a fake many tests rely on, a configured
  value), yet changes no source file and no test file. Before, the changed scope held
  nothing and the gate passed on zero mutants; now it holds the core, and a warning names
  the file that widened it.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.CLI
  alias Juggernaut.FixtureProject
  alias Juggernaut.PoolHelpers

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @core "lib/plain_lib/core.ex"
  @text "lib/plain_lib/text.ex"

  # One commit per kind of file, each on its own branch off `main`: the file and the edit.
  @kinds [
    {"test/support/fake.ex", "defmodule PlainLib.Fake do\n  def answer, do: :weaker\nend\n"},
    {"config/config.exs", "import Config\nconfig :plain_lib, answer: :weaker\n"},
    {".juggernaut.exs",
     ~s|[core: ["lib/plain_lib/core.ex"], raw_calls: [{PlainLib.Query, :where}], | <>
       ~s|thresholds: [core: 100, changed: 70, per: :file]]\n|},
    {".gates.exs", "[gates: [:weaker]]\n"},
    {"mix.exs", :mix_exs},
    {"mix.lock", :mix_lock}
  ]

  setup_all do
    root = FixtureProject.copy!("plain_lib", "widen_plain_lib", git: true)
    cover = PoolHelpers.cover_root!("widen_plain_lib")
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      PoolHelpers.import_cover(cover)
    end)

    me = self()

    ctx = %{
      env: %{},
      root: root,
      deps_path: Mix.Project.deps_path(),
      worker_opts: PoolHelpers.cover_opts(cover),
      progress: fn line -> send(me, {:stderr, line}) end
    }

    # The files the kinds edit, as `main` has them.
    write!(
      root,
      "test/support/fake.ex",
      "defmodule PlainLib.Fake do\n  def answer, do: 42\nend\n"
    )

    write!(root, "config/config.exs", "import Config\nconfig :plain_lib, answer: 42\n")
    write!(root, ".gates.exs", "[gates: []]\n")
    commit!(root, "support, config and gates")

    plans =
      Map.new(@kinds, fn {file, edit} ->
        branch!(root, file)
        write!(root, file, edited(root, file, edit))
        commit!(root, "change #{file}")
        {file, dry_run(ctx)}
      end)

    # A commit that changes a source file only: the changed scope is that file, not widened.
    branch!(root, @text)
    write!(root, @text, File.read!(Path.join(root, @text)) <> "\n# touched\n")
    commit!(root, "touch text")
    narrow = dry_run(ctx)

    # A real gate run on the mix.exs-only commit: it tests the core, and says why on stderr.
    git!(root, ["checkout", "-q", "widen-mix_exs"])
    run = run(ctx)

    # The same commit over plan_limit: refused, saying what widened the plan and what to do.
    git!(root, ["checkout", "-q", "-B", "limit-base", "main"])
    write!(root, ".juggernaut.exs", ~s|[core: ["lib/plain_lib/core.ex"], plan_limit: 1]\n|)
    commit!(root, "plan_limit 1")
    git!(root, ["checkout", "-q", "-B", "limit-work"])
    write!(root, "mix.exs", edited(root, "mix.exs", :mix_exs))
    commit!(root, "change mix.exs")
    refused = refused(%{ctx | env: %{"JUGGERNAUT_BASE" => "limit-base"}})

    # Repro R3a of the review: tests under spec/, which only the project's mix.exs names
    # (`test_paths: :project`), and a commit that weakens spec/support/fake.ex.
    git!(root, ["checkout", "-q", "-B", "spec-base", "main"])
    git!(root, ["mv", "test", "spec"])

    mix =
      root
      |> Path.join("mix.exs")
      |> File.read!()
      |> String.replace("PlainLib.MixProject", "WidenSpec.MixProject")
      |> String.replace(~s(version: "0.1.0"), ~s(version: "0.1.0", test_paths: ["spec"]))

    write!(root, "mix.exs", mix)
    commit!(root, "tests under spec")
    git!(root, ["checkout", "-q", "-B", "spec-work"])
    write!(root, "spec/support/fake.ex", "defmodule PlainLib.Fake do\n  def answer, do: 0\nend\n")
    commit!(root, "weaken the fake")

    spec =
      Mix.Project.in_project(:jg_widen_spec, root, fn _module ->
        dry_run(%{ctx | env: %{"JUGGERNAUT_BASE" => "spec-base"}})
      end)

    # Leaving the project marks Juggernaut's own as unprinted, so the next module's first
    # shell line would be `==> juggernaut`: print it here, where it is drained.
    Mix.shell().print_app()
    _banner = drain(:info)

    %{plans: plans, narrow: narrow, run: run, refused: refused, spec: spec}
  end

  defp edited(root, "mix.exs", :mix_exs) do
    root
    |> Path.join("mix.exs")
    |> File.read!()
    |> String.replace(~s(version: "0.1.0"), ~s(version: "0.1.1"))
  end

  defp edited(root, "mix.lock", :mix_lock), do: File.read!(Path.join(root, "mix.lock")) <> "\n"

  defp edited(_root, _file, content), do: content

  # A branch name may not end in `.lock`.
  defp branch!(root, file),
    do:
      git!(root, [
        "checkout",
        "-q",
        "-B",
        "widen-" <> String.replace(Path.basename(file), ".", "_"),
        "main"
      ])

  defp write!(root, file, content) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp commit!(root, message) do
    git!(root, ["add", "-A"])
    git!(root, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", message])
  end

  defp git!(root, args) do
    {out, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    out
  end

  defp dry_run(ctx) do
    0 = CLI.run(Mix.Tasks.Juggernaut, ~w(--dry-run --format agent), ctx)
    # Inside Mix.Project.in_project/3, Mix first names the project (`==> plain_lib`).
    [plan] = Enum.filter(drain(:info), &String.starts_with?(&1, "{"))
    Jason.decode!(plan)
  end

  defp run(ctx) do
    code = CLI.run(Mix.Tasks.Juggernaut, ~w(--workers 2 --format agent --seed 7), ctx)
    [json] = drain(:info)
    _errors = drain(:error)
    %{code: code, document: Jason.decode!(json), stderr: stderr()}
  end

  defp refused(ctx) do
    code = CLI.run(Mix.Tasks.Juggernaut, ~w(--workers 2 --format agent --seed 7), ctx)
    _document = drain(:info)
    %{code: code, errors: drain(:error), stderr: stderr()}
  end

  defp drain(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | drain(kind)]
    after
      0 -> []
    end
  end

  defp stderr do
    receive do
      {:stderr, line} -> [line | stderr()]
    after
      0 -> []
    end
  end

  defp files(plan), do: Enum.map(plan["by_file"], & &1["file"])

  for {file, _edit} <- @kinds do
    test "a commit that changes only #{file} widens the changed scope to the core",
         %{plans: plans} do
      plan = Map.fetch!(plans, unquote(file))

      assert plan["scope"]["kind"] == "changed"
      assert files(plan) == [@core]
      assert plan["counts"]["mutants"] > 0

      assert [%{"message" => message}] =
               Enum.filter(plan["warnings"], &(&1["code"] == "widened_to_core"))

      assert message =~ unquote(file)
    end
  end

  test "a widened plan over plan_limit is refused with what widened it and the remedy",
       %{refused: refused} do
    assert refused.code == 2
    assert Enum.any?(refused.stderr, &(&1 =~ "warning: mix.exs changed, so the changed scope"))
    error = Enum.join(refused.errors, "\n")
    assert error =~ "more than plan_limit (1)"
    assert error =~ "pass --size-ok to run it, or raise plan_limit"
    refute error =~ "--core"
  end

  test "test_paths :project follows the project's mix.exs: weakened spec support widens",
       %{spec: plan} do
    assert files(plan) == [@core]
    assert [%{"code" => "widened_to_core"}] = plan["warnings"]
  end

  test "a commit that changes only a source file is not widened", %{narrow: plan} do
    assert files(plan) == [@text]
    refute Enum.any?(plan["warnings"], &(&1["code"] == "widened_to_core"))
  end

  test "a gate run on a mix.exs-only commit tests the core and says why", %{run: run} do
    summary = run.document["summary"]

    assert summary["scope"]["kind"] == "changed"
    assert summary["counts"]["mutants"] > 0
    assert Map.keys(summary["score"]["files"]) == [@core]

    assert Enum.any?(
             run.stderr,
             &(&1 =~ "warning: " and &1 =~ "mix.exs changed" and &1 =~ "core")
           )

    assert summary["scope"]["widened"] == %{"by" => ["mix.exs"], "core" => true}
  end
end
