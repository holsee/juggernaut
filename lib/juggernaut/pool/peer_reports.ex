defmodule Juggernaut.Pool.PeerReports do
  @moduledoc """
  A primary `:logger` filter in the controller that drops the termination reports of
  `:peer` control processes.

  A worker's peer runs with `peer_down: :crash` (`docs/dependencies/peer.md`), so a peer
  that dies, or one whose worker is killed while the pool stops (a worker busy booting
  again does not answer its shutdown in time), logs a GenServer termination report with
  the whole `:peer` state: its command line, its environment, its port. The worker
  already records why its peer went (a recycle with its reason, a job's `:down` status,
  a boot error), so the report only buries a run's own error under a page of state.

  `install/0` adds the filter once (adding it again is a no-op). Every other log event
  passes untouched.
  """

  @filter_id :juggernaut_peer_reports

  @doc "Adds the filter to the controller's primary `:logger` config, once."
  @spec install() :: :ok
  def install do
    case :logger.add_primary_filter(@filter_id, {&__MODULE__.filter/2, nil}) do
      :ok -> :ok
      {:error, {:already_exist, @filter_id}} -> :ok
    end
  end

  @doc """
  The filter: `:stop` for the termination report of a process whose state is a `:peer`
  control process's, `:ignore` (pass on) for anything else.
  """
  @spec filter(:logger.log_event(), term()) :: :logger.filter_return()
  def filter(%{msg: {:report, %{label: {:gen_server, :terminate}, state: state}}}, _extra)
      when is_tuple(state) and tuple_size(state) > 0 and elem(state, 0) == :peer_state,
      do: :stop

  def filter(_event, _extra), do: :ignore
end
