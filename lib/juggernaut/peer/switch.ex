defmodule Juggernaut.Peer.Switch do
  @moduledoc """
  The runtime switch that compiled metamutants read (design notes §10.3).

  One `:persistent_term` key, `:juggernaut_active`, holds a small integer:

    * `0` (or unset): every mutant is off and the code behaves as written;
    * a positive switch: exactly that mutant is on;
    * `-1` (`probe/0`): every mutant is off and each site that runs records a hit.

  Every site of a metamutant calls `site/2` with its first switch and the number of
  mutants it holds, and branches on the answer: `0` runs the original code, `i` runs the
  site's `i`th mutant. Switches of one site are consecutive, so the call needs no map.

  A probe hit is handed to `Juggernaut.Peer.Recorder.hit/1` with the site's first
  switch, which records which test it is owed to. Without the recorder's table a probe
  hit is dropped, so a metamutant never fails because recording is off. Updating the key
  costs well under a millisecond at the
  process counts of a large Phoenix app (`docs/dependencies/code-loading.md`): set it once
  per job, never per test.

  This module runs inside workers and is never mutated.
  """

  alias Juggernaut.Peer.Recorder

  @key :juggernaut_active
  @probe -1

  @doc "The `:persistent_term` key holding the active switch."
  @spec key() :: atom()
  def key, do: @key

  @doc "The switch value that turns probe recording on (and every mutant off)."
  @spec probe() :: integer()
  def probe, do: @probe

  @doc "Sets the active switch: `0` for none, a mutant's switch, or `probe/0`."
  @spec set(integer()) :: :ok
  def set(switch) when is_integer(switch), do: :persistent_term.put(@key, switch)

  @doc "The active switch (`0` when none was set)."
  @spec active() :: integer()
  def active, do: :persistent_term.get(@key, 0)

  @doc """
  Which branch the site whose switches are `first..first + count - 1` takes: `0` for the
  original code, `i` (1-based) for its `i`th mutant. In probe mode the site's hit is
  recorded and the original code runs.
  """
  @spec site(pos_integer(), pos_integer()) :: non_neg_integer()
  def site(first, count) do
    case :persistent_term.get(@key, 0) do
      0 -> 0
      @probe -> record(first)
      active when active >= first and active < first + count -> active - first + 1
      _other -> 0
    end
  end

  defp record(first) do
    Recorder.hit(first)
    0
  end
end
