defmodule Mix.Tasks.Jg.Attempt do
  @moduledoc "A worker setup step that records each attempt and always fails."
  use Mix.Task

  @impl Mix.Task
  def run(_args) do
    File.write!(System.fetch_env!("JG_ATTEMPTS_FILE"), "attempt\n", [:append])
    Mix.raise("jg.attempt fails on purpose")
  end
end
