defmodule Files.Report do
  @moduledoc "Writes a report and reads it back."

  def path(dir), do: Path.join(dir, "report.txt")

  def write(dir, n) do
    path = path(dir)
    File.write!(path, Integer.to_string(n * 2))
    path
  end

  def read(path), do: path |> File.read!() |> String.to_integer()
end
