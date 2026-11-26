defmodule Mix.Tasks.JuggernautAdviseRunTest do
  @moduledoc """
  `mix juggernaut.advise` on a copy of `test/fixtures/genserver_app`, after a gate run of
  `Limits` (computed at boot and called again by its tests), `Counter` (reached by a
  cast and a timer) and `Format` (reached from `setup_all` and `on_exit`):

    * the advice classifies their mutants, flags the counter's tests, and suggests seams;
    * `limit/1`'s warm and fresh results agree, `window/1`'s do not (its test compares
      what boot kept with a fresh call), in the gate run and under `--verify`;
    * only a person may declare `limit/1` warm-safe, and `window/1` cannot be;
    * once declared, a gate run settles `limit/1`'s boot-set mutants on a warm worker and
      boots only `window/1`'s; the release lane boots both.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.Runs
  alias Juggernaut.WarmSafe

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @limits "lib/genserver_app/limits.ex"
  @limit "GenserverApp.Limits.limit/1"
  @window "GenserverApp.Limits.window/1"

  setup_all do
    root = FixtureProject.copy!("genserver_app", "advise_genserver_app")
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    ctx = Acceptance.ctx(root)

    files = [@limits, "lib/genserver_app/counter.ex", "lib/genserver_app/format.ex"]
    argv = Enum.flat_map(files, &["--files", &1]) ++ ~w(--workers 2 --seed 3 --no-server)
    gate = Acceptance.run(Mix.Tasks.Juggernaut, argv ++ ~w(--format agent), ctx)
    advice = Acceptance.run(Mix.Tasks.Juggernaut.Advise, ~w(--format agent), ctx)

    verify =
      Acceptance.run(
        Mix.Tasks.Juggernaut.Advise,
        ~w(--verify --function #{@limit} --function #{@window} --sample 2 --seed 5 --format agent),
        ctx
      )

    agent = Acceptance.run(Mix.Tasks.Juggernaut.Advise, declare(@limit), agent(ctx))
    unsafe = Acceptance.run(Mix.Tasks.Juggernaut.Advise, declare(@window), ctx)
    declared = Acceptance.run(Mix.Tasks.Juggernaut.Advise, declare(@limit), ctx)
    listed = Acceptance.run(Mix.Tasks.Juggernaut.Advise, ~w(--declarations), ctx)

    limits = ~w(--files #{@limits} --workers 2 --seed 3 --no-server --no-cache --format agent)
    settled = Acceptance.run(Mix.Tasks.Juggernaut, limits, ctx)
    {:ok, settled_run} = Runs.load(Store.root(root), {:latest, 0})
    release = Acceptance.run(Mix.Tasks.Juggernaut, limits ++ ~w(--lane release), ctx)
    {:ok, release_run} = Runs.load(Store.root(root), {:latest, 0})

    %{
      root: root,
      gate: gate,
      advice: advice,
      verify: verify,
      agent: agent,
      unsafe: unsafe,
      declared: declared,
      listed: listed,
      settled: settled,
      settled_run: settled_run,
      release: release,
      release_run: release_run
    }
  end

  defp declare(name),
    do: ~w(--warm-safe #{name} --reason) ++ ["its tests check it against constants"]

  defp agent(ctx), do: %{ctx | env: Map.put(ctx.env, "JUGGERNAUT_ACTOR", "agent:builder")}

  defp startup(advice, name), do: Enum.find(advice["startup"], &(&1["function"] == name))

  defp results_of(run, fun) do
    for m <- run.mutants, m.function == fun, do: run.results[m.id]
  end

  test "the advice classifies the mutants and advises on each boot-set function", outcome do
    assert {code, _out, _err} = outcome.gate
    assert code in [0, 1]
    assert {0, _out, _err} = outcome.advice
    advice = Acceptance.json(outcome.advice)

    assert advice["kind"] == "advise"
    counts = advice["counts"]
    assert counts["startup"] > 0 and counts["integration"] > 0 and counts["unit"] > 0

    assert startup(advice, @limit)["advice"] == "declare"
    assert startup(advice, @limit)["evidence"]["pairs"] > 0

    window = startup(advice, @window)
    assert window["advice"] == "unsafe"
    assert window["evidence"]["disagreed"] != []
    assert hd(window["evidence"]["disagreed"])["warm"] == "killed"
    assert hd(window["evidence"]["disagreed"])["fresh"] == "survived"

    # Declaring is a person's: it is offered for one, never as an agent's next step.
    assert Enum.any?(advice["for_a_person"], &(&1 =~ "--warm-safe #{@limit}"))
    refute Enum.any?(advice["next"], &(&1 =~ "--warm-safe"))
  end

  test "seams for the boot state, the unowned processes and setup_all", outcome do
    seams = Acceptance.json(outcome.advice)["seams"]
    kinds = Map.new(seams, &{{&1["kind"], &1["subject"]}, &1})

    assert kinds[{"boot_state", @window}]["suggestion"] =~ "pass the value in"
    assert kinds[{"unowned_process", "GenserverApp.Counter"}]["why"] =~ "a message to"
    assert kinds[{"file_level", "GenserverApp.Format"}]["why"] =~ "format_test.exs"
  end

  test "the counter's tests run code in processes no test owns: misclassified", outcome do
    advice = Acceptance.json(outcome.advice)
    counter = Enum.find(advice["tests"], &(&1["file"] == "test/genserver_app/counter_test.exs"))

    assert counter["observed"] == "integration" and counter["declared"] == "unit"
    assert counter["misclassified"] =~ "integration test"
    assert Enum.any?(advice["misclassified"], &(&1["file"] == counter["file"]))

    limits = Enum.find(advice["tests"], &(&1["file"] == "test/genserver_app/limits_test.exs"))
    assert limits["observed"] == "startup" and limits["misclassified"] == nil
  end

  test "--verify runs a sample both ways and records the pairs", outcome do
    assert {0, _out, _err} = outcome.verify
    verified = Acceptance.json(outcome.verify)
    by_name = Map.new(verified["functions"], &{&1["function"], &1})

    assert by_name[@limit]["allows"] and by_name[@limit]["pairs"] > 0
    refute by_name[@window]["allows"]

    pairs = WarmSafe.read_verified(Store.root(outcome.root))
    assert Enum.any?(pairs, &String.starts_with?(&1.source, "verify"))
  end

  test "only a person declares, and only on evidence that agrees", outcome do
    assert {2, _out, [error]} = outcome.agent
    assert error =~ "only a person"

    assert {2, _out, [error]} = outcome.unsafe
    assert error =~ "not warm-safe"

    assert {0, [line], _err} = outcome.declared
    assert line =~ "declared #{@limit} warm-safe"

    {:ok, declarations} = WarmSafe.read(outcome.root)

    assert [%{"name" => @limit, "function_hash" => hash, "evidence" => evidence}] =
             declarations.entries

    assert is_binary(hash) and evidence["pairs"] > 0
    assert {0, [listing], _err} = outcome.listed
    assert listing =~ "#{@limit}  applies"
  end

  test "a gate run settles the declared function warm and boots the rest", outcome do
    run = outcome.settled_run
    assert run.lane == :gate
    limit = results_of(run, {:limit, 1}) |> Enum.reject(&(&1.selection == :tests))

    assert limit != []
    assert Enum.all?(limit, &(&1.selection == :warm_first and &1.worker != :boot))
    assert Enum.any?(limit, &(&1.reason =~ "declared warm-safe"))

    window = results_of(run, {:window, 1})
    assert Enum.all?(window, &(&1.selection == :boot and &1.status == :survived))
  end

  test "the release lane boots every boot-set mutant fresh", outcome do
    run = outcome.release_run
    assert run.lane == :release
    limit = results_of(run, {:limit, 1}) |> Enum.reject(&(&1.selection == :tests))

    assert limit != [] and Enum.all?(limit, &(&1.selection == :boot and &1.worker == :boot))
  end
end
