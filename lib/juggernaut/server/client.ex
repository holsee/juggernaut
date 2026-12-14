defmodule Juggernaut.Server.Client do
  @moduledoc """
  The client side of `mix juggernaut.server` (design notes §12): finds the server of a
  checkout from `server/server.json` and `server/token`, sends one request and relays the
  frames that come back.

  `attach/3` is what `mix juggernaut` and `mix juggernaut.check` do when a server is
  reachable: the job's stdout goes through the Mix shell, its stderr to stderr (or
  `ctx.progress`), the queue position to stderr, and its exit code is returned. An
  address file whose server no longer answers is treated as no server.
  """

  alias Juggernaut.Error
  alias Juggernaut.Server
  alias Juggernaut.Server.Protocol

  @connect_ms 2_000
  @stage {__MODULE__, :stage}

  @typedoc "Where a server listens."
  @type address :: %{port: :inet.port_number(), token: String.t()}

  @typedoc "Where a run sent to a server of another VM is (`stage/1`)."
  @type stage :: :waiting | :running | nil

  @doc "The address of `root`'s server, or `:none` when no address file is readable."
  @spec address(Path.t()) :: {:ok, address()} | :none
  def address(root) do
    {address, token} = Server.files(root)

    with {:ok, json} <- File.read(address),
         {:ok, %{"port" => port}} when is_integer(port) <- Jason.decode(json),
         {:ok, token} <- File.read(token) do
      {:ok, %{port: port, token: String.trim(token)}}
    else
      _missing -> :none
    end
  end

  @doc """
  Sends `kind` (`run`, `check`, `status`, `stop`) with `fields` to `root`'s server and
  calls `on_frame` with each reply frame until the last. Returns `{:ok, last_frame}`,
  `:none` when no server answers, or an infrastructure error when the connection drops.
  """
  @spec request(Path.t(), String.t(), map(), (map() -> term())) ::
          {:ok, map()} | :none | {:error, Error.t()}
  def request(root, kind, fields, on_frame \\ fn _frame -> :ok end) do
    with {:ok, address} <- address(root),
         {:ok, socket} <- connect(address.port) do
      try do
        :ok = :gen_tcp.send(socket, Protocol.request(kind, address.token, fields))
        frames(socket, on_frame)
      after
        :gen_tcp.close(socket)
      end
    end
  end

  defp connect(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, Protocol.socket_opts(), @connect_ms) do
      {:ok, socket} -> {:ok, socket}
      {:error, _reason} -> :none
    end
  end

  defp frames(socket, on_frame) do
    with {:ok, binary} <- :gen_tcp.recv(socket, 0),
         {:ok, frame} <- Protocol.decode(binary) do
      on_frame.(frame)
      if last?(frame), do: {:ok, frame}, else: frames(socket, on_frame)
    else
      {:error, reason} ->
        {:error,
         Error.infrastructure("lost the server connection: #{inspect(reason)}", %{
           category: "server",
           retry: true
         })}
    end
  end

  defp last?(frame),
    do:
      Map.has_key?(frame, "exit") or Map.has_key?(frame, "status") or
        Map.has_key?(frame, "stopping")

  @doc """
  Runs `kind` (`run` or `check`) with `argv` on the server of `ctx.root`: `{:attached,
  code}` with the job's exit code, `:none` when no server answers, or an error, which the
  task reports in its format like any other: the error document on stdout in `agent` and
  `json`, the lines on stderr, and `--output`. It is an infrastructure error (exit 3,
  category `server`) when the connection drops, the server stops or the job crashes, and
  a usage error (exit 2) when the server refuses the request itself (a bad token).
  """
  @spec attach(String.t(), [String.t()], map()) ::
          {:attached, 0..3} | :none | {:error, Error.t()}
  def attach(kind, argv, ctx) do
    fields = Map.put(Protocol.client_env(ctx.env), "argv", argv)
    wait_elsewhere(ctx.root, System.pid())

    case request(ctx.root, kind, fields, &frame(&1, ctx)) do
      {:ok, %{"error" => message, "exit" => code}} -> {:error, failed(message, code)}
      {:ok, %{"exit" => code}} -> {:attached, code}
      :none -> :none
      {:error, %Error{}} = error -> error
    end
  after
    Process.delete(@stage)
  end

  # `{"queued": 0}` comes once, when the job starts.
  defp frame(frame, ctx) do
    if frame["queued"] == 0 and Process.get(@stage) == :waiting,
      do: Process.put(@stage, :running)

    print(frame, ctx)
  end

  defp failed(message, 2), do: Error.usage(message)

  defp failed(message, 3),
    do: Error.infrastructure(message, %{category: "server", retry: true})

  @doc """
  Where the run is that the process `pid` sent to a server in another VM (`attach/3`):
  `:waiting` until its job starts (the server drops a job whose client goes away before
  that), then `:running` (it goes on without its client), or `nil` when there is none. The
  server a `--watch` started itself ends with this VM, so a run on it is `nil` too.
  """
  @spec stage(pid()) :: stage()
  def stage(pid) do
    with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
         {@stage, stage} <- List.keyfind(dictionary, @stage, 0) do
      stage
    else
      _none -> nil
    end
  end

  # Puts the stage when there is a server of a VM other than this one, `own_pid`.
  defp wait_elsewhere(root, own_pid) do
    {address, _token} = Server.files(root)

    with {:ok, json} <- File.read(address),
         {:ok, %{"os_pid" => os_pid}} when os_pid != own_pid <- Jason.decode(json),
         do: Process.put(@stage, :waiting)
  end

  @doc "Shows one reply frame of a job: its output or its queue position."
  @spec print(map(), map()) :: :ok
  def print(%{"out" => "stdout", "data" => data}, _ctx),
    do: Mix.shell().info(String.trim_trailing(data, "\n"))

  def print(%{"out" => "stderr", "data" => data}, ctx), do: stderr(ctx, data)

  def print(%{"queued" => 0}, _ctx), do: :ok

  def print(%{"queued" => n}, ctx),
    do: stderr(ctx, "juggernaut: queued on the server, #{n} ahead\n")

  def print(_frame, _ctx), do: :ok

  defp stderr(%{progress: progress}, text),
    do: text |> String.split("\n", trim: true) |> Enum.each(progress)

  defp stderr(_ctx, text), do: IO.write(:stderr, text)
end
