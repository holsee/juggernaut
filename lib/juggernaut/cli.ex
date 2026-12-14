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
  alias Juggernaut.CLI.Stop
  alias Juggernaut.Error
  alias Juggernaut.View.Github

  @formats [:human, :agent, :json, :markdown, :github]

  @doc """
  Runs `task` with `argv` and ends the Mix task with its exit code; a SIGTERM or SIGQUIT
  meanwhile ends the VM with 143 or 131 (`Juggernaut.CLI.Stop`, which takes `stop_opts`).
  """
  @spec main(module(), [String.t()], Stop.options()) :: :ok | no_return()
  def main(task, argv, stop_opts \\ []) do
    root = File.cwd!()

    ctx = %{
      env: System.get_env(),
      root: root,
      ansi: IO.ANSI.enabled?(),
      tty: match?({:ok, _}, :io.columns(:standard_error))
    }

    task
    |> Mix.Task.task_name()
    |> Stop.guard(root, fn -> run(task, argv, ctx) end, stop_opts)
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
        |> finish(task, opts)
    end
  end

  @doc """
  Reports `error` for a run of `task` with `argv` that was refused before it started (by
  `Juggernaut.Server`), as the run itself would, `--output` included; returns the exit code.
  """
  @spec refuse(module(), [String.t()], %{String.t() => String.t()}, Error.t()) :: ExitCode.t()
  def refuse(task, argv, env, error) do
    spec = task.cli()

    case Options.parse(argv, spec, env) do
      {:ok, opts, _args} -> finish({:error, error}, task, opts)
      _help_or_error -> report(error, Options.requested_format(argv, env, spec))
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
         category: "internal",
         retry: false,
         exception: inspect(exception.__struct__),
         stacktrace: Exception.format_stacktrace(__STACKTRACE__)
       })}
  end

  defp finish(:ok, _task, _opts), do: 0
  defp finish({:ok, code}, _task, _opts) when code in 0..3, do: code

  defp finish({:error, %Error{} = error}, task, opts) do
    code = report(error, Keyword.get(opts, :format, :human))
    if function_exported?(task, :report_error, 2), do: task.report_error(opts, error)
    code
  end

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

    shell = Mix.shell()
    Enum.each(error_lines(error), &shell.error/1)
    code
  end

  @doc """
  The stderr lines of `error`: `error: <message>`, then `hint: <hint>` when it has one,
  then for an infrastructure error (exit 3) its category and whether a retry can help
  (`Juggernaut.Error.retry_line/2`).
  """
  @spec error_lines(Error.t()) :: [String.t()]
  def error_lines(%Error{} = error),
    do: ["error: " <> error.message] ++ hint(error.details) ++ retry(error)

  defp retry(%Error{type: :infrastructure} = error),
    do: [Error.retry_line(error.category, error.retry)]

  defp retry(_error), do: []

  defp hint(%{hint: hint}) when is_binary(hint), do: ["hint: " <> hint]
  defp hint(_details), do: []

  @doc """
  `error` as a file in `format` holds it (`mix juggernaut --output`): the error document
  in `agent` and `json`, one error annotation in `github`, and the stderr lines
  (`error_lines/1`) in `human` and `markdown`.
  """
  @spec error_output(Error.t(), atom()) :: iodata()
  def error_output(%Error{} = error, format) when format in [:agent, :json],
    do: [Jason.encode!(error_document(error, ExitCode.of(error))), ?\n]

  def error_output(%Error{} = error, :github) do
    text = error |> error_lines() |> Enum.join("\n")
    ["::error title=Juggernaut error::", Github.escape_data(text), ?\n]
  end

  def error_output(%Error{} = error, _text), do: Enum.map(error_lines(error), &[&1, ?\n])

  @doc "The agent/JSON error document (see the agent output guide), keys in a stable order."
  @spec error_document(Error.t(), ExitCode.t()) :: Jason.OrderedObject.t()
  def error_document(%Error{} = error, code) do
    map = Error.to_map(error)
    first = ~w(type message category retry)
    details = map |> Map.drop(first) |> Enum.sort()

    Jason.OrderedObject.new([
      {"format", 1},
      {"kind", "error"},
      {"exit_code", code},
      {"error", Jason.OrderedObject.new(Enum.map(first, &{&1, map[&1]}) ++ details)}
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
