defmodule Mix.Tasks.JuggernautAdviseTest do
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.Cache.Footprint
  alias Juggernaut.CLI
  alias Juggernaut.Config
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Fixtures
  alias Juggernaut.Store
  alias Juggernaut.Store.Layout
  alias Juggernaut.Store.Runs
  alias Juggernaut.WarmSafe
  alias Mix.Tasks.Juggernaut.Advise, as: Task

  @moduletag :tmp

  @backoff "Client.backoff/1:integer:0a91c3e"
  @name "Demo.Client.backoff/1"
  @client "defmodule Demo.Client do\n  defp backoff(a), do: min(a, 10)\nend\n"

  setup %{tmp_dir: dir} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    File.mkdir_p!(Path.join(dir, "lib/demo"))
    File.write!(Path.join(dir, "lib/demo/client.ex"), @client)
    {:ok, _layout} = Layout.ensure(Store.root(dir))
    %{ctx: %{env: %{}, root: dir}}
  end

  defp hash, do: Footprint.resolve(Footprint.file(@client), "Elixir.Demo.Client|backoff/1")

  # The fixture run with the backoff mutant in the boot set, tried warm (`warm`) and
  # scored fresh (`fresh`).
  defp record!(root, warm, fresh) do
    run = Fixtures.run()
    results = Map.update!(run.results, @backoff, &%{&1 | selection: :boot, status: fresh})
    lane = lane(%{@backoff => %{status: warm, hash: hash()}})
    :ok = Runs.write(Store.root(root), %{run | results: results, boot_lane: lane})
  end

  defp lane(warm) do
    %{
      boot_set: 1,
      warm_tried: 1,
      warm_killed: 0,
      warm_ms: 5,
      boot_lane: 1,
      strike_killed: 0,
      concurrency: 1,
      reason: "1 at once",
      warm: warm
    }
  end

  defp lines(kind) do
    receive do
      {:mix_shell, ^kind, [message]} -> [message | lines(kind)]
    after
      0 -> []
    end
  end

  defp entries(root) do
    {:ok, declarations} = WarmSafe.read(root)
    declarations.entries
  end

  defp declare(ctx, env \\ %{}),
    do: CLI.run(Task, ["--warm-safe", @name, "--reason", "constants"], %{ctx | env: env})

  describe "action/2" do
    test "one action at a time, each with what it needs" do
      assert Task.action([], []) == {:ok, {:advise, []}}
      assert Task.action([], ["latest~1"]) == {:ok, {:advise, ["latest~1"]}}
      assert Task.action([verify: true], []) == {:ok, :verify}
      assert Task.action([warm_safe: "A.b/0", reason: "r"], []) == {:ok, :declare}
      assert Task.action([ack: "A.b/0", as: "holsee"], []) == {:ok, :ack}
      assert Task.action([revoke: "A.b/0"], []) == {:ok, {:revoke, "A.b/0"}}
      assert Task.action([declarations: true], []) == {:ok, :declarations}

      for {opts, args, message} <- [
            {[warm_safe: "A.b/0"], [], "--warm-safe needs --reason"},
            {[warm_safe: "A.b/0", reason: "  "], [], "--warm-safe needs --reason"},
            {[ack: "A.b/0"], [], "--ack needs --as"},
            {[verify: true, declarations: true], [], "only one of"},
            {[verify: true], ["latest"], "RUN is read only without an action"}
          ] do
        assert {:error, error} = Task.action(opts, args)
        assert error.message =~ message
      end
    end
  end

  test "integration/2 takes the test lanes' integration lane, or the default", %{ctx: ctx} do
    {:ok, config} = Config.load(ctx.root, %{})

    assert Task.integration(config, []) == %{
             tags: ["integration"],
             paths: ["test/integration/**"]
           }

    assert Task.integration(config, integration_tag: [":db", "external", "db"]) ==
             %{tags: ["db", "external"], paths: ["test/integration/**"]}

    lanes = Map.put(config, :test_lanes, integration: [tags: [:fixture], paths: []])
    assert Task.integration(lanes, []) == %{tags: ["fixture"], paths: []}
  end

  test "advice needs a scored run", %{ctx: ctx} do
    assert CLI.run(Task, [], ctx) == 2
    assert [error] = lines(:error)
    assert error =~ "no scored run to advise on"
  end

  test "the advice on the latest run, for people and agents", %{ctx: ctx} do
    record!(ctx.root, :killed, :killed)
    assert CLI.run(Task, [], ctx) == 0
    assert [text] = lines(:info)
    assert text =~ "Advice on run 20261123T150102Z-7f3a (gate lane)"
    assert text =~ "#{@name}: 1 mutant, 1 warm/fresh pair (0 disagreed)"

    # No coverage index: tests reaching the code after boot cannot be seen.
    assert text =~ "no test runs it after boot"

    assert CLI.run(Task, ["20261123T150102Z-7f3a", "--format", "agent"], ctx) == 0
    assert [json] = lines(:info)
    assert %{"kind" => "advise", "startup" => [%{"function" => @name}]} = Jason.decode!(json)
    assert CLI.run(Task, ["latest~3"], ctx) == 2
  end

  describe "declaring" do
    test "an agent is refused", %{ctx: ctx} do
      record!(ctx.root, :killed, :killed)
      assert declare(ctx, %{"JUGGERNAUT_ACTOR" => "agent:builder-3"}) == 2
      assert [error] = lines(:error)
      assert error =~ "only a person declares a function warm-safe"
      assert entries(ctx.root) == []
    end

    test "evidence that disagrees is refused, naming the mutant", %{ctx: ctx} do
      record!(ctx.root, :killed, :survived)
      assert declare(ctx) == 2
      assert [error] = lines(:error)
      assert error =~ "error: #{@name} is not warm-safe: 1 of 1 warm/fresh pairs disagreed"
      assert error =~ "#{@backoff} warm killed, fresh survived"
    end

    test "no pair at the current code is refused, with the command that gathers one",
         %{ctx: ctx} do
      record!(ctx.root, :killed, :killed)
      File.write!(Path.join(ctx.root, "lib/demo/client.ex"), String.replace(@client, "10", "11"))
      assert declare(ctx) == 2
      assert [error] = lines(:error)
      assert error =~ "mix juggernaut.advise --verify --function #{@name}"
    end

    test "a function the run did not mutate, or a bad name, is refused", %{ctx: ctx} do
      record!(ctx.root, :killed, :killed)

      assert CLI.run(Task, ~w(--warm-safe Demo.Other.f/0 --reason r), ctx) == 2
      assert CLI.run(Task, ~w(--warm-safe nope --reason r), ctx) == 2
      assert [missing, invalid] = lines(:error)
      assert missing =~ "Demo.Other.f/0 has no mutants in the latest scored run"
      assert invalid =~ "invalid function \"nope\""
    end

    test "a person declares on agreeing evidence; it is listed and can be revoked",
         %{ctx: ctx} do
      record!(ctx.root, :survived, :survived)
      assert declare(ctx, %{"JUGGERNAUT_ACTOR" => "holsee"}) == 0
      assert [line] = lines(:info)
      assert line == "declared #{@name} warm-safe on 1 agreeing warm/fresh pairs: constants"

      assert [entry] = entries(ctx.root)
      assert entry["by"] == "holsee" and entry["function_hash"] == hash()
      assert entry["evidence"]["sources"] == ["run 20261123T150102Z-7f3a"]

      assert CLI.run(Task, ["--declarations"], ctx) == 0
      assert [listing] = lines(:info)
      assert listing == "#{@name}  applies  constants  (by holsee)"

      assert CLI.run(Task, ["--revoke", @name], ctx) == 0
      assert [_revoked] = lines(:info)
      assert entries(ctx.root) == []
      assert CLI.run(Task, ["--revoke", @name], ctx) == 2
      assert CLI.run(Task, ["--declarations"], ctx) == 0
      assert lines(:info) == ["no warm-safe declarations"]
    end
  end

  describe "acknowledging" do
    setup %{ctx: ctx} do
      record!(ctx.root, :killed, :killed)
      run = Fixtures.run()
      core = Enum.map(run.mutants, &%{&1 | core?: true})
      results = Map.update!(run.results, @backoff, &%{&1 | selection: :boot, status: :killed})
      lane = lane(%{@backoff => %{status: :killed, hash: hash()}})

      :ok =
        Runs.write(Store.root(ctx.root), %{run | mutants: core, results: results, boot_lane: lane})

      :ok
    end

    test "a core declaration waits for a person's ack; an agent cannot give it", %{ctx: ctx} do
      assert declare(ctx) == 0
      assert [_declared, hint] = lines(:info)

      assert hint ==
               "core code: the declaration changes nothing until a person runs " <>
                 "mix juggernaut.advise --ack #{@name} --as NAME"

      assert CLI.run(Task, ["--declarations"], ctx) == 0
      assert [listing] = lines(:info)
      assert listing =~ "unacked"

      assert CLI.run(Task, ["--ack", @name, "--as", "agent:x"], ctx) == 2
      agent = %{ctx | env: %{"JUGGERNAUT_ACTOR" => "agent:y"}}
      assert CLI.run(Task, ["--ack", @name, "--as", "holsee"], agent) == 2
      assert [first, second] = lines(:error)
      assert first =~ "only a person acknowledges" and second =~ "only a person acknowledges"

      assert CLI.run(Task, ["--ack", @name, "--as", "holsee"], ctx) == 0
      assert [%{"ack" => %{"by" => "holsee"}}] = entries(ctx.root)
      assert lines(:info) == ["acknowledged the warm-safe declaration on #{@name} as holsee"]
      assert CLI.run(Task, ["--declarations"], ctx) == 0
      assert [listing] = lines(:info)
      assert listing =~ "applies" and listing =~ "acked by holsee"
    end

    test "acknowledging what was never declared is refused", %{ctx: ctx} do
      assert CLI.run(Task, ["--ack", @name, "--as", "holsee"], ctx) == 2
      assert [error] = lines(:error)
      assert error =~ "no warm-safe declaration on #{@name}"
    end
  end

  describe "verifying" do
    test "a function name that does not parse is refused", %{ctx: ctx} do
      record!(ctx.root, :killed, :killed)
      assert CLI.run(Task, ~w(--verify --function nope), ctx) == 2
      assert [error] = lines(:error)
      assert error =~ "invalid function \"nope\""
    end

    test "a run with no boot-set mutant of the function has nothing to verify", %{ctx: ctx} do
      record!(ctx.root, :killed, :killed)
      assert CLI.run(Task, ~w(--verify --function Demo.Other.f/0), ctx) == 2
      assert [error] = lines(:error)
      assert error =~ "no boot-set mutant that tests run after boot"
    end

    test "sample/5 takes at most N per function, the same N for the same seed", %{ctx: ctx} do
      run = Fixtures.run()

      results =
        Map.new(run.results, fn {id, r} -> {id, %{r | selection: :boot}} end)

      run = %{run | results: results}
      assert {:ok, all} = Task.sample(run, [], 5, 1, ctx.root)
      assert length(all) == length(run.mutants)
      assert {:ok, one_each} = Task.sample(run, [], 1, 1, ctx.root)
      # Grant.check/2, Client.backoff/1, Client.retry/2 and Client.log/1.
      assert length(one_each) == 4
      assert Task.sample(run, [], 1, 1, ctx.root) == {:ok, one_each}

      assert {:ok, [@backoff]} =
               Task.sample(run, ["Elixir.Demo.Client|backoff/1"], 3, 9, ctx.root)
    end
  end

  describe "exactly" do
    # Every mutant of the fixture run in the boot set.
    defp all_boot(root) do
      run = Fixtures.run()

      run = %{
        run
        | results: Map.new(run.results, fn {id, r} -> {id, %{r | selection: :boot}} end)
      }

      :ok = Runs.write(Store.root(root), run)
      run
    end

    # A coverage index in which only `ids` are reached by a test.
    defp index!(root, run, ids) do
      hits =
        for m <- run.mutants,
            m.id in ids,
            into: %{},
            do: {m.key, [{:test, {"Elixir.DemoTest", "test a"}}]}

      index = %Index{globals: "g", files: %{"test/demo_test.exs" => %{hits: hits}}}
      :ok = Index.write(Layout.coverage_index_file(Store.root(root)), index)
    end

    test "action/2 takes an option given as false as not given" do
      assert Task.action([verify: false, declarations: nil], []) == {:ok, {:advise, []}}
    end

    test "integration/2 keeps the default with no integration lane, and trims a given tag",
         %{ctx: ctx} do
      {:ok, config} = Config.load(ctx.root, %{})
      lanes = Map.put(config, :test_lanes, unit: [tags: [:unit]])

      assert Task.integration(lanes, []) == %{
               tags: ["integration"],
               paths: ["test/integration/**"]
             }

      assert Task.integration(config, integration_tag: [" :db "]).tags == ["db"]
    end

    test "sample/5 picks by seed per function, functions in order", %{ctx: ctx} do
      run = all_boot(ctx.root)
      client = "Client.backoff/1:integer:0a91c3e Client.log/1:string:e3f40b2"

      assert Task.sample(run, [], 1, 1, ctx.root) ==
               {:ok,
                String.split(
                  client <>
                    " Client.retry/2:return_value:5c2d7e1 Grant.check/2:relational:4be1c09"
                )}

      assert Task.sample(run, [], 1, 5, ctx.root) ==
               {:ok,
                String.split(
                  client <> " Client.retry/2:integer:77ab012 Grant.check/2:boolean:91aa0e2"
                )}

      assert Task.sample(run, [], 5, 1, ctx.root) ==
               {:ok,
                String.split(
                  client <>
                    " Client.retry/2:return_value:5c2d7e1 Client.retry/2:integer:77ab012" <>
                    " Grant.check/2:relational:4be1c09 Grant.check/2:boolean:91aa0e2"
                )}
    end

    test "sample/5 takes only the mutants a test reaches when there is an index", %{ctx: ctx} do
      run = all_boot(ctx.root)
      index!(ctx.root, run, [@backoff, "Grant.check/2:boolean:91aa0e2"])

      assert Task.sample(run, [], 5, 1, ctx.root) ==
               {:ok, [@backoff, "Grant.check/2:boolean:91aa0e2"]}

      only_boot = %{run | results: Map.update!(run.results, @backoff, &%{&1 | selection: :tests})}

      assert Task.sample(only_boot, [], 5, 1, ctx.root) ==
               {:ok, ["Grant.check/2:boolean:91aa0e2"]}
    end

    test "--verify samples every function by default and runs the check, printing its phases",
         %{ctx: ctx} do
      all_boot(ctx.root)
      ctx = Map.put(ctx, :progress, &send(self(), {:progress, &1}))
      assert CLI.run(Task, ~w(--verify --seed 4), ctx) == 2
      assert [error] = lines(:error)
      assert error =~ ~s(no source file matches "lib/demo/grant.ex")

      phases = for {:progress, line} <- Process.info(self(), :messages) |> elem(1), do: line
      assert [prepare, plan | _] = phases
      assert prepare =~ ~r/\Aphase prepare \d+ ms\z/
      assert plan =~ ~r/\Aphase plan \d+ ms\z/
    end

    test "the refusals, word for word", %{ctx: ctx} do
      record!(ctx.root, :killed, :survived)
      assert declare(ctx) == 2

      assert lines(:error) == [
               "error: #{@name} is not warm-safe: 1 of 1 warm/fresh pairs disagreed (" <>
                 "#{@backoff} warm killed, fresh survived)"
             ]

      File.write!(Path.join(ctx.root, "lib/demo/client.ex"), String.replace(@client, "10", "11"))
      assert declare(ctx) == 2

      assert lines(:error) == [
               "error: no warm/fresh pair for #{@name} at its current code: " <>
                 "run mix juggernaut.advise --verify --function #{@name}"
             ]
    end

    test "a declaration's reason is trimmed, its time is to the second, and an unknown author is said",
         %{ctx: ctx} do
      record!(ctx.root, :survived, :survived)
      args = ["--warm-safe", @name, "--reason", "  constants  "]
      assert CLI.run(Task, args, %{ctx | env: %{"JUGGERNAUT_ACTOR" => "holsee"}}) == 0

      assert lines(:info) == [
               "declared #{@name} warm-safe on 1 agreeing warm/fresh pairs: constants"
             ]

      assert [entry] = entries(ctx.root)
      assert entry["reason"] == "constants"
      assert entry["at"] =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/

      {:ok, declarations} = WarmSafe.read(ctx.root)
      :ok = WarmSafe.write(ctx.root, %{declarations | entries: [Map.delete(entry, "by")]})
      assert CLI.run(Task, ["--declarations"], ctx) == 0
      assert lines(:info) == ["#{@name}  applies  constants  (by unknown)"]

      assert CLI.run(Task, ["--revoke", @name], ctx) == 0
      assert lines(:info) == ["revoked the warm-safe declaration on #{@name}"]
    end
  end
end
