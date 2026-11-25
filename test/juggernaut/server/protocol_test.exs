defmodule Juggernaut.Server.ProtocolTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Server.Protocol

  @token "s3cret-token"

  defp frame(kind, token, fields \\ %{}),
    do: kind |> Protocol.request(token, fields) |> IO.iodata_to_binary()

  test "a request round-trips with its argv and environment" do
    binary = frame("run", @token, %{"argv" => ["--full"], "env" => %{"JUGGERNAUT_ACTOR" => "a"}})

    assert {:ok, %{request: "run", argv: ["--full"], env: %{"JUGGERNAUT_ACTOR" => "a"}}} =
             Protocol.decode_request(binary, @token)
  end

  test "a wrong or missing token, another version or an unknown request is refused" do
    assert Protocol.decode_request(frame("run", "other-token!"), @token) ==
             {:error, "invalid token"}

    assert Protocol.decode_request(~s({"v":1,"request":"run"}), @token) ==
             {:error, "invalid token"}

    assert Protocol.decode_request(~s({"v":2,"token":"#{@token}","request":"run"}), @token) ==
             {:error, "unsupported protocol version"}

    assert Protocol.decode_request(~s({"v":1,"token":"#{@token}","request":"rm"}), @token) ==
             {:error, "unknown request"}
  end

  test "a frame that is not a JSON object is refused, never decoded as a term" do
    term = :erlang.term_to_binary({:run, ["--full"]})
    assert Protocol.decode_request(term, @token) == {:error, "not a JSON object"}
    assert Protocol.decode("[1]") == {:error, "not a JSON object"}
  end

  test "fields of the wrong type are dropped" do
    binary =
      frame("check", @token, %{"argv" => ["a", 1], "env" => %{"X" => 2}, "env_names" => "Y"})

    assert {:ok, %{argv: ["a"], env: %{}, env_names: []}} =
             Protocol.decode_request(binary, @token)
  end

  test "a client sends its own variables' values, and only the names of the others" do
    env = %{"JUGGERNAUT_ACTOR" => "agent:x", "ANTHROPIC_API_KEY" => "sk-1", "EMPTY" => ""}

    assert Protocol.client_env(env) == %{
             "env" => %{"JUGGERNAUT_ACTOR" => "agent:x"},
             "env_names" => ["ANTHROPIC_API_KEY"]
           }

    refute env |> Protocol.client_env() |> Jason.encode!() =~ "sk-1"
  end
end
