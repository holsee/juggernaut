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
  end
end
