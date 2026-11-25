defmodule Juggernaut.Pool.PeerReportsTest do
  # Installs a primary logger filter in this VM.
  use Juggernaut.UnitCase, async: false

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
            {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, peer_down: :crash})
            send(test, {:peer, peer})
            Process.sleep(:infinity)
          end)

        assert_receive {:peer, peer}, 30_000
        ref = Process.monitor(peer)
        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^ref, :process, ^peer, :killed}, 30_000
      end)

    refute log =~ "peer_state"
    refute log =~ "terminating"
  end
end
