defmodule Juggernaut.CLITest do
  @moduledoc """
  `Juggernaut.CLI` on tasks of its own: what reaches the task, what becomes of an error or
  a code it returns, the help and the error texts. The real tasks run through it in
  `test/mix/tasks/`.
  """
  # Mix.shell/1 is global, so these tests run serially.
  use Juggernaut.UnitCase, async: false

  alias Juggernaut.CLI
  alias Juggernaut.Error

  defmodule Told do
    @moduledoc """

    The help of a task.

    """
    @behaviour Juggernaut.CLI.Task

    @impl true
    def cli,
      do: [options: [format: CLI.format_option([:human, :agent, :github])], positional: {0, 0}]

    # The test says what the task does.
    @impl true
    def execute(_opts, _args, ctx), do: ctx.act.(ctx)
  end

  setup do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  defp run(argv, act, ctx \\ %{}),
    do: CLI.run(Told, argv, Map.merge(%{env: %{}, root: ".", act: act}, ctx))

  defp shell(device) do
    receive do
      {:mix_shell, ^device, [message]} -> [message | shell(device)]
    after
      0 -> []
    end
  end

  describe "run/3" do
    test "returns the code of the task, and takes no other for one" do
      for code <- 0..3, do: assert(run([], fn _ctx -> {:ok, code} end) == code)

      for code <- [-1, 4] do
        assert_raise FunctionClauseError, fn -> run([], fn _ctx -> {:ok, code} end) end
      end
    end

    # A server's job has the command line of its client.
    test "gives the task its command line, unless the context names one" do
      tell = fn ctx ->
        send(self(), {:argv, ctx.argv})
        :ok
      end

      assert run(["--format", "agent"], tell) == 0
      assert_received {:argv, ["--format", "agent"]}
      assert run([], tell, %{argv: ["the client's"]}) == 0
      assert_received {:argv, ["the client's"]}
    end

    test "reports an error that the task raises as the one it is" do
      assert run(["--format", "agent"], fn _ctx -> raise Error.usage("no such id") end) == 2
      assert [json] = shell(:info)
      assert %{"error" => %{"type" => "usage", "message" => message}} = Jason.decode!(json)
      assert message == "no such id"
      assert shell(:error) == ["error: no such id"]
    end

    test "reports any other exception as internal, with its type and its stacktrace" do
      assert run(["--format", "agent"], fn _ctx -> raise ArgumentError, "what" end) == 3
      assert [json] = shell(:info)
      assert %{"error" => error} = Jason.decode!(json)

      assert %{"category" => "internal", "retry" => false, "exception" => "ArgumentError"} =
               error

      assert error["message"] == "internal error: ** (ArgumentError) what"
      assert error["stacktrace"] =~ "cli_test.exs"
    end

    test "--help prints the task's name above its documentation" do
      assert run(["--help"], fn _ctx -> flunk("it ran") end) == 0
      assert [help] = shell(:info)
      [first | _rest] = String.split(help, "\n")
      assert first == "mix #{Mix.Task.task_name(Told)}"
      assert CLI.run(Mix.Tasks.Juggernaut.Explain, ["--help"], %{env: %{}, root: "."}) == 0
      doc = Mix.Task.moduledoc(Mix.Tasks.Juggernaut.Explain)
      assert shell(:info) == ["mix juggernaut.explain\n\n" <> String.trim(doc)]
    end
  end

  describe "refuse/4" do
    test "reports the error in the format asked for" do
      error = Error.config("no")
      assert CLI.refuse(Told, ["--format", "agent"], %{}, error) == 2
      assert [json] = shell(:info)
      assert Jason.decode!(json)["error"]["message"] == "no"
      assert shell(:error) == ["error: no"]
    end

    test "reports it too when the command line does not parse" do
      error = Error.infrastructure("no", %{category: "server", retry: true})
      assert CLI.refuse(Told, ["--format", "agent", "--bogus"], %{}, error) == 3
      assert [json] = shell(:info)
      assert Jason.decode!(json)["exit_code"] == 3
      assert shell(:error) == ["error: no", "category: server; a retry can help"]
    end
  end

  describe "the texts of an error" do
    test "a hint is a line only when it is text" do
      assert CLI.error_lines(Error.usage("no", %{hint: "try"})) == ["error: no", "hint: try"]
      assert CLI.error_lines(Error.usage("no", %{hint: nil})) == ["error: no"]
    end

    test "a github annotation holds every line" do
      output = CLI.error_output(Error.usage("no", %{hint: "try"}), :github)

      assert IO.iodata_to_binary(output) ==
               "::error title=Juggernaut error::error: no%0Ahint: try\n"
    end
  end

  test "format_option/1 is human by default, and the environment may name any task's format" do
    assert CLI.format_option([:human, :agent]) == [
             type: {:enum, [:human, :agent]},
             default: :human,
             env: "JUGGERNAUT_FORMAT",
             env_ignore: ~w(human agent json markdown github),
             doc: "Output format."
           ]
  end
end
