defmodule Juggernaut.Acceptance.FailedRunTest do
  @moduledoc """
  A run that ends in an infrastructure error (exit 3) says why and is still recorded:
  `plain_lib` with a test that passes in a git checkout but fails in the sandbox, which
  has no `.git` (it reads the commit with `git rev-parse`), so the coverage probe stops
  the run. The run uses `--format json --output PATH`, as a CI gate does: the error names
  the failing test and its failure on stderr as well as in the JSON document on stdout
  and in the `--output` file.
  Its history line and run file carry the error and the phases it got through, so
  `profile` and `report` can show where its time went.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject
  alias Juggernaut.Store
  alias Juggernaut.Store.History

  @moduletag timeout: 600_000
  @moduletag capture_log: true

  @test_file "test/plain_lib/git_checkout_test.exs"

  setup_all do
    root = FixtureProject.copy!("plain_lib", "acceptance_failed_run")

    # The ceiling keeps git from finding a repository above the directory the test runs
    # in, as a mount boundary does in the dev image.
    File.write!(Path.join(root, @test_file), """
    defmodule PlainLib.GitCheckoutTest do
      use ExUnit.Case

      test "reads the commit it runs at" do
        env = [{"GIT_CEILING_DIRECTORIES", Path.dirname(File.cwd!())}]
        assert {_sha, 0} = System.cmd("git", ~w(rev-parse --verify HEAD), stderr_to_stdout: true, env: env)
      end
    end
    """)

    File.write!(Path.join(root, ".juggernaut.exs"), """
    [
      core: ["lib/plain_lib/core.ex"],
      env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}]
    ]
    """)

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    ctx = Acceptance.ctx(root)
    output = Path.join(root, "mutation.json")
    argv = ~w(--full --workers 1 --no-server --no-cache --format json --output) ++ [output]
    run = Acceptance.run(Mix.Tasks.Juggernaut, argv, ctx)
    profile = Acceptance.run(Mix.Tasks.Juggernaut.Profile, ~w(--format json), ctx)
    %{root: root, run: run, output: output, profile: profile}
  end

  test "the run exits 3 and says on stderr which test failed the probe, and why", context do
    assert {3, _out, err} = context.run
    assert [error] = Enum.filter(err, &String.starts_with?(&1, "error: "))
    assert error =~ "the coverage probe failed on #{@test_file}"
    assert error =~ ~s(PlainLib.GitCheckoutTest, :"test reads the commit it runs at")
    assert error =~ "not a git repository"
    assert Enum.any?(err, &(&1 =~ ~r/^hint: .*sandbox.*without \.git/))
  end

  test "stdout holds one error document naming the test and its failure", context do
    assert {3, [json], _err} = context.run
    assert %{"kind" => "error", "exit_code" => 3, "error" => error} = Jason.decode!(json)
    assert %{"type" => "infrastructure", "phase" => "probe", "reason" => "tests_failed"} = error
    assert error["file"] == @test_file
    assert error["tests"] == [~s({PlainLib.GitCheckoutTest, :"test reads the commit it runs at"})]
    assert [%{"test" => _test, "message" => message}] = error["failures"]
    assert message =~ "not a git repository"
    assert error["hint"] =~ "sandbox"
  end

  test "--output holds the same error document, so a gate that reads the file sees why",
       context do
    assert {3, [json], _err} = context.run
    assert File.read!(context.output) == json <> "\n"
  end

  test "its history line says why and how far it got", context do
    assert [record] = History.read(Store.root(context.root)).records
    assert record["verdict"] == "error"
    assert record["exit_code"] == 3
    assert record["error"] =~ "the coverage probe failed"

    names = Enum.map(record["phases"], & &1["name"])
    assert Enum.take(names, 6) == ["prepare", "plan", "mutate", "compile", "pool_boot", "probe"]
  end

  test "profile reads the failed run's phases", context do
    assert {0, [json], _err} = context.profile
    profile = Jason.decode!(json)
    assert profile["run_id"] =~ ~r/\A\d{8}T\d{6}Z-[0-9a-f]{4}\z/
    assert Enum.any?(profile["phases"], &(&1["name"] == "probe"))
  end
end
