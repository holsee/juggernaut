defmodule Juggernaut.MisclassifiedError do
  @moduledoc """
  Raised when a unit test reaches for an integration resource (`Juggernaut.TestCategory`):
  the test belongs in `Juggernaut.IntegrationCase`, or the code under test needs a seam.
  """

  defexception [:resource, :message]

  @impl Exception
  def exception(opts) do
    resource = Keyword.fetch!(opts, :resource)

    %__MODULE__{
      resource: resource,
      message:
        "a unit test used #{resource}, an integration resource: " <>
          "move the test to Juggernaut.IntegrationCase, or test the code without it"
    }
  end
end
