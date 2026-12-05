defmodule Juggernaut.Error do
  @moduledoc """
  An error that stops a task before or instead of a verdict.

  The `type` decides the exit code (`Juggernaut.CLI.ExitCode`):

    * `:usage` - a bad flag, an unknown id: exit 2;
    * `:config` - an invalid `.juggernaut.exs` or environment: exit 2;
    * `:infrastructure` - the harness failed (lock held, worker boot, ...): exit 3.

  An infrastructure error is never a verdict about the code under test.

  Every error also has a `category`, a stable name for its cause, and `retry`, whether
  running the same command again, with nothing changed, can help (see the
  [agent output guide](agent-output.md#errors)). A usage or configuration error is
  category `usage` or `config`, and a retry cannot help. An infrastructure error takes
  both from its details (`category:` and `retry:`, which every place that builds one
  passes), else it is `internal` with no retry; one whose message or `output` says the
  database ran out of connections is `database`, which a retry can help, wherever it was
  raised.
  """

  @enforce_keys [:type, :message]
  defexception [:type, :message, category: nil, retry: false, details: %{}]

  @type type :: :usage | :config | :infrastructure
  @type t :: %__MODULE__{
          type: type(),
          message: String.t(),
          category: String.t(),
          retry: boolean(),
          details: map()
        }

  # What PostgreSQL and Postgrex say when the server has no connection slot left.
  @database_exhausted ~r/too_many_connections|too many (clients|connections)|remaining connection slots/i

  @doc "A usage error: bad arguments, unknown ids. Exit 2."
  @spec usage(String.t(), map()) :: t()
  def usage(message, details \\ %{}), do: build(:usage, message, {"usage", false}, details)

  @doc "A configuration error: invalid `.juggernaut.exs` or refused environment. Exit 2."
  @spec config(String.t(), map()) :: t()
  def config(message, details \\ %{}), do: build(:config, message, {"config", false}, details)

  @doc """
  An infrastructure or harness error. Exit 3, never scored as a verdict. `details` give
  its `category` and `retry` (see the module doc).
  """
  @spec infrastructure(String.t(), map()) :: t()
  def infrastructure(message, details \\ %{}) do
    {category, details} = Map.pop(details, :category, "internal")
    {retry, details} = Map.pop(details, :retry, false)
    texts = [message, Map.get(details, :output, "")]

    kind =
      if Enum.any?(texts, &(is_binary(&1) and database_exhausted?(&1))),
        do: {"database", true},
        else: {category, retry}

    build(:infrastructure, message, kind, details)
  end

  @doc """
  The category of a mutant's `harness_error` reason, and whether a retry can help:
  `{"database", true}` when the database ran out of connections, `{"sandbox", false}` when
  a job removed files the workers boot from, `{"pool", true}` when no worker was left or
  one failed to boot during the run, `{"control", false}` when a test fails with every
  mutant off (flaky, or it depends on the order the tests run in), but `{"control", true}`
  when the control's worker was killed by a signal (the OOM killer, CI, `pkill`), else
  `{"harness_error", false}`.
  """
  @spec reason_category(String.t() | nil) :: {String.t(), boolean()}
  def reason_category(nil), do: {"harness_error", false}

  def reason_category(reason) do
    cond do
      database_exhausted?(reason) -> {"database", true}
      reason =~ ~r/\Athe sandbox lost / -> {"sandbox", false}
      reason =~ ~r/\Ano worker left|failed to boot/ -> {"pool", true}
      reason =~ ~r/worker died by (SIG|signal \d)/ -> {"control", true}
      # A match is true or false, so a lazy `s??` finds the same; `s*` differs only on "failss".
      # juggernaut:ignore[regex:laziness, regex:quantifier] equivalent here: no reason holds "failss"
      reason =~ ~r/fails? without the mutant|control failed/ -> {"control", false}
      true -> {"harness_error", false}
    end
  end

  defp database_exhausted?(text), do: text =~ @database_exhausted

  @doc """
  The stderr line that says what kind of exit 3 it is: `category: <category>; a retry
  can help`, or `category: <category>; a retry will not help until the cause is fixed`.
  """
  @spec retry_line(String.t(), boolean()) :: String.t()
  def retry_line(category, true), do: "category: #{category}; a retry can help"

  def retry_line(category, false),
    do: "category: #{category}; a retry will not help until the cause is fixed"

  @doc """
  The hint for a failure that tests sharing files can cause when more than one worker runs
  (HOL-177): the workers share one working directory, so a `@tag :tmp_dir` test's `tmp/`
  is shared too. A flaky baseline gives it, as does a run whose controls failed.
  """
  @spec shared_files_hint() :: String.t()
  def shared_files_hint,
    do:
      "with more than one worker, tests that write the same files (such as @tag :tmp_dir " <>
        "tests, whose tmp/ every worker shares) can fail each other: run with --workers 1, " <>
        "or give each partition its own directory (MIX_TEST_PARTITION; see \"Tests that " <>
        "write files\" in the configuration guide)"

  @doc """
  The `error` object of the agent and JSON error document (see the
  [agent output guide](agent-output.md)): `type`, `message`, `category`, `retry` and each
  detail, all under string keys.
  """
  @spec to_map(t()) :: %{String.t() => term()}
  def to_map(%__MODULE__{} = error) do
    error.details
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Map.merge(%{
      "type" => Atom.to_string(error.type),
      "message" => error.message,
      "category" => error.category,
      "retry" => error.retry
    })
  end

  defp build(type, message, {category, retry}, details)
       when is_binary(message) and is_map(details) and is_binary(category) and
              is_boolean(retry) do
    %__MODULE__{
      type: type,
      message: message,
      category: category,
      retry: retry,
      details: details
    }
  end
end
