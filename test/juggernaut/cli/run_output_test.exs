defmodule Juggernaut.CLI.RunOutputTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.CLI.RunOutput
  alias Juggernaut.Fixtures

  defp finished(output, run) do
    {writes, _output} = RunOutput.handle(output, {:run_finished, run}, 41_230)
    writes
  end

  defp stderr(writes), do: IO.iodata_to_binary(for {:stderr, data} <- writes, do: data)

  describe "a run that ends with harness errors" do
    test "every machine format names them on stderr and keeps stdout for its document" do
      for format <- [:agent, :json, :markdown, :github] do
        writes = finished(RunOutput.new(format), Fixtures.harness_run())
        assert [{:stderr, _lines}] = writes
        assert stderr(writes) =~ "error: 1 mutant hit a harness error, so the run exits 3"
        assert stderr(writes) =~ "  Client.retry/2:integer:77ab012 at lib/demo/client.ex:122: "
        assert stderr(writes) =~ "survivors: 1 survived, 1 with no coverage"
      end
    end

    test "--stream writes the event on stdout and the lines on stderr" do
      writes = finished(RunOutput.new(:agent, stream: true), Fixtures.harness_run())
      assert [{:stdout, event}, {:stderr, _lines}] = writes
      assert IO.iodata_to_binary(event) =~ ~s("event":"run_finished")
      assert stderr(writes) =~ "error: 1 mutant hit a harness error"
    end

    test "a run without one writes nothing on stderr when it finishes" do
      assert [] = finished(RunOutput.new(:agent), Fixtures.run())
      assert [{:stdout, _event}] = finished(RunOutput.new(:agent, stream: true), Fixtures.run())
    end

    # HOL-195: what `--output` keeps must say what kind of exit 3 it was, as the stderr
    # line does, so a wrapper can tell a cause to fix from a retry, in any format.
    test "every format's document names their category and whether a retry can help" do
      for {format, retry} <- [
            human: "category: control; a retry will not help until the cause is fixed",
            agent: ~s("error":{"category":"control","retry":false),
            json: ~s("error":{"category":"control","retry":false),
            markdown: "category: control; a retry will not help until the cause is fixed",
            github: "category: control; a retry will not help until the cause is fixed"
          ] do
        document = RunOutput.new(format) |> RunOutput.document(Fixtures.harness_run(2))
        assert IO.iodata_to_binary(document) =~ retry, "#{format}"
      end
    end

    test "a document without harness errors names no category" do
      for format <- [:human, :markdown, :github] do
        document = RunOutput.new(format) |> RunOutput.document(Fixtures.run())
        refute IO.iodata_to_binary(document) =~ "category:", "#{format}"
      end
    end
  end

  test "every format, --stream too, names unproven mutants on stderr when the run ends" do
    run = Fixtures.unproven_run()

    for output <- [
          RunOutput.new(:agent, stream: true)
          | Enum.map([:agent, :json, :markdown, :github], &RunOutput.new/1)
        ] do
      writes = finished(output, run)
      assert stderr(writes) =~ "warning: 3 mutants are unproven"
      assert stderr(writes) =~ "  lib/demo/grant.ex (core): 2, such as: poison isolation stopped"
    end
  end

  test "--stream names a run's harness errors on stderr before its unproven mutants" do
    writes = finished(RunOutput.new(:agent, stream: true), Fixtures.harness_and_unproven_run())

    assert stderr(writes) =~
             ~r/\Aerror: 1 mutant hit a harness error.*\nwarning: 2 mutants are unproven/s
  end

  test "every format, --stream too, names invalid mutants on stderr after unproven ones" do
    run = Fixtures.unproven_and_invalid_run()

    for output <- [
          RunOutput.new(:agent, stream: true)
          | Enum.map([:human, :agent, :json, :markdown, :github], &RunOutput.new/1)
        ] do
      assert stderr(finished(output, run)) =~
               ~r"\Awarning: 3 mutants are unproven.*\nwarning: 1 invalid mutant was dropped: .*:\n  Client.retry/2:integer:90000c9 at lib/demo/client.ex:122 integer: compile error: "s
    end
  end
end
