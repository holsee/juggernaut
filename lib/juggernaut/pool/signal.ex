defmodule Juggernaut.Pool.Signal do
  @moduledoc """
  The signal a worker's VM died by (design notes §10.7, F6).

  A `:peer` whose VM is gone reports its port's exit status, `{:exit_status, status}`,
  and an Erlang port reports a process killed by signal N as 128 + N [M: `kill -KILL` 137,
  `-SEGV` 139, `erlang:halt(abort)` 134, `-TERM` 143]. A VM that exits on its own
  (`System.halt/1`, `:init.stop/0`, an atom table or memory abort) has a status of its
  own, below 128. A mutant that calls `System.halt/1` with 129 or more would read as a
  signal; no operator writes such a number.

  The worker's VM leaves SIGTERM to the OS (`Juggernaut.Peer.Boot`): the VM's own handler
  stops it cleanly, with status 0 [M], which no one could tell from `System.halt(0)`.

  Signals whose number is the same on Linux and macOS are named; the others are
  `"signal N"`. A fault (`fault?/1`) is one a process raises on itself (an illegal
  instruction, an abort, a bad float operation, a segmentation fault): the mutant's own
  doing. Any other came from outside the tests: the OOM killer, a CI timeout, `pkill`.
  """

  @names %{
    1 => "SIGHUP",
    2 => "SIGINT",
    3 => "SIGQUIT",
    4 => "SIGILL",
    5 => "SIGTRAP",
    6 => "SIGABRT",
    8 => "SIGFPE",
    9 => "SIGKILL",
    11 => "SIGSEGV",
    13 => "SIGPIPE",
    14 => "SIGALRM",
    15 => "SIGTERM"
  }

  @faults ["SIGILL", "SIGTRAP", "SIGABRT", "SIGFPE", "SIGSEGV"]

  @doc """
  The signal named in a dead peer's exit `reason` (`{:exit_status, status}`, alone or
  first in a call's exit), or `nil` when it did not die by a signal.
  """
  @spec of(term()) :: String.t() | nil
  def of({{:exit_status, status}, _call}), do: of({:exit_status, status})

  def of({:exit_status, status}) when is_integer(status) and status in 129..191,
    do: Map.get(@names, status - 128, "signal #{status - 128}")

  def of(_reason), do: nil

  @doc "Whether `signal` is a fault the VM raised on itself (see the module doc)."
  @spec fault?(String.t()) :: boolean()
  def fault?(signal), do: signal in @faults
end
