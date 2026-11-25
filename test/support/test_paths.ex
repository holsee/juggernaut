defmodule Juggernaut.TestPaths do
  @moduledoc """
  Test file paths kept off the checkout and apart per test partition.

  `bin/dev` bind-mounts the checkout into the dev container, and from a Windows host
  that mount is 9p: every file operation on it crosses to the host. A directory under it
  is also inside this repository, so `git` run there reads this repository. Test files
  therefore go under the container's own `System.tmp_dir!/0`: a test tagged `:tmp` gets
  a fresh, empty directory there as `tmp_dir` in its context (`Juggernaut.UnitCase`,
  `Juggernaut.IntegrationCase`). ExUnit's own `:tmp_dir` tag makes its directory under
  the checkout, so the tag registry (`Juggernaut.TestTags`) refuses it.

  Juggernaut's workers run the same tests at once in one directory (the sandbox), told
  apart only by `MIX_TEST_PARTITION` (`.juggernaut.exs` gives each worker its own), so
  each partition has directories of its own. `System.unique_integer/1` repeats between
  VMs, so a fresh path under `System.tmp_dir!/0` comes from `unique_tmp/1`.
  """

  @doc "This partition's own path segment: `p` and `MIX_TEST_PARTITION`."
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

  @doc """
  The `tmp_dir` of a test tagged `:tmp`: one path per partition, module and test under
  the system temp directory, emptied and created before the test runs. A context without
  the tag gets nothing.
  """
  @spec tmp_context(map()) :: map()
  def tmp_context(%{tmp: true, module: module, test: test}) do
    dir =
      Path.join([
        System.tmp_dir!(),
        "juggernaut-test",
        tmp_dir_tag(),
        segment(inspect(module)),
        segment(Atom.to_string(test))
      ])

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    %{tmp_dir: dir}
  end

  def tmp_context(_context), do: %{}

  # A name made safe for one path segment and short enough for any file system; the hash
  # of the whole name keeps two long names that share a prefix apart.
  defp segment(name) do
    safe = name |> String.replace(~r/[^A-Za-z0-9_.-]+/, "-") |> String.slice(0, 80)
    "#{safe}-#{:erlang.phash2(name)}"
  end
end
