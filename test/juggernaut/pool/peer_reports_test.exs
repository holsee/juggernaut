defmodule Juggernaut.Pool.PeerReportsTest do
  # Installs a primary logger filter in this VM.
  use Juggernaut.UnitCase, async: false

  # It starts a real :peer node, which in a mutation worker died early on a loaded host for
  # a cause not yet found (HOL-163): left out of Juggernaut's own mutation runs
  # (test_helper.exs), it still runs in `mix test`.
  @moduletag :harness

  import ExUnit.CaptureLog

  alias Juggernaut.Pool.PeerReports

  defp report(state), do: %{msg: {:report, %{label: {:gen_server, :terminate}, state: state}}}

  test "filter/2 drops a :peer process's termination report and passes everything else" do
    assert PeerReports.filter(report({:peer_state, %{}, :nonode@nohost}), nil) == :stop
    assert PeerReports.filter(report(%{counter: 1}), nil) == :ignore
    assert PeerReports.filter(report({}), nil) == :ignore
    assert PeerReports.filter(%{msg: {:string, ~c"hello"}}, nil) == :ignore
  end

  test "once installed, a peer killed with its worker logs no report of its state" do
    assert PeerReports.install() == :ok
    assert PeerReports.install() == :ok
    test = self()

    log =
      capture_log(fn ->
        # A worker killed while the pool stops: its linked peer gets {:EXIT, worker, :killed}.
        owner =
          spawn(fn ->
            # Trapping exits, the owner outlives a peer that dies before it is killed (they
            # are linked), so the test is told why: the kill below is untrappable.
            Process.flag(:trap_exit, true)
            {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, peer_down: :crash})
            send(test, {:peer, peer})

            receive do
              {:EXIT, ^peer, reason} -> send(test, {:early_down, reason})
            end

            Process.sleep(:infinity)
          end)

        assert_receive {:peer, peer}, 30_000
        ref = Process.monitor(peer)

        # A peer already gone (`:noproc` at once) died on its own: the owner, still alive,
        # says why. The scenario is a peer killed with its worker, so that is a failure.
        receive do
          {:DOWN, ^ref, :process, ^peer, :noproc} ->
            assert_receive {:early_down, reason}, 5_000
            flunk("the peer died before its worker was killed: #{inspect(reason)}")
        after
          0 -> :ok
        end

        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^ref, :process, ^peer, :killed}, 30_000
      end)

    refute log =~ "peer_state"
    refute log =~ "terminating"
  end
end
