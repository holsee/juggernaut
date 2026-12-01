defmodule Juggernaut.Peer.TestOutputTest do
  use Juggernaut.UnitCase, async: true

  # Drives the worker-side harness (switch, recorder, snapshot) that a mutation worker
  # runs on: left out of Juggernaut's own mutation runs (test_helper.exs).
  @moduletag :harness

  alias Juggernaut.Peer.TestOutput

  @test {Demo.Test, :"test a"}

  setup do
    {:ok, original} = StringIO.open("")
    {:ok, device} = TestOutput.start(original)
    on_exit(fn -> TestOutput.stop(device) end)
    %{device: device, original: original}
  end

  # Runs `fun` in a process labelled as the test ExUnit runs, with `device` as its group
  # leader, and waits for it.
  defp as_test(device, label, fun) do
    task =
      Task.async(fn ->
        :proc_lib.set_label(label)
        Process.group_leader(self(), device)
        fun.()
      end)

    Task.await(task)
  end

  test "keeps what a test writes, and passes everything on unchanged", context do
    as_test(context.device, @test, fn ->
      IO.puts("fatal: not a git repository")
      IO.write(:stdio, ["more", ?\n])
    end)

    assert TestOutput.take(context.device, @test) == "fatal: not a git repository\nmore\n"
    assert StringIO.contents(context.original) == {"", "fatal: not a git repository\nmore\n"}
  end

  test "a process the test starts writes for the test", context do
    as_test(context.device, @test, fn ->
      fn -> IO.puts("from a task") end |> Task.async() |> Task.await()
    end)

    assert TestOutput.take(context.device, @test) == "from a task\n"
  end

  test "taking a test's output empties it; a test that wrote nothing has none", context do
    as_test(context.device, @test, fn -> IO.puts("once") end)
    assert TestOutput.take(context.device, @test) == "once\n"
    assert TestOutput.take(context.device, @test) == nil
    assert TestOutput.take(context.device, {Demo.Test, :"test b"}) == nil
  end

  test "output no test wrote is passed on and kept for none", context do
    as_test(context.device, nil, fn -> IO.puts("from the runner") end)
    assert StringIO.contents(context.original) == {"", "from the runner\n"}
    assert TestOutput.take(context.device, @test) == nil
  end

  test "keeps the last 4 000 bytes, and says what it dropped", context do
    as_test(context.device, @test, fn ->
      IO.write(String.duplicate("a", 3_000))
      IO.write(String.duplicate("é", 1_000) <> "the end")
    end)

    output = TestOutput.take(context.device, @test)
    assert output =~ ~r/\A\[\d+ earlier bytes cut\]\n/
    assert String.ends_with?(output, "the end")
    assert String.valid?(output)
    [_marker, kept] = String.split(output, "\n", parts: 2)
    assert byte_size(kept) <= 4_000
  end

  test "other requests go to the original device", context do
    as_test(context.device, @test, fn ->
      assert :io.getopts() == :io.getopts(context.original)
    end)
  end
end
