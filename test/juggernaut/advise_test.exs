defmodule Juggernaut.AdviseTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Advise
  alias Juggernaut.Advise.Tags
  alias Juggernaut.Cache.Footprint
  alias Juggernaut.Coverage.Index
  alias Juggernaut.Fixtures
  alias Juggernaut.Result
  alias Juggernaut.View.Advise, as: View
  alias Juggernaut.WarmSafe

  @relational "Grant.check/2:relational:4be1c09"
  @boolean "Grant.check/2:boolean:91aa0e2"
  @backoff "Client.backoff/1:integer:0a91c3e"
  @retry "Client.retry/2:return_value:5c2d7e1"
  @backoff_fn "Elixir.Demo.Client|backoff/1"

  @client "defmodule Demo.Client do\n  defp backoff(a), do: min(a, 10)\nend\n"
  @hashes %{"lib/demo/client.ex" => Footprint.file(@client)}
  @integration %{tags: ["integration"], paths: ["test/integration/**"]}

  defp hash, do: Footprint.resolve(@hashes["lib/demo/client.ex"], @backoff_fn)

  # A gate run whose mutants are each of a kind: chosen by their tests, from setup_all,
  # at boot (tried warm too), from a cast no test owns; one ignored, one pending.
  defp run(warm \\ :survived) do
    run = Fixtures.run()

    results =
      run.results
      |> Map.update!(@boolean, &%{&1 | selection: :file})
      |> Map.update!(@backoff, &%{&1 | selection: :boot, status: :survived})
      |> Map.update!(@retry, &%{&1 | selection: :suite, status: :survived})

    %{run | results: results, boot_lane: %{warm: %{@backoff => %{status: warm, hash: hash()}}}}
  end

  defp key(run, id), do: Enum.find(run.mutants, &(&1.id == id)).key

  defp index(run, backoff_labels \\ [{:test, {"Elixir.Demo.ClientTest", "test b"}}]) do
    record = fn hits, sources ->
      %{hash: "h", sources: %{}, keys: %{}, hit_sources: sources, hits: hits, us: 10}
    end

    %Index{
      files: %{
        "test/demo/grant_test.exs" =>
          record.(
            %{
              key(run, @relational) => [{:test, {"Elixir.Demo.GrantTest", "test a"}}],
              key(run, @boolean) => [{:file, "test/demo/grant_test.exs"}]
            },
            ["lib/demo/grant.ex"]
          ),
        "test/demo/client_test.exs" =>
          record.(
            %{
              key(run, @backoff) => backoff_labels,
              key(run, @retry) => [{:none, {:cast, "Demo.Client"}}]
            },
            ["lib/demo/client.ex"]
          ),
        "test/integration/pure_test.exs" =>
          record.(%{key(run, @relational) => [{:test, {"Elixir.PureTest", "test p"}}]}, [])
      }
    }
  end

  defp analyse(run, opts \\ []) do
    Advise.analyse(
      run,
      Keyword.merge(
        [
          index: index(run),
          tags: %{},
          integration: @integration,
          declarations: %WarmSafe{},
          pairs: WarmSafe.pairs(run, "run r"),
          hashes: @hashes
        ],
        opts
      )
    )
  end

  describe "category/1" do
    test "by how the mutant's tests were chosen" do
      assert Advise.category(%Result{mutant_id: "a", status: :killed, selection: :tests}) == :unit

      assert Advise.category(%Result{mutant_id: "a", status: :killed, selection: :reconfirm}) ==
               :unit

      assert Advise.category(%Result{mutant_id: "a", status: :survived, selection: :boot}) ==
               :startup

      assert Advise.category(%Result{mutant_id: "a", status: :killed, selection: :warm_first}) ==
               :startup

      assert Advise.category(%Result{mutant_id: "a", status: :killed, selection: :file}) ==
               :integration

      assert Advise.category(%Result{mutant_id: "a", status: :killed, selection: :suite}) ==
               :integration

      assert Advise.category(%Result{mutant_id: "a", status: :no_coverage}) == :uncovered
      assert Advise.category(%Result{mutant_id: "a", status: :ignored}) == :unscored
      assert Advise.category(nil) == :unscored
      assert Advise.categories() == [:unit, :startup, :integration, :uncovered, :unscored]
    end
  end

  describe "analyse/2" do
    test "counts each category and lists the modules with the most fallbacks first" do
      advice = analyse(run())

      assert advice.counts == %{unit: 1, startup: 1, integration: 2, uncovered: 0, unscored: 2}
      assert [client, grant] = advice.modules
      assert client.module == "Demo.Client" and client.counts.startup == 1
      assert grant.module == "Demo.Grant" and grant.counts.integration == 1
      assert advice.run_id == run().id and advice.lane == :gate
      assert advice.integration == @integration and advice.integration_only == 1
    end

    test "counts the kills only an integration test made" do
      run = run()

      results =
        Map.update!(run.results, @boolean, &%{&1 | status: :killed, test_lane: :integration})

      assert analyse(%{run | results: results}).integration_only == 2

      unit = Map.new(run.results, fn {id, r} -> {id, %{r | test_lane: nil}} end)
      none = analyse(%{run | results: unit})
      assert none.integration_only == 0
      refute View.render(:human, none) |> IO.iodata_to_binary() =~ "Killed only by integration"
    end

    test "a boot-set function whose warm and fresh results agree may be declared" do
      [backoff] = analyse(run()).startup

      assert backoff.name == "Demo.Client.backoff/1"
      assert backoff.advice == :declare and backoff.warm_tests?
      assert backoff.evidence.pairs == 1 and backoff.evidence.allows?
      assert backoff.mutants == 1 and backoff.warm_settled == 0 and backoff.declaration == nil
    end

    test "one that disagrees is unsafe, and gets a seam" do
      advice = analyse(run(:killed))
      assert [%{advice: :unsafe}] = advice.startup
      assert %{kind: :boot_state, subject: "Demo.Client.backoff/1"} = hd(advice.seams)
    end

    test "one no test runs after boot can only boot, and gets a process-start seam" do
      advice = analyse(run(), index: index(run(), []), pairs: [])
      assert [%{advice: :boot_only, warm_tests?: false}] = advice.startup
      seam = Enum.find(advice.seams, &(&1.kind == :startup_only))
      assert seam.why =~ "only the app start runs it"
    end

    test "with no pair at the code now, verify" do
      advice = analyse(run(), pairs: [], hashes: %{})
      assert [%{advice: :verify, evidence: %{pairs: 0}}] = advice.startup
    end

    test "a declaration that applies settles it" do
      run = run()

      evidence =
        WarmSafe.evidence(
          WarmSafe.pairs(run, "r"),
          @backoff_fn,
          "lib/demo/client.ex",
          hash(),
          false
        )

      declarations = WarmSafe.declare(%WarmSafe{}, evidence, "constants", "holsee", "t")
      advice = analyse(run, declarations: declarations)

      assert [%{advice: :declared, declaration: :applies}] = advice.startup

      assert [%{name: "Demo.Client.backoff/1", state: :applies, by: "holsee", pairs: 1}] =
               advice.declarations
    end

    test "test files by what they hit, and those whose lane disagrees" do
      advice = analyse(run())
      by_file = Map.new(advice.tests, &{&1.file, &1})

      client = by_file["test/demo/client_test.exs"]
      assert client.observed == :integration and client.declared == :unit

      assert client.unowned == 1 and client.startup_hits == 1 and
               client.misclassified =~ "integration test"

      grant = by_file["test/demo/grant_test.exs"]
      assert grant.observed == :unit and grant.own == 1 and grant.file_level == 1
      assert grant.misclassified == nil and grant.sources == 1 and grant.sites == 2

      pure = by_file["test/integration/pure_test.exs"]
      assert pure.declared == :integration and pure.misclassified =~ "unit tests"

      assert Enum.map(advice.misclassified, & &1.file) ==
               ["test/demo/client_test.exs", "test/integration/pure_test.exs"]
    end

    test "seams for code reached outside any test, by module" do
      seams = analyse(run()).seams
      unowned = Enum.find(seams, &(&1.kind == :unowned_process))
      assert unowned.subject == "Demo.Client" and unowned.mutants == 1
      assert unowned.why =~ "a cast to Demo.Client" and unowned.suggestion =~ "$callers"

      file = Enum.find(seams, &(&1.kind == :file_level))
      assert file.subject == "Demo.Grant" and file.why =~ "test/demo/grant_test.exs"
    end

    test "without an index there are no test rows" do
      advice = analyse(run(), index: nil)
      assert advice.tests == [] and advice.misclassified == []
      assert [%{advice: :boot_only}] = advice.startup
    end
  end

  describe "the rules" do
    test "advice/3" do
      agree = %{disagreed: [], allows?: true}
      none = %{disagreed: [], allows?: false}

      assert Advise.advice(:applies, %{disagreed: [:x]}, false) == :declared
      assert Advise.advice(nil, %{disagreed: [:x], allows?: false}, true) == :unsafe
      assert Advise.advice(:lapsed, agree, false) == :boot_only
      assert Advise.advice(nil, agree, true) == :declare
      assert Advise.advice(:unacked, none, true) == :verify
    end

    test "declared/3 by tag or path" do
      assert Advise.declared("test/a_test.exs", [:integration], @integration) == :integration
      assert Advise.declared("test/integration/x/a_test.exs", [], @integration) == :integration
      assert Advise.declared("test/a_test.exs", [:db], @integration) == :unit
    end

    test "misclassified/3" do
      assert Advise.misclassified(:unit, :integration, 3) =~ "integration test"
      assert Advise.misclassified(:integration, :unit, 3) =~ "unit tests"
      assert Advise.misclassified(:integration, :unit, 0) == nil
      assert Advise.misclassified(:unit, :startup, 3) == nil
      assert Advise.misclassified(:integration, :integration, 3) == nil
    end

    test "startup_suggestion/2" do
      assert Advise.startup_suggestion(:boot_only, true) =~ "start_supervised!"
      assert Advise.startup_suggestion(:boot_only, false) =~ "takes its inputs"
      assert Advise.startup_suggestion(:unsafe, true) =~ "pass the value in"
    end
  end

  describe "the view" do
    test "the agent document lists the advice; declaring is for a person only" do
      document = View.render(:agent, analyse(run())) |> Jason.decode!()

      assert document["kind"] == "advise"
      assert document["counts"]["startup"] == 1

      assert [%{"function" => "Demo.Client.backoff/1", "advice" => "declare"}] =
               document["startup"]

      assert document["next"] == []

      assert document["for_a_person"] == [
               "mix juggernaut.advise --warm-safe Demo.Client.backoff/1 --reason TEXT"
             ]

      assert document["integration"] == %{
               "tags" => ["integration"],
               "paths" => ["test/integration/**"]
             }

      assert Enum.map(document["misclassified"], & &1["file"]) |> length() == 2
    end

    test "verify is an agent's next step; an unacked core declaration a person's" do
      advice = analyse(run(), pairs: [])

      assert View.next(advice) == [
               "mix juggernaut.advise --verify --function Demo.Client.backoff/1"
             ]

      core = %{advice | declarations: [%{name: "A.b/0", state: :unacked}]}
      assert View.for_a_person(core) == ["mix juggernaut.advise --ack A.b/0 --as NAME"]
    end

    test "the human report names each section" do
      text = View.render(:human, analyse(run())) |> IO.iodata_to_binary()

      assert text =~ "Mutants: 1 unit, 1 startup, 2 integration, 0 uncovered, 2 unscored"

      assert text =~
               "Boot set\n  Demo.Client.backoff/1: 1 mutant, 1 warm/fresh pair (0 disagreed)"

      assert text =~ "Misclassified tests"
      assert text =~ "Seams"
      assert text =~ "For a person (never an agent)"
      assert text =~ "Killed only by integration tests: 1"
      refute text =~ "Warm-safe declarations"
    end

    test "verify's output" do
      e = WarmSafe.evidence(WarmSafe.pairs(run(:killed), "r"), @backoff_fn, "f", hash(), false)

      assert View.verified(:human, [e]) ==
               "Demo.Client.backoff/1: 1 warm/fresh pairs, 1 disagreed"

      assert %{"kind" => "advise_verify", "functions" => [%{"allows" => false, "agreed" => 0}]} =
               View.verified(:agent, [e]) |> Jason.decode!()
    end
  end

  describe "Tags.of_files/3" do
    @describetag :tmp

    test "attribute tags and those of a case template the file uses", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "test/support"))

      File.write!(Path.join(dir, "test/support/db_case.ex"), """
      defmodule My.DbCase do
        use ExUnit.CaseTemplate
        using do
          quote do
            @moduletag :db
          end
        end
      end
      """)

      File.write!(Path.join(dir, "test/a_test.exs"), """
      defmodule ATest do
        use My.DbCase
        @moduletag [:slow, skip: false, timeout: 5]
        @describetag :integration
        @tag nil
        test "t", do: :ok
      end
      """)

      File.write!(Path.join(dir, "test/b_test.exs"), "defmodule BTest do (\n")

      assert Tags.of_files(dir, ["test/a_test.exs", "test/b_test.exs", "test/c_test.exs"], [
               "test"
             ]) ==
               %{
                 "test/a_test.exs" => [:db, :integration, :slow, :timeout],
                 "test/b_test.exs" => [],
                 "test/c_test.exs" => []
               }
    end
  end
end
