defmodule Juggernaut.CLI do
  @moduledoc """
  Runs a `Juggernaut.CLI.Task`: parses argv, prints `--help`, executes, reports errors
  and returns the exit code (design notes §3).

  Output goes through `Mix.shell/0`. An error is printed to stderr as `error: message`
  (and `hint: ...` when its details carry one) in every format. When the requested format
  is `agent` or `json` it is also one JSON document on stdout:

      {"format":1,"kind":"error","exit_code":2,"error":{"type":"usage","message":"..."}}

  so a caller that keeps only stderr (stdout piped to a parser, or dropped) still sees why
  the task failed.
  """

  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.CLI.Options
  alias Juggernaut.Error

  @formats [:human, :agent, :json, :markdown, :github]

  @doc "Runs `task` with `argv` and ends the Mix task with its exit code."
  @spec main(module(), [String.t()]) :: :ok | no_return()
  def main(task, argv) do
    task
    |> run(argv, %{
      env: System.get_env(),
      root: File.cwd!(),
      ansi: IO.ANSI.enabled?(),
      tty: match?({:ok, _}, :io.columns(:standard_error))
    })
    |> ExitCode.halt()
  end

  @doc "Runs `task` with `argv` in `ctx` and returns the exit code."
  @spec run(module(), [String.t()], Juggernaut.CLI.Task.ctx()) :: ExitCode.t()
  def run(task, argv, ctx) do
    spec = task.cli()
    # The task sees its own command line (a run records it).
    ctx = Map.put_new(ctx, :argv, argv)

    case Options.parse(argv, spec, ctx.env) do
      :help ->
        help(task)

      {:error, error} ->
        report(error, Options.requested_format(argv, ctx.env, spec))

      {:ok, opts, args} ->
        opts
        |> execute(task, args, ctx)
        |> finish(Keyword.get(opts, :format, :human))
    end
  end

  # A task that raises has failed as a harness, not judged the code: exit 3, reported in
  # the requested format, so an agent never reads a crash as survivors (exit 1).
  defp execute(opts, task, args, ctx) do
    task.execute(opts, args, ctx)
  rescue
    error in Error ->
      {:error, error}

    exception ->
      message = "internal error: " <> Exception.format_banner(:error, exception, __STACKTRACE__)

      {:error,
       Error.infrastructure(message, %{
         exception: inspect(exception.__struct__),
         stacktrace: Exception.format_stacktrace(__STACKTRACE__)
       })}
  end

  defp finish(:ok, _format), do: 0
  defp finish({:ok, code}, _format) when code in 0..3, do: code
  defp finish({:error, %Error{} = error}, format), do: report(error, format)

  defp help(task) do
    name = Mix.Task.task_name(task)
    doc = Mix.Task.moduledoc(task) || ""
    Mix.shell().info("mix #{name}\n\n" <> String.trim(doc))
    0
  end

  @doc "Prints `error` in `format` and returns its exit code."
  @spec report(Error.t(), atom()) :: ExitCode.t()
  def report(%Error{} = error, format) do
    code = ExitCode.of(error)

    if format in [:agent, :json] do
      Mix.shell().info(Jason.encode!(error_document(error, code)))
    end

    Mix.shell().error("error: " <> error.message)
    hint(error.details)
    code
  end

  defp hint(%{hint: hint}) when is_binary(hint), do: Mix.shell().error("hint: " <> hint)
  defp hint(_details), do: :ok

  @doc "The agent/JSON error document (see the agent output guide), keys in a stable order."
  @spec error_document(Error.t(), ExitCode.t()) :: Jason.OrderedObject.t()
  def error_document(%Error{} = error, code) do
    map = Error.to_map(error)
    details = map |> Map.drop(["type", "message"]) |> Enum.sort()

    Jason.OrderedObject.new([
      {"format", 1},
      {"kind", "error"},
      {"exit_code", code},
      {"error",
       Jason.OrderedObject.new([{"type", map["type"]}, {"message", map["message"]} | details])}
    ])
  end

  @doc """
  The `--format` option for a task that offers `choices`. A `JUGGERNAUT_FORMAT` naming a
  format this task does not offer is ignored, so one setting serves every task.
  """
  @spec format_option([atom()]) :: keyword()
  def format_option(choices) do
    [
      type: {:enum, choices},
      default: :human,
      env: "JUGGERNAUT_FORMAT",
      env_ignore: Enum.map(@formats, &Atom.to_string/1),
      doc: "Output format."
    ]
  end
end
