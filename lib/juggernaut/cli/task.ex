defmodule Juggernaut.CLI.Task do
  @moduledoc """
  The behaviour of every `mix juggernaut*` task (design notes §3, §14).

  A task is thin: it declares its flags (`c:cli/0`, see `Juggernaut.CLI.Options`) and
  turns parsed options into an outcome (`c:execute/3`). `Juggernaut.CLI.main/2` does the
  rest: parsing, `--help`, error reporting in the requested format and the exit code.

  `ctx` carries the environment and the project root, so tasks are tested without
  touching the real process environment, and optionally `plan_opts` for
  `Juggernaut.Plan.resolve/3` (tests pass their own git runner).
  """

  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Error

  @typedoc """
  Optional keys: `ansi`, whether human output may be coloured; `tty`, whether stderr is a
  terminal (the live progress line is redrawn); `progress`, called with each stderr line
  when stderr is not a terminal; `pool`, the server's pool provider (`Juggernaut.Engine`).
  """
  @type ctx :: %{
          required(:env) => %{String.t() => String.t()},
          required(:root) => Path.t(),
          optional(:plan_opts) => keyword(),
          optional(:argv) => [String.t()],
          optional(:ansi) => boolean(),
          optional(:tty) => boolean(),
          optional(:progress) => (String.t() -> term()),
          optional(:pool) => (map() ->
                                {:ok, pid()}
                                | {:ok, pid(), :fresh | :reused}
                                | {:error, Error.t()})
        }
  @type outcome :: :ok | {:ok, ExitCode.t()} | {:error, Error.t()}

  @doc "The task's option spec (`Juggernaut.CLI.Options`)."
  @callback cli() :: keyword()

  @doc "Runs the task with parsed options and positional arguments."
  @callback execute(opts :: keyword(), args :: [String.t()], ctx()) :: outcome()

  @doc """
  Called with the parsed options after an error the task ended with has been reported on
  stdout and stderr (`Juggernaut.CLI.report/2`), so the task can keep it where its
  documents go: `mix juggernaut` writes it to `--output`. An error in the options
  themselves comes before any options are parsed and is not passed.
  """
  @callback report_error(opts :: keyword(), Error.t()) :: :ok

  @optional_callbacks report_error: 2
end
