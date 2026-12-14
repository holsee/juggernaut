defmodule Juggernaut.Acceptance.ColdStartWorkersTest do
  @moduledoc """
  Code that sets itself up on first use (HOL-473), with several workers where only one
  pays that cost before the mutants run (the reviewer's `workers.sh`). The probe and the
  baseline split the tests between the workers: `PlainLib.AaaTest` alone calls
  `PlainLib.Slow`, so one worker does its two 250 ms steps and the others finish jobs
  without them, and count as warm. `PlainLib.CalcTest` calls `Slow` too, so on any other
  worker it times out (400 ms per test) the first time it runs there.

  `Calc.big?/1` leaves 11 unchecked: `10` → `11` survives, and every other mutant of
  `Calc` and `Other` is killed by an assertion. Before the rework (a8c6190) the survivor
  was scored killed by timeout on such a worker, and the release lane and the gate
  without the cache passed (exit 0; with the cache it was `unproven`). Now a kill that
  rests only on a timeout runs again where its tests have just passed with no mutant, and
  it survives: exit 1, in each of the three.

  The size is in the project's config: `--workers` only lowers it, and the default rests
  on the host's cores. With fewer workers the survivor can meet a worker that has done the
  set-up, and the old code scores it right by luck.
  """
  use Juggernaut.IntegrationCase, async: false

  @moduletag :e2e

  alias Juggernaut.Acceptance
  alias Juggernaut.FixtureProject

  @moduletag timeout: 900_000
  @moduletag capture_log: true

  @slow ~S"""
  defmodule PlainLib.Slow do
    # Sets itself up on first use, one step at a time; each step is kept. Its keys are
    # strings, as a library's are: not the project's, so a worker keeps them between jobs.
    def ping do
      for step <- 1..2 do
        key = "slow library step #{step}"
        :persistent_term.get(key, nil) || (Process.sleep(250); :persistent_term.put(key, :done))
      end

      :pong
    end
  end
  """

  @calc """
  defmodule PlainLib.Calc do
    def big?(x), do: x > 10
  end
  """

  @other """
  defmodule PlainLib.Other do
  #{for i <- 0..7, do: "  def f#{i}(x), do: x + 1\n"}end
  """

  @calc_test """
  defmodule PlainLib.CalcTest do
    use ExUnit.Case

    # 11 is not checked: only `10` -> `11` survives.
    test "big?" do
      assert PlainLib.Slow.ping() == :pong
      assert PlainLib.Calc.big?(20)
      refute PlainLib.Calc.big?(10)
    end
  end
  """

  @aaa_test """
  defmodule PlainLib.AaaTest do
    use ExUnit.Case

    test "a" do
      assert PlainLib.Slow.ping() == :pong
      assert PlainLib.Other.f0(3) == 4
    end
  end
  """

  defp other_test(i),
    do: """
    defmodule PlainLib.B#{i}Test do
      use ExUnit.Case

      test "b", do: assert(PlainLib.Other.f#{i}(3) == 4)
    end
    """

  setup_all do
    root = FixtureProject.copy!("plain_lib", "acceptance_cold_start_workers")
    File.rm_rf!(Path.join(root, "lib/plain_lib"))
    File.rm_rf!(Path.join(root, "test/plain_lib"))

    files =
      [
        {"lib/plain_lib/slow.ex", @slow},
        {"lib/plain_lib/calc.ex", @calc},
        {"lib/plain_lib/other.ex", @other},
        {"test/plain_lib/calc_test.exs", @calc_test},
        {"test/plain_lib/aaa_test.exs", @aaa_test},
        {".juggernaut.exs",
         """
         [
           core: ["lib/plain_lib/calc.ex", "lib/plain_lib/other.ex"],
           workers: 8,
           timeout: [min_ms: 400],
           env: [{"MIX_TEST_PARTITION", "${MIX_TEST_PARTITION}_jg{worker}"}]
         ]
         """}
      ] ++ for(i <- 1..7, do: {"test/plain_lib/b#{i}_test.exs", other_test(i)})

    for {path, source} <- files do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), source)
    end

    FixtureProject.commit!(root)
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    ctx = Acceptance.ctx(root)

    argv =
      ~w(--files lib/plain_lib/calc.ex --files lib/plain_lib/other.ex --workers 8) ++
        ~w(--no-server --format agent)

    fresh = fn extra ->
      File.rm_rf!(Path.join(root, "_build/juggernaut/coverage"))
      Acceptance.run(Mix.Tasks.Juggernaut, argv ++ extra, ctx)
    end

    %{
      release: fresh.(~w(--lane release)),
      gate: fresh.([]),
      no_cache: fresh.(~w(--no-cache))
    }
  end

  defp summary(outcome) do
    document = Acceptance.json(outcome)

    survived =
      for %{"status" => "survived", "file" => file, "operator" => operator} <-
            document["survivors"],
          do: {file, operator}

    {elem(outcome, 0), document["summary"], survived}
  end

  for run <- [:release, :gate, :no_cache] do
    test "#{run}: the one survivor survives on any worker, and the run fails", context do
      assert {1, summary, [{"lib/plain_lib/calc.ex", "integer"}]} =
               summary(context[unquote(run)])

      assert summary["verdict"] == "fail"
      assert %{"survived" => 1, "timeout" => 0, "unproven" => 0} = summary["counts"]
    end
  end
end
