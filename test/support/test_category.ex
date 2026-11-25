defmodule Juggernaut.TestCategory do
  @moduledoc """
  The category of the test running in a process, so the test support that builds
  integration resources (fixture projects, pools of peers) can refuse a unit test.

  `Juggernaut.UnitCase` and `Juggernaut.IntegrationCase` enter their category in the
  module's `setup_all` process and in each test's process; a process a test starts finds
  it through `$callers`, as `Task` sets them. A process outside any test has no category
  and is never refused.
  """

  alias Juggernaut.MisclassifiedError

  @key :juggernaut_test_category

  @type category() :: :unit | :integration

  @doc "Marks this process as running a test of `category`."
  @spec enter(category()) :: :ok
  def enter(category) when category in [:unit, :integration] do
    Process.put(@key, category)
    :ok
  end

  @doc "The category of this process, or of the nearest of its callers that has one."
  @spec current() :: category() | nil
  def current do
    Process.get(@key) || Enum.find_value(Process.get(:"$callers", []), &category_of/1)
  end

  defp category_of(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> dictionary[@key]
      nil -> nil
    end
  end

  @doc """
  Raises `Juggernaut.MisclassifiedError` when a unit test is asking for `resource` (an
  integration resource, named for the message).
  """
  @spec integration!(String.t()) :: :ok
  def integration!(resource) do
    if current() == :unit, do: raise(MisclassifiedError, resource: resource)
    :ok
  end
end
