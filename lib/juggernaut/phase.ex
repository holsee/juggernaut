defmodule Juggernaut.Phase do
  @moduledoc """
  One timed phase of a run (design notes §10.1, §15). `started_ms` is milliseconds since
  the run started.
  """

  @enforce_keys [:name, :started_ms, :duration_ms]
  defstruct [:name, :started_ms, :duration_ms]

  @names [
    :prepare,
    :config,
    :plan,
    :mutate,
    :sync,
    :compile,
    :pool_boot,
    :probe,
    :mutants,
    :boot_lane,
    :cache,
    :report
  ]

  @type name ::
          :prepare
          | :config
          | :plan
          | :mutate
          | :sync
          | :compile
          | :pool_boot
          | :probe
          | :mutants
          | :boot_lane
          | :cache
          | :report

  @type t :: %__MODULE__{
          name: name(),
          started_ms: non_neg_integer(),
          duration_ms: non_neg_integer()
        }

  @doc "The phase names, in run order."
  @spec names() :: [name()]
  def names, do: @names
end
