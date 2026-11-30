defmodule Minga.Parser.ParseSchedulerTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.ParseScheduler

  test "admits one active buffer and coalesces duplicate readiness" do
    first = self()
    second = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> if Process.alive?(second), do: send(second, :stop) end)

    scheduler =
      ParseScheduler.new()
      |> ParseScheduler.enqueue(first)
      |> ParseScheduler.enqueue(first)
      |> ParseScheduler.enqueue(second)

    assert {:ok, ^first, active} = ParseScheduler.activate_next(scheduler)
    assert ParseScheduler.activate_next(active) == :busy
    assert ParseScheduler.active?(active, first)
    refute ParseScheduler.active?(active, second)

    timer_ref = Process.send_after(self(), :scheduler_timeout_test, 60_000)
    active = ParseScheduler.arm_timeout(active, {:parse, 1}, timer_ref)
    assert ParseScheduler.timeout?(active, first, {:parse, 1})
    refute ParseScheduler.timeout?(active, first, {:parse, 2})
    assert ParseScheduler.timeout_ref(active) == timer_ref
    Process.cancel_timer(timer_ref)

    active = ParseScheduler.enqueue(active, first)

    released = ParseScheduler.release(active, first)
    assert ParseScheduler.timeout_ref(released) == nil
    assert {:ok, ^second, second_active} = ParseScheduler.activate_next(released)

    assert second_active |> ParseScheduler.release(second) |> ParseScheduler.activate_next() ==
             :empty
  end

  describe "shown buffers first" do
    setup do
      buffers = for _ <- 1..4, do: spawn(fn -> receive do: (:stop -> :ok) end)
      on_exit(fn -> Enum.each(buffers, &send(&1, :stop)) end)
      %{buffers: buffers}
    end

    test "a shown buffer is admitted before hidden buffers queued earlier", %{buffers: buffers} do
      [hidden_a, hidden_b, shown, _other] = buffers

      scheduler =
        ParseScheduler.new()
        |> ParseScheduler.set_visible([shown])
        |> ParseScheduler.enqueue(hidden_a)
        |> ParseScheduler.enqueue(hidden_b)
        |> ParseScheduler.enqueue(shown)

      assert admission_order(scheduler) == [shown, hidden_a, hidden_b]
    end

    test "set_visible moves buffers queued before the windows were known", %{buffers: buffers} do
      [a, b, c, d] = buffers

      queued = Enum.reduce(buffers, ParseScheduler.new(), &ParseScheduler.enqueue(&2, &1))
      assert admission_order(queued) == [a, b, c, d]

      assert queued |> ParseScheduler.set_visible([d, b]) |> admission_order() == [b, d, a, c]
    end

    test "a buffer that stops being shown goes ahead of buffers never shown", %{buffers: buffers} do
      [a, b, c, _d] = buffers

      scheduler =
        ParseScheduler.new()
        |> ParseScheduler.set_visible([c])
        |> ParseScheduler.enqueue(a)
        |> ParseScheduler.enqueue(b)
        |> ParseScheduler.enqueue(c)
        |> ParseScheduler.set_visible([b])

      assert admission_order(scheduler) == [b, c, a]
    end

    test "the active buffer stays active when the shown set changes", %{buffers: buffers} do
      [a, b, _c, _d] = buffers
      queued = ParseScheduler.new() |> ParseScheduler.enqueue(a) |> ParseScheduler.enqueue(b)
      {:ok, ^a, active} = ParseScheduler.activate_next(queued)

      moved = ParseScheduler.set_visible(active, [b])
      assert ParseScheduler.active?(moved, a)
      assert ParseScheduler.activate_next(moved) == :busy
      assert moved |> ParseScheduler.release(a) |> admission_order() == [b]
    end

    test "reset keeps the shown set", %{buffers: buffers} do
      [a, b, _c, _d] = buffers

      scheduler =
        ParseScheduler.new()
        |> ParseScheduler.set_visible([b])
        |> ParseScheduler.enqueue(a)
        |> ParseScheduler.reset()
        |> ParseScheduler.enqueue(a)
        |> ParseScheduler.enqueue(b)

      assert admission_order(scheduler) == [b, a]
    end
  end

  defp admission_order(scheduler) do
    case ParseScheduler.activate_next(scheduler) do
      {:ok, buffer, active} -> [buffer | admission_order(ParseScheduler.release(active, buffer))]
      :empty -> []
    end
  end

  test "reset discards active and queued work" do
    scheduler =
      ParseScheduler.new()
      |> ParseScheduler.enqueue(self())

    assert {:ok, _buffer, active} = ParseScheduler.activate_next(scheduler)
    assert active |> ParseScheduler.reset() |> ParseScheduler.activate_next() == :empty
  end
end
