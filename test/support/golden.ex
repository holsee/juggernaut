defmodule Juggernaut.Golden do
  @moduledoc """
  Golden files for the views: `assert_golden(name, actual)` compares `actual` with
  `test/fixtures/golden/<name>`. Run with `JUGGERNAUT_UPDATE_GOLDEN=1` to (re)write the
  files, then review the diff before committing it.
  """

  import ExUnit.Assertions

  @dir Path.expand("../fixtures/golden", __DIR__)

  @doc "Asserts that `actual` (iodata) equals the golden file `name`."
  @spec assert_golden(String.t(), iodata()) :: true
  def assert_golden(name, actual) do
    path = Path.join(@dir, name)
    actual = IO.iodata_to_binary(actual)

    if System.get_env("JUGGERNAUT_UPDATE_GOLDEN") in ["1", "true"] do
      File.mkdir_p!(@dir)
      File.write!(path, actual)
    end

    assert File.exists?(path),
           "golden file #{name} is missing; run with JUGGERNAUT_UPDATE_GOLDEN=1"

    assert actual == File.read!(path), "output differs from golden file #{name}"
  end
end
