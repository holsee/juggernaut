defmodule ConfigApp do
  @moduledoc "Greets with a word read from the application config at compile time."

  @greeting Application.get_env(:config_app, :greeting, "default")

  @doc "The greeting compiled in, then the name."
  def greet(name) when is_binary(name), do: @greeting <> ", " <> name
end
