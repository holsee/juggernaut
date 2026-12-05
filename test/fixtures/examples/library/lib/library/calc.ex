defmodule Library.Calc do
  @moduledoc "The decision core: every mutant of it is killed."

  def fee(amount) when amount > 100, do: 5
  def fee(_amount), do: 0

  def sign(n) when n > 0, do: :positive
  def sign(0), do: :zero
  def sign(_n), do: :negative
end
