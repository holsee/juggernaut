defmodule Juggernaut.View.GithubTest do
  use Juggernaut.UnitCase, async: true

  import Juggernaut.Golden

  alias Juggernaut.Fixtures
  alias Juggernaut.Summary
  alias Juggernaut.View.Github

  defp run(opts \\ []), do: Fixtures.run(Keyword.merge([version: "0.0.0-test"], opts))

  defp lines(run, opts \\ []) do
    run |> Github.render(opts) |> IO.iodata_to_binary() |> String.split("\n", trim: true)
  end

  test "matches the golden annotations" do
    assert_golden("github.txt", Github.render(run(), ansi: true))
  end

  test "one annotation line per survivor, then the verdict, then each integration-only kill and new ignore" do
    [backoff, retry, verdict, integration, ignore] = lines(run())

    assert backoff ==
             "::error file=lib/demo/client.ex,line=106,col=5," <>
               "title=Survived mutant Client.backoff/1%3Ainteger%3A0a91c3e::" <>
               "integer:pred: @@ -106 +106 @@%0A-10%0A+9%0Atests ran: test/demo/client_test.exs:88"

    assert retry =~
             "::error file=lib/demo/client.ex,line=120,col=5,title=Mutant without coverage "

    assert retry =~ "no test executes this code"
    assert verdict =~ "::error title=Juggernaut gate%3A incomplete::run 20261123T150102Z-7f3a"
    assert verdict =~ "%0AVerdict   INCOMPLETE  exit 1%0A"
    refute verdict =~ "\e"

    assert integration =~
             "::notice file=lib/demo/grant.ex,line=41,col=5," <>
               "title=Killed only by integration Grant.check/2%3Arelational%3A4be1c09::"

    assert integration =~ "every unit test passed with this mutant on; killed by "

    # HOL-597
    assert ignore ==
             "::notice file=lib/demo/client.ex,line=130,title=New ignore comment::" <>
               "mutare:ignore[string] log text%0A" <>
               "the mutants it covers are not tested: check the reason"
  end

  test "survivors outside core and failing files are warnings; a pass is a notice" do
    pass = %Summary{verdict: :pass, exit_code: 0}
    [backoff, _retry, verdict, _integration] = lines(run(summary: pass))
    assert backoff =~ "::warning file=lib/demo/client.ex"
    assert verdict =~ "::notice title=Juggernaut gate%3A pass::"
  end

  test "core survivors and a failed per-run threshold are errors" do
    per_run = %Summary{
      verdict: :fail,
      exit_code: 1,
      failures: [%{rule: :changed, file: nil, score: 50.0, threshold: 80}]
    }

    [timeout | rest] = lines(run(summary: per_run), timeouts: :survived)

    assert timeout =~
             "::error file=lib/demo/grant.ex,line=44,col=5,title=Timeout scored as survived Grant.check/2"

    assert Enum.all?(Enum.drop(rest, -2), &String.starts_with?(&1, "::error "))

    assert Enum.at(lines(run(summary: nil)), -2) =~
             "::error title=Juggernaut gate%3A no verdict::"
  end

  test "escapes messages and properties as the Actions toolkit does" do
    assert Github.escape_data("50% done\r\nnext") == "50%25 done%0D%0Anext"
    assert Github.escape_property("a:b,c%\n") == "a%3Ab%2Cc%25%0A"
    assert Github.escape_property(41) == "41"
  end

  test "a diff without a trailing newline is still separated from the tests" do
    run = run()

    mutants =
      Enum.map(run.mutants, fn
        %{id: "Client.backoff/1:integer:0a91c3e"} = m -> %{m | diff: "@@ -1 +1 @@\n-a\n+b"}
        m -> m
      end)

    assert hd(lines(%{run | mutants: mutants})) =~
             "::integer:pred: @@ -1 +1 @@%0A-a%0A+b%0Atests ran: test/demo/client_test.exs:88"
  end

  test "a family without a variant" do
    run = run()

    mutants =
      Enum.map(run.mutants, fn
        %{id: "Client.backoff/1:integer:0a91c3e"} = m -> %{m | variant: nil}
        m -> m
      end)

    assert hd(lines(%{run | mutants: mutants})) =~ "::integer: @@"
  end
end
