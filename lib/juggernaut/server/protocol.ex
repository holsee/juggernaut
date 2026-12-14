defmodule Juggernaut.Server.Protocol do
  @moduledoc """
  The frames between `mix juggernaut.server` and its clients (design notes §12): JSON
  documents in `{:packet, 4}` frames over a TCP socket on `127.0.0.1`. A frame is only
  ever decoded as JSON (never `:erlang.binary_to_term/1`), and every request carries the
  server's token, compared in constant time.

  Requests (client to server), `{"v": 1, "token", "request", ...}`:

    * `run` and `check` - `argv` (the task's arguments) and `env` (the client's
      `JUGGERNAUT_*` variables, values) and `env_names` (the names of the client's other
      non-empty variables, for the `refuse_env` check; their values never leave the client);
    * `status` and `stop`.

  Replies (server to client), one or more frames:

    * `{"queued": n}` - the request waits, `n` jobs ahead of it, sent again as the queue
      moves; `{"queued": 0}` comes once, when the job starts;
    * `{"out": "stdout" | "stderr", "data": text}` - output of the job, in order;
    * `{"exit": code}` - the job's exit code, the last frame;
    * `{"status": {...}}` - the answer to `status`;
    * `{"error": message, "exit": code}` - a run without a result of its own, which the
      client reports: a refused request (bad token, bad frame; 2), or a server that
      stopped or a job that crashed (3).
  """

  @version 1
  @requests ~w(run check status stop)

  @typedoc "A decoded request."
  @type request :: %{
          request: String.t(),
          argv: [String.t()],
          env: %{String.t() => String.t()},
          env_names: [String.t()]
        }

  @doc "The socket options of both ends."
  @spec socket_opts() :: [:gen_tcp.option()]
  def socket_opts, do: [:binary, packet: 4, active: false]

  @doc "Encodes a frame (a map) as JSON."
  @spec encode(map()) :: iodata()
  def encode(frame), do: Jason.encode_to_iodata!(frame)

  @doc "A request frame: `request` with its fields and the token."
  @spec request(String.t(), String.t(), map()) :: iodata()
  def request(kind, token, fields \\ %{}) when kind in @requests,
    do: encode(Map.merge(fields, %{"v" => @version, "token" => token, "request" => kind}))

  @doc """
  Decodes a request frame and checks its token against `token`. Returns the request, or
  `{:error, message}` for a frame that is not JSON, has another version, a wrong token or
  an unknown request.
  """
  @spec decode_request(binary(), String.t()) :: {:ok, request()} | {:error, String.t()}
  def decode_request(binary, token) do
    with {:ok, %{} = frame} <- decode(binary),
         :ok <- check_version(frame),
         :ok <- check_token(frame["token"], token),
         {:ok, kind} <- kind(frame["request"]) do
      {:ok,
       %{
         request: kind,
         argv: strings(frame["argv"]),
         env: string_map(frame["env"]),
         env_names: strings(frame["env_names"])
       }}
    end
  end

  @doc "Decodes a reply frame (`{:error, message}` for one that is not a JSON object)."
  @spec decode(binary()) :: {:ok, map()} | {:error, String.t()}
  def decode(binary) do
    case Jason.decode(binary) do
      {:ok, %{} = frame} -> {:ok, frame}
      _other -> {:error, "not a JSON object"}
    end
  end

  defp check_version(%{"v" => @version}), do: :ok
  defp check_version(_frame), do: {:error, "unsupported protocol version"}

  defp check_token(given, token) when is_binary(given) and byte_size(given) == byte_size(token) do
    if :crypto.hash_equals(given, token), do: :ok, else: {:error, "invalid token"}
  end

  defp check_token(_given, _token), do: {:error, "invalid token"}

  defp kind(kind) when kind in @requests, do: {:ok, kind}
  defp kind(_kind), do: {:error, "unknown request"}

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(_other), do: []

  defp string_map(%{} = map),
    do: for({k, v} <- map, is_binary(k) and is_binary(v), into: %{}, do: {k, v})

  defp string_map(_other), do: %{}

  @doc """
  The environment a client sends: the values of its `JUGGERNAUT_*` variables and the names
  of its other non-empty variables (never their values).
  """
  @spec client_env(%{String.t() => String.t()}) :: map()
  def client_env(env) do
    {own, other} =
      Enum.split_with(env, fn {name, _} -> String.starts_with?(name, "JUGGERNAUT_") end)

    %{
      "env" => Map.new(own),
      "env_names" => for({name, value} <- other, value != "", do: name) |> Enum.sort()
    }
  end
end
