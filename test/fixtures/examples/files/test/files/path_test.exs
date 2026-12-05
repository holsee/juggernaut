defmodule Files.PathTest do
  use ExUnit.Case, async: true

  # ExUnit's own tmp/ directory (`@tag :tmp_dir`), which every worker shares: on more than
  # one worker the run warns of it (HOL-177). This test writes nothing there.
  @tag :tmp_dir
  test "a report is named in its directory", %{tmp_dir: dir} do
    assert Path.dirname(Files.Report.path(dir)) == dir
  end
end
