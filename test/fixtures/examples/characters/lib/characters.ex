defmodule Characters do
  def over(नाम, a, b) do
    if नाम > -a + b do
      :yes
    else
      :no
    end
  end

  def only(नाम, a) do
    if नाम && !a do
      :yes
    else
      :no
    end
  end

  def loved(text, a) do
    if text == "❤️" && !a do
      :yes
    else
      :no
    end
  end
end
