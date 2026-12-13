defmodule Juggernaut.Engine.InvalidMutantsTest do
  @moduledoc """
  An invalid mutant from end to end (HOL-382): a deliberately broken operator offers a
  mutant that does not compile, the real build (`Juggernaut.Schemata.build/3`, compiled in
  this VM) isolates it, the engine drops it unscored, and every view names it. The pool
  and the jobs are `Juggernaut.FakeHarness`'s.
  """
  # The build compiles in this VM and switches the compiler's module-conflict option.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.Config
  alias Juggernaut.Engine
  alias Juggernaut.FakeHarness
  alias Juggernaut.Result
  alias Juggernaut.Schemata
  alias Juggernaut.SchemataHelpers
  alias Juggernaut.View.Agent
  alias Juggernaut.View.Human
  alias Juggernaut.View.Live
  alias Juggernaut.View.MTE

  @moduletag :tmp
  # Its metamutants call the switch this VM runs on, so the self-run leaves it out, as it
  # does every test that compiles them here (`Juggernaut.Schemata.PoisonTest`).
  @moduletag :harness

  @demo """
  defmodule InvalidDemo do
    def counted(es, m), do: for(e <- es, (c = Map.get(m, e, 0)) < 3, do: {e, c})
  end
  """

  @mix_exs """
  defmodule InvalidDemo.MixProject do
    use Mix.Project
    def project, do: [app: :invalid_demo, version: "0.1.0"]
  end
  """

  setup %{tmp_dir: dir} do
    for {path, source} <- [
          {"lib/invalid_demo.ex", @demo},
          {"test/invalid_demo_test.exs", "defmodule InvalidDemoTest do\nend\n"},
          {"mix.exs", @mix_exs},
          {"mix.lock", "%{}\n"},
          {".juggernaut.exs", "[]"},
          {".gitignore", "/_build/\n/deps/\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), source)
    end

    for args <- [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-q", "-m", "init"]] do
      {_out, 0} =
        System.cmd("git", ["-c", "user.email=t@t", "-c", "user.name=t" | args],
          cd: dir,
          stderr_to_stdout: true
        )
    end

    on_exit(fn -> SchemataHelpers.unload([InvalidDemo]) end)
    {:ok, config} = Config.load(dir, %{})
    %{config: config}
  end

  # The relational family, deliberately broken: its first mutant of the filter replaces
  # the filter whole, as conditional did before HOL-382, though the filter's match binds
  # `c`, which the comprehension's body uses.
  defp broken_operator(%{mutants: mutants} = input, test) do
    [%{id: id} | _] = Enum.filter(mutants, &(&1.operator == :relational))
    send(test, {:broken, id})

    %{
      input
      | mutants: Enum.map(mutants, &if(&1.id == id, do: %{&1 | replacement: "true"}, else: &1))
    }
  end

  test "a mutant that does not compile is dropped unscored, and every view names it",
       %{tmp_dir: dir, config: config} do
    me = self()

    FakeHarness.script(
      build: fn root, inputs, _opts ->
        opts = [sandbox: Path.join(root, "_build/sb"), compile: SchemataHelpers.vm_compile()]
        Schemata.build(root, Enum.map(inputs, &broken_operator(&1, me)), opts)
      end
    )

    request = %{
      root: dir,
      config: config,
      lane: :gate,
      scope: %{kind: :files, ref: nil, files: ["lib/invalid_demo.ex"]},
      env: %{},
      seed: 7,
      harness: FakeHarness,
      on_event: &send(me, {:event, &1})
    }

    {:ok, run} = Engine.run(request)
    assert_receive {:broken, id}

    assert %Result{status: :compile_error, reason: reason} = run.results[id]
    assert reason =~ ~s(undefined variable "c")
    assert run.summary.counts.compile_error == 1
    # Every other mutant compiled.
    others = Map.delete(run.results, id)
    refute Enum.any?(Map.values(others), &(&1.status == :compile_error))

    document = run |> Agent.render([]) |> IO.iodata_to_binary() |> Jason.decode!()

    assert [
             %{
               "id" => ^id,
               "file" => "lib/invalid_demo.ex",
               "line" => 2,
               "operator" => "relational"
             }
           ] =
             document["invalid_mutants"]

    refute Enum.any?(document["not_scored"], &(&1["id"] == id))

    report = run |> MTE.render([]) |> IO.iodata_to_binary() |> Jason.decode!()
    assert [%{"id" => ^id}] = report["juggernaut"]["invalid_mutants"]
    refute id in for({_f, %{"mutants" => ms}} <- report["files"], m <- ms, do: m["id"])

    assert IO.iodata_to_binary(Human.render(run, [])) =~
             "1 invalid mutant was dropped: the build could not include it, so it is not scored; " <>
               "it is a mutator bug to report: lib/invalid_demo.ex:2 relational"

    assert [{:stderr, lines}] = Live.invalid(run)
    assert IO.iodata_to_binary(lines) =~ "#{id} at lib/invalid_demo.ex:2 relational: "
  end
end
