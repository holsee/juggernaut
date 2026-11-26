defmodule PlainLib.PoolWriteTest do
  use ExUnit.Case

  # Code that writes a relative path, as a mutant of `File.write!/2` code would: the job's
  # working directory is the sandbox, so the file lands there.
  test "writes a file under its working directory" do
    File.write!("jg_written_by_job.txt", File.cwd!())
    assert File.read!("jg_written_by_job.txt") == File.cwd!()
  end
end
