defmodule Files.ReportTest do
  use ExUnit.Case, async: true

  # Each worker's own directory, named with its MIX_TEST_PARTITION, as the configuration
  # guide's "Tests that write files" shows: tests on other workers never touch it (F7).
  setup context do
    partition = System.get_env("MIX_TEST_PARTITION", "")
    dir = Path.join([System.tmp_dir!(), "files#{partition}", "#{context.module}", "#{context.test}"])
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    %{dir: dir}
  end

  for n <- 1..6 do
    test "report #{n} is written and read back", %{dir: dir} do
      path = Files.Report.write(dir, unquote(n))
      assert File.exists?(path)
      assert is_integer(Files.Report.read(path))
    end
  end
end
