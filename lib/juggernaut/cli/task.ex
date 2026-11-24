defmodule Juggernaut.CLI.Task do
  @moduledoc """
  The behaviour of every `mix juggernaut*` task (`DESIGN.md` §3, §14).

  A task is thin: it declares its flags (`c:cli/0`, see `Juggernaut.CLI.Options`) and
  turns parsed options into an outcome (`c:execute/3`). `Juggernaut.CLI.main/2` does the
  rest: parsing, `--help`, error reporting in the requested format and the exit code.

  `ctx` carries the environment and the project root, so tasks are tested without
  touching the real process environment, and optionally `plan_opts` for
  `Juggernaut.Plan.resolve/3` (tests pass their own git runner).
  """

  alias Juggernaut.CLI.ExitCode
  alias Juggernaut.Error

  @typedoc "`ansi` (optional): whether human output may be coloured (a terminal)."
  @type ctx :: %{
          required(:env) => %{String.t() => String.t()},
          required(:root) => Path.t(),
          optional(:plan_opts) => keyword(),
          optional(:argv) => [String.t()],
          optional(:ansi) => boolean()
        }
  @type outcome :: :ok | {:ok, ExitCode.t()} | {:error, Error.t()}

  @doc "The task's option spec (`Juggernaut.CLI.Options`)."
  @callback cli() :: keyword()

  @doc "Runs the task with parsed options and positional arguments."
  @callback execute(opts :: keyword(), args :: [String.t()], ctx()) :: outcome()
end
