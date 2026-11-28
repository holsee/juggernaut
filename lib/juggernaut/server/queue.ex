defmodule Juggernaut.Server.Queue do
  @moduledoc """
  The server's job queue (design notes §12): first in, first out, one job running at a
  time. Pure: the server keeps it in its state.

  A job is any term with a `client` (the pid its output goes to). `position/2` is the
  number of jobs ahead of a client's: 0 while it runs.
  """

  defstruct running: nil, waiting: nil

  @type job :: %{required(:client) => pid(), optional(atom()) => term()}
  @type t :: %__MODULE__{running: job() | nil, waiting: :queue.queue(job())}

  @doc "An empty queue."
  @spec new() :: t()
  def new, do: %__MODULE__{waiting: :queue.new()}

  @doc "Adds `job` at the end; returns its position (jobs ahead of it, the running one included)."
  @spec push(t(), job()) :: {non_neg_integer(), t()}
  def push(%__MODULE__{} = queue, job) do
    ahead = :queue.len(queue.waiting) + if(queue.running, do: 1, else: 0)
    {ahead, %{queue | waiting: :queue.in(job, queue.waiting)}}
  end

  @doc "Takes the next job to run when none is running: `{job, queue}` or `:none`."
  @spec next(t()) :: {job(), t()} | :none
  def next(%__MODULE__{running: nil} = queue) do
    case :queue.out(queue.waiting) do
      {{:value, job}, waiting} -> {job, %{queue | running: job, waiting: waiting}}
      {:empty, _waiting} -> :none
    end
  end

  def next(%__MODULE__{}), do: :none

  @doc "Marks the running job done."
  @spec done(t()) :: t()
  def done(%__MODULE__{} = queue), do: %{queue | running: nil}

  @doc "Drops the waiting jobs of `client` (it went away)."
  @spec drop(t(), pid()) :: t()
  def drop(%__MODULE__{} = queue, client),
    do: %{queue | waiting: :queue.filter(&(&1.client != client), queue.waiting)}

  @doc "The waiting jobs with their positions, in order (the first is 1 when one runs)."
  @spec positions(t()) :: [{job(), pos_integer()}]
  def positions(%__MODULE__{} = queue) do
    offset = if queue.running, do: 1, else: 0
    queue.waiting |> :queue.to_list() |> Enum.with_index(offset)
  end

  @doc "Whether nothing runs and nothing waits."
  @spec idle?(t()) :: boolean()
  def idle?(%__MODULE__{running: nil, waiting: waiting}), do: :queue.is_empty(waiting)
  def idle?(%__MODULE__{}), do: false

  @doc "The number of waiting jobs."
  @spec waiting(t()) :: non_neg_integer()
  def waiting(%__MODULE__{waiting: waiting}), do: :queue.len(waiting)
end
