defmodule Juggernaut.Server.QueueTest do
  use Juggernaut.UnitCase, async: true

  alias Juggernaut.Server.Queue

  defp job(name), do: %{client: spawn(fn -> :ok end), name: name}

  test "jobs run first in, first out, one at a time, with their positions" do
    [a, b, c] = Enum.map(~w(a b c), &job/1)
    assert Queue.idle?(Queue.new())

    {0, queue} = Queue.push(Queue.new(), a)
    {^a, queue} = Queue.next(queue)
    assert Queue.next(queue) == :none

    {1, queue} = Queue.push(queue, b)
    {2, queue} = Queue.push(queue, c)
    assert Queue.waiting(queue) == 2 and not Queue.idle?(queue)
    assert Queue.positions(queue) == [{b, 1}, {c, 2}]

    {^b, queue} = queue |> Queue.done() |> Queue.next()
    assert Queue.positions(queue) == [{c, 1}]

    {^c, queue} = queue |> Queue.done() |> Queue.next()
    assert queue |> Queue.done() |> Queue.idle?()
  end

  test "the waiting jobs of a client that went away are dropped" do
    [a, b] = Enum.map(~w(a b), &job/1)
    {_, queue} = Queue.push(Queue.new(), a)
    {_, queue} = Queue.push(queue, b)
    queue = Queue.drop(queue, a.client)
    assert Queue.positions(queue) == [{b, 0}]
  end
end
