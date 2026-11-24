defmodule Juggernaut.View.SurvivorListTest do
  use ExUnit.Case, async: true

  alias Juggernaut.Fixtures
  alias Juggernaut.View.SurvivorList

  defp agent(listing), do: listing |> SurvivorList.agent() |> Jason.encode!() |> Jason.decode!()

  test "the agent document lists survivors grouped, with keys in order and the page" do
    document =
      Fixtures.run()
      |> SurvivorList.listing(timeouts: :survived)
      |> SurvivorList.agent()
      |> Jason.encode!()
      |> Jason.decode!(objects: :ordered_objects)

    assert Enum.map(document.values, &elem(&1, 0)) ==
             ~w(format kind run_id group_by core_only counts groups page)

    assert document["kind"] == "survivors" and document["group_by"] == "file"

    # Core first: the timeout kill in grant.ex counts as a survivor under timeouts: :survived.
    assert [%{"key" => "lib/demo/grant.ex", "core" => true, "total" => 1}, client] =
             Enum.map(document["groups"], &Map.new(&1.values))

    assert client["key"] == "lib/demo/client.ex" and client["total"] == 2

    assert Map.new(document["counts"].values) ==
             %{"listed" => 3, "survived" => 1, "no_coverage" => 1, "timeout" => 1}

    assert Map.new(document["page"].values) == %{
             "page" => 1,
             "per_page" => 20,
             "pages" => 1,
             "total" => 3,
             "more" => 0,
             "past_end" => false,
             "next" => nil
           }
  end

  test "a page names the command for the next one; past the end says so" do
    run = Fixtures.run()
    first = agent(SurvivorList.listing(run, per_page: 1, group_by: :operator))

    assert first["page"]["more"] == 1 and first["page"]["pages"] == 2

    assert first["page"]["next"] ==
             "mix juggernaut.survivors --run #{run.id} --page 2 --per-page 1 " <>
               "--group-by operator --format agent"

    assert [%{"key" => "integer", "survivors" => [%{"id" => "Client.backoff/1:integer:0a91c3e"}]}] =
             first["groups"]

    last = SurvivorList.listing(run, per_page: 1, page: 2)
    assert agent(last)["page"]["next"] == nil

    past = SurvivorList.listing(run, per_page: 1, page: 5)
    assert agent(past)["page"]["past_end"] == true
    assert SurvivorList.human(past) =~ "page 5 is past the end, the last is --page 2"
  end

  test "--core-only keeps core survivors, and the next page keeps the filter" do
    run = Fixtures.run()
    assert agent(SurvivorList.listing(run, core_only: true))["groups"] == []

    listing = SurvivorList.listing(run, core_only: true, timeouts: :survived)
    assert [%{"key" => "lib/demo/grant.ex"}] = agent(listing)["groups"]

    id = "Grant.check/2:relational:4be1c09"
    two = %{run | results: Map.update!(run.results, id, &%{&1 | status: :survived})}
    paged = SurvivorList.listing(two, per_page: 1, core_only: true, timeouts: :survived)
    assert paged.page.total == 2
    assert paged.page.next =~ "--group-by file --core-only --format agent"
  end

  test "the human listing groups by module and says how many more" do
    run = Fixtures.run()
    text = SurvivorList.human(SurvivorList.listing(run, per_page: 1, group_by: :module))

    assert text =~ "Survivors of run #{run.id} (2, page 1 of 2, by module):"
    assert text =~ "Demo.Client (1)"
    assert text =~ "  Client.backoff/1:integer:0a91c3e  lib/demo/client.ex:106  integer"
    assert text =~ "1 more, see --page 2"

    empty = %{run | results: %{}}
    assert SurvivorList.human(SurvivorList.listing(empty, [])) == "No survivors in run #{run.id}."
  end
end
