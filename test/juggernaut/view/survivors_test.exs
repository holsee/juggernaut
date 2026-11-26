defmodule Juggernaut.View.SurvivorsTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.View.Survivors

  @opts [sources: Fixtures.sources(), test_files: Fixtures.test_files()]

  defp text(iodata), do: IO.iodata_to_binary(iodata)

  defp agent(run, opts \\ @opts, listing \\ []) do
    :agent
    |> Survivors.render(run, opts, listing)
    |> text()
    |> Jason.decode!()
  end

  # The fixture run with each mutant copied `n` times under new ids.
  defp many(n) do
    run = Fixtures.run()

    copies =
      for i <- 1..n, mutant <- run.mutants do
        id = String.replace(mutant.id, ~r/:(\w+)$/, ":#{i}\\1")
        {%{mutant | id: id}, %{run.results[mutant.id] | mutant_id: id}}
      end

    %{
      run
      | mutants: Enum.map(copies, &elem(&1, 0)),
        results: Map.new(copies, fn {m, r} -> {m.id, r} end)
    }
  end

  describe "human" do
    test "groups survivors by file with the group's total" do
      output = text(Survivors.render(:human, Fixtures.run(), @opts))

      assert output =~
               "Survivors of run 20261123T150102Z-7f3a: 1 survived, 1 not covered, by file\n"

      assert output =~ "lib/demo/client.ex  (2 survivors)\n"
      assert output =~ "SURVIVED  Client.backoff/1:integer:0a91c3e"
      assert output =~ "NO COVERAGE  Client.retry/2:return_value:5c2d7e1"
      refute output =~ "more, see"
    end

    test "core groups come first, by operator or module" do
      opts = Keyword.put(@opts, :timeouts, :survived)
      output = text(Survivors.render(:human, Fixtures.run(), opts, group_by: :operator))
      assert output =~ "timeouts scored as survived, by operator"
      [_, boolean, integer, return_value] = String.split(output, ~r/^(?=\w+(  core)?  \()/m)
      assert boolean =~ ~r/\Aboolean  core  \(1 survivor\)/
      assert integer =~ ~r/\Ainteger  \(1 survivor\)/
      assert return_value =~ ~r/\Areturn_value  \(1 survivor\)/

      by_module = text(Survivors.render(:human, Fixtures.run(), opts, group_by: :module))
      assert by_module =~ ~r/Demo.Grant  core  \(1 survivor\).*Demo.Client  \(2 survivors\)/s
    end

    test "pages with explicit counts and a next command that keeps the grouping" do
      run = many(3)
      opts = Keyword.merge(@opts, per_page: 4)
      output = text(Survivors.render(:human, run, opts, group_by: :operator, core_only: false))
      assert output =~ "3 survived, 3 not covered, by operator"
      assert output =~ "integer  (3 survivors)"
      assert output =~ "return_value  (3 survivors, 1 on this page)"

      assert output =~
               "2 more, see --page 2 (mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 4 --group-by operator)\n"

      page2 =
        text(Survivors.render(:human, run, Keyword.put(opts, :page, 2), group_by: :operator))

      assert page2 =~ "return_value  (3 survivors, 2 on this page)"
      refute page2 =~ "more, see"
      refute page2 =~ "past the end"
    end

    test "a page past the end says so and names the last page, in human and markdown" do
      opts = Keyword.merge(@opts, page: 9, per_page: 2)
      output = text(Survivors.render(:human, many(3), opts))
      assert output =~ "3 survived, 3 not covered, by file\n\n"

      assert output =~
               "\nPage 9 is past the end: 6 survivors fill 3 pages of 2, the last is --page 3\n"

      refute output =~ "SURVIVED"

      one = text(Survivors.render(:markdown, Fixtures.run(), opts))

      assert one =~
               "_Page 9 is past the end: 2 survivors fill 1 page of 2, the last is --page 1._\n"

      last = text(Survivors.render(:human, many(3), Keyword.put(opts, :page, 3)))
      refute last =~ "past the end"
    end

    test "core only keeps core survivors, and says when there are none" do
      assert text(Survivors.render(:human, Fixtures.run(), @opts, core_only: true)) ==
               "No survivors in run 20261123T150102Z-7f3a.\n"

      opts = Keyword.put(@opts, :timeouts, :survived)
      output = text(Survivors.render(:human, Fixtures.run(), opts, core_only: true))
      assert output =~ "lib/demo/grant.ex  core  (1 survivor)"
      refute output =~ "client.ex"
    end
  end

  describe "agent" do
    test "a document with counts, groups and the page" do
      doc = agent(Fixtures.run())
      assert doc["kind"] == "survivors"
      assert doc["group_by"] == "file"
      assert doc["counts"] == %{"survived" => 1, "no_coverage" => 1, "timeout" => 0}

      assert [
               %{
                 "key" => "lib/demo/client.ex",
                 "core" => false,
                 "total" => 2,
                 "survivors" => survivors
               }
             ] = doc["groups"]

      assert Enum.map(survivors, & &1["id"]) == [
               "Client.backoff/1:integer:0a91c3e",
               "Client.retry/2:return_value:5c2d7e1"
             ]

      assert hd(survivors)["verify"] == "mix juggernaut.check 0a91c3e --format agent"

      assert doc["page"] == %{
               "page" => 1,
               "per_page" => 20,
               "pages" => 1,
               "total" => 2,
               "more" => 0,
               "past_end" => false,
               "next" => nil
             }
    end

    test "a page past the end gives the number of pages and says it is past the end" do
      doc = agent(Fixtures.run(), Keyword.merge(@opts, page: 9, per_page: 1))
      assert doc["groups"] == []

      assert doc["page"] == %{
               "page" => 9,
               "per_page" => 1,
               "pages" => 2,
               "total" => 2,
               "more" => 0,
               "past_end" => true,
               "next" => nil
             }

      last = agent(Fixtures.run(), Keyword.merge(@opts, page: 2, per_page: 1))
      assert %{"pages" => 2, "past_end" => false} = last["page"]

      none = agent(Fixtures.run(), Keyword.merge(@opts, page: 3), core_only: true)
      assert %{"pages" => 0, "total" => 0, "past_end" => false} = none["page"]
    end

    test "the next page command names the format and the flags in use" do
      doc = agent(many(2), Keyword.put(@opts, :per_page, 3), group_by: :module, core_only: false)
      assert doc["page"]["more"] == 1

      assert doc["page"]["next"] ==
               "mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 3 --format agent --group-by module"

      opts = Keyword.merge(@opts, per_page: 1, timeouts: :survived)
      doc = agent(many(2), opts, core_only: true)
      assert doc["page"]["next"] =~ "--format agent --core-only"
      assert doc["core_only"] == true
    end
  end

  describe "markdown and github" do
    test "markdown groups with headings and diff fences" do
      output = text(Survivors.render(:markdown, Fixtures.run(), @opts))

      assert output =~
               "## Survivors of run `20261123T150102Z-7f3a`\n\n1 survived, 1 not covered, by file.\n"

      assert output =~ "### `lib/demo/client.ex` (2)\n"
      assert output =~ "```diff\n  @@ -106 +106 @@\n  -10\n  +9\n"

      paged = text(Survivors.render(:markdown, many(2), Keyword.put(@opts, :per_page, 3)))
      assert paged =~ "### `lib/demo/client.ex` (4, 3 on this page)"

      assert paged =~
               "_1 more, see `mix juggernaut.survivors --run 20261123T150102Z-7f3a --page 2 --per-page 3 --format markdown`._"

      assert text(Survivors.render(:markdown, Fixtures.run(), @opts, core_only: true)) =~ "None."
    end

    test "github annotates every survivor, core only when asked" do
      output = text(Survivors.render(:github, many(2), Keyword.put(@opts, :per_page, 1)))
      assert length(Regex.scan(~r/^::error file=lib\/demo\/client.ex/m, output)) == 4

      core = text(Survivors.render(:github, Fixtures.run(), @opts, core_only: true))
      refute core =~ "file=lib/demo/client.ex"
    end
  end
end
