defmodule Juggernaut.Peer.TestOutput do
  @moduledoc """
  What each test of a job wrote itself (design notes §10.5): an IO device that is the job
  process's group leader while ExUnit runs, so the processes ExUnit starts inherit it.

  Every request is passed on to the device it replaced, unchanged, and answered with that
  device's reply, so a job's output goes where it went before. The characters a test
  writes are also kept for that test: a process ExUnit runs a test in carries the test as
  its label (`:proc_lib.get_label/1`, `{module, name}`), and a process it starts finds the
  test through its `$callers`. `take/2` returns a test's output and forgets it;
  `Juggernaut.Peer.Formatter` takes each finished test's and keeps it with a failure. A
  test's output is bounded: the last 4 000 bytes are kept, after a line that says how
  many earlier bytes were cut.

  Output that does not go through the group leader is not seen: what a port or an OS
  command writes to its own stderr (`System.cmd/3` without `stderr_to_stdout: true`), and
  Logger's output (ExUnit's `capture_log` keeps that).

  This module runs inside workers and is never mutated.
  """

  use GenServer

  @limit 4_000

  @doc "A device that passes every request on to `original`."
  @spec start(pid() | atom()) :: GenServer.on_start()
  def start(original), do: GenServer.start(__MODULE__, original)

  @doc "Stops the device."
  @spec stop(pid()) :: :ok
  def stop(device), do: GenServer.stop(device)

  @doc "What the test `id` wrote since the last take, or `nil`; it is then forgotten."
  @spec take(pid(), {module(), atom()}) :: String.t() | nil
  def take(device, id), do: GenServer.call(device, {:take, id})

  @impl GenServer
  def init(original), do: {:ok, %{original: original, tests: %{}}}

  @impl GenServer
  def handle_call({:take, id}, _from, state) do
    {kept, tests} = Map.pop(state.tests, id)
    {:reply, kept && text(kept), %{state | tests: tests}}
  end

  @impl GenServer
  def handle_info({:io_request, from, reply_as, request}, state) do
    # The writer is known only while it waits for the reply: it may exit right after.
    state = keep(state, test_of(from), chars(request))
    send(from, {:io_reply, reply_as, :io.request(state.original, request)})
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The characters a request writes, as UTF-8; nothing for a request that writes none.
  defp chars({:put_chars, encoding, chars}), do: to_binary(chars, encoding)
  defp chars({:put_chars, chars}), do: to_binary(chars, :latin1)

  defp chars({:put_chars, encoding, module, function, args}),
    do: to_binary(apply(module, function, args), encoding)

  defp chars({:requests, requests}), do: Enum.map_join(requests, &chars/1)
  defp chars(_request), do: ""

  defp to_binary(chars, encoding) do
    case :unicode.characters_to_binary(chars, encoding) do
      binary when is_binary(binary) -> binary
      _invalid -> ""
    end
  rescue
    _not_chars -> ""
  end

  defp keep(state, nil, _chars), do: state
  defp keep(state, _test, ""), do: state

  defp keep(state, test, chars) do
    {cut, kept} = Map.get(state.tests, test, {0, ""})
    kept = kept <> chars
    over = max(byte_size(kept) - @limit, 0)
    kept = binary_part(kept, over, byte_size(kept) - over)
    %{state | tests: Map.put(state.tests, test, {cut + over, kept})}
  end

  # A cut may split a character: the bytes before the first whole one are dropped.
  defp text({0, kept}), do: kept

  defp text({cut, kept}) do
    whole = kept |> String.chunk(:valid) |> Enum.drop_while(&(not String.valid?(&1)))
    "[#{cut + byte_size(kept) - IO.iodata_length(whole)} earlier bytes cut]\n" <> Enum.join(whole)
  end

  # The test a process writes for: its own label, else that of the nearest of its callers.
  defp test_of(pid) do
    Enum.find_value([pid | callers(pid)], &label/1)
  end

  defp label(pid) do
    case :proc_lib.get_label(pid) do
      {module, name} = test when is_atom(module) and is_atom(name) -> test
      _none -> nil
    end
  end

  defp callers(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> Keyword.get(dictionary, :"$callers", [])
      nil -> []
    end
  end
end
