defmodule Juggernaut.TestPaths do
  @moduledoc """
  Test file paths kept apart per test partition.

  Juggernaut's workers run the same tests at once in one directory (the sandbox), told
  apart only by `MIX_TEST_PARTITION` (`.juggernaut.exs` gives each worker its own). ExUnit's
  `tmp_dir` is the same path for every run of a test and is emptied before the test
  starts, so a test tags `tmp_dir: Juggernaut.TestPaths.tmp_dir_tag()`, which gives each
  partition its own directory. `System.unique_integer/1` repeats between VMs, so a path
  under `System.tmp_dir!/0` comes from `unique_tmp/1`.
  """

  @doc "The `tmp_dir` tag value: a directory of this partition's own under the test's."
  @spec tmp_dir_tag() :: String.t()
  def tmp_dir_tag, do: "p" <> System.get_env("MIX_TEST_PARTITION", "")

  @doc "A fresh path under the system temp directory, unique to this partition and VM."
  @spec unique_tmp(String.t()) :: Path.t()
  def unique_tmp(prefix) do
    Path.join(
      System.tmp_dir!(),
      "#{prefix}-#{tmp_dir_tag()}-#{System.unique_integer([:positive])}"
    )
  end
end
