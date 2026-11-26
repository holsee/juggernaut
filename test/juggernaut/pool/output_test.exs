defmodule Juggernaut.Pool.OutputTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Pool.Output

  test "keeps what is written, through the IO protocol" do
    device = start_supervised!({Output, 1_000})
    IO.write(device, "one ")
    IO.puts(device, ["two", ?\s, "three"])
    IO.binwrite(device, "four")
    assert Output.tail(device) == "one two three\nfour"

    Output.clear(device)
    assert Output.tail(device) == ""
  end

  test "keeps only the last bytes, as valid UTF-8" do
    device = start_supervised!({Output, 5})
    IO.write(device, "abcdefgh")
    assert Output.tail(device) == "defgh"

    IO.write(device, "xyz€")
    tail = Output.tail(device)
    assert String.valid?(tail)
    assert String.ends_with?(tail, "€")
    assert byte_size(tail) <= 6
  end

  test "answers the options the elixir application asks for, and :eof to reads" do
    device = start_supervised!(Output)
    assert :io.getopts(device) == [binary: true, encoding: :unicode]
    assert :io.setopts(device, binary: true) == :ok
    assert IO.read(device, :eof) == :eof
    assert IO.gets(device, "prompt") == :eof
  end

  test "request/2 handles each put_chars form and batched requests" do
    state = %{limit: 100, kept: ""}
    assert {:ok, %{kept: "a"}} = Output.request({:put_chars, :unicode, "a"}, state)
    assert {:ok, %{kept: "b"}} = Output.request({:put_chars, "b"}, state)

    assert {:ok, %{kept: "1,2"}} =
             Output.request({:put_chars, :unicode, Enum, :join, [[1, 2], ","]}, state)

    batch = {:requests, [{:put_chars, :unicode, "x"}, {:put_chars, :unicode, "y"}]}
    assert {:ok, %{kept: "xy"}} = Output.request(batch, state)
    assert {{:error, :enotsup}, ^state} = Output.request({:get_geometry, :columns}, state)
    # Bytes that are not chardata are dropped, never raised.
    assert {:ok, ^state} = Output.request({:put_chars, :unicode, [:not_chardata]}, state)
  end
end
