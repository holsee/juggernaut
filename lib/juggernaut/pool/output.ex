defmodule Juggernaut.Pool.Output do
  @moduledoc """
  An IO device that keeps only the end of what is written to it.

  A worker sets it as the group leader of the process that starts its `:peer`: over a
  `:standard_io` connection the peer relays all its output (tests, the app, Logger) as IO
  requests to that group leader (`docs/dependencies/peer.md`), so none of it reaches the
  controller's stdout, which carries only Juggernaut's formats. The last `limit` bytes
  are kept for error messages (a failed boot shows what the peer printed). Reads answer
  `:eof`; `getopts` reports a unicode binary device, as the `elixir` application asks.
  """

  use GenServer

  @default_limit 65_536

  @doc "Starts a device linked to the caller, keeping the last `limit` bytes."
  @spec start_link(pos_integer()) :: GenServer.on_start()
  def start_link(limit \\ @default_limit), do: GenServer.start_link(__MODULE__, limit)

  @doc "The kept end of the output."
  @spec tail(pid()) :: String.t()
  def tail(device), do: GenServer.call(device, :tail)

  @doc "Forgets what was kept."
  @spec clear(pid()) :: :ok
  def clear(device), do: GenServer.call(device, :clear)

  @impl GenServer
  def init(limit), do: {:ok, %{limit: limit, kept: ""}}

  @impl GenServer
  def handle_call(:tail, _from, state), do: {:reply, state.kept, state}
  def handle_call(:clear, _from, state), do: {:reply, :ok, %{state | kept: ""}}

  @impl GenServer
  def handle_info({:io_request, from, reply_as, request}, state) do
    {reply, state} = request(request, state)
    send(from, {:io_reply, reply_as, reply})
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @doc false
  @spec request(term(), map()) :: {term(), map()}
  def request({:put_chars, _encoding, chars}, state), do: {:ok, keep(state, chars)}

  def request({:put_chars, encoding, module, fun, args}, state),
    do: request({:put_chars, encoding, apply(module, fun, args)}, state)

  def request({:put_chars, chars}, state), do: request({:put_chars, :unicode, chars}, state)
  def request({:requests, requests}, state), do: Enum.reduce(requests, {:ok, state}, &each/2)
  def request(:getopts, state), do: {[binary: true, encoding: :unicode], state}
  def request({:setopts, _opts}, state), do: {:ok, state}
  def request({:get_geometry, _kind}, state), do: {{:error, :enotsup}, state}
  def request(_read, state), do: {:eof, state}

  defp each(request, {_reply, state}), do: request(request, state)

  defp keep(state, chars) do
    kept = state.kept <> IO.chardata_to_string(chars)
    over = byte_size(kept) - state.limit
    %{state | kept: if(over > 0, do: trim(kept, over, state.limit), else: kept)}
  rescue
    _not_chardata -> state
  end

  # A cut can split a character; what is left of it is replaced, so the tail is valid.
  defp trim(kept, over, limit), do: kept |> binary_part(over, limit) |> String.replace_invalid()
end
