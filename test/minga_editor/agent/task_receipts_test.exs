defmodule MingaEditor.Agent.TaskReceiptsTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.TaskTurn
  alias MingaEditor.Agent.TaskReceipts

  test "retains a UUID through capacity and completion, then expires the oldest settled receipt" do
    {pending, receipts} =
      Enum.map_reduce(1..32, %TaskReceipts{}, fn n, receipts ->
        {:new, handle, receipts} = TaskReceipts.submit(receipts, "edit note.txt", uuid(n))
        {handle, receipts}
      end)

    [oldest | rest] = pending
    assert {:existing, ^oldest} = TaskReceipts.submit(receipts, "edit note.txt", uuid(1))
    assert {:error, :submission_conflict} = TaskReceipts.submit(receipts, "another goal", uuid(1))
    assert {:error, :pending_capacity} = TaskReceipts.submit(receipts, "edit note.txt", uuid(33))

    receipts = Enum.reduce(pending, receipts, &TaskReceipts.refused(&2, &1, :stopped, "Stopped"))
    assert {:existing, ^oldest} = TaskReceipts.submit(receipts, "edit note.txt", uuid(1))

    receipts =
      Enum.reduce(33..129, receipts, fn n, receipts ->
        {:new, handle, receipts} = TaskReceipts.submit(receipts, "edit note.txt", uuid(n))
        TaskReceipts.refused(receipts, handle, :failed, "Could not start")
      end)

    assert {:error, :unknown_or_expired} = TaskReceipts.fetch(receipts, oldest)

    assert {:ok, %{terminal: {:stopped, "Stopped", false}}} =
             TaskReceipts.fetch(receipts, hd(rest))
  end

  test "only the accepted session and request can settle a receipt" do
    {:new, handle, receipts} = TaskReceipts.submit(%TaskReceipts{}, "edit note.txt", uuid(1))
    {:ok, receipts} = TaskReceipts.watch(receipts, handle, self())
    receipts = TaskReceipts.accepted(receipts, handle, self(), "first")
    checks = %{passed: 0, failed: 0, observations: []}

    receipts =
      TaskReceipts.completed(
        receipts,
        handle,
        self(),
        "later",
        {:done, "wrong", [], checks, false}
      )

    assert {:ok, %{terminal: nil}} = TaskReceipts.fetch(receipts, handle)

    receipts =
      TaskReceipts.completed(
        receipts,
        handle,
        self(),
        "first",
        {:done, "original", [], checks, false}
      )

    receipts =
      TaskReceipts.completed(
        receipts,
        handle,
        self(),
        "later",
        {:done, "wrong", [], checks, false}
      )

    assert {:ok, %{terminal: {:done, "original", [], ^checks, false}}} =
             TaskReceipts.fetch(receipts, handle)
  end

  test "terminal text stops before a torn multibyte character, without adding later deltas" do
    turn = TaskTurn.accepted({self(), "handle", {{:unavailable, :none}, nil}}, "request")
    text = String.duplicate("x", 16_383)
    turn = turn |> TaskTurn.append(text) |> TaskTurn.append("é") |> TaskTurn.append("y")
    TaskTurn.settle(turn, :done, nil)

    assert_receive {:task_turn_completed, _, "handle", "request", {:done, ^text, [], _, true}}
    assert {:failed, ^text, true} = TaskTurn.failure(:failed, text <> "é")
  end

  defp uuid(n),
    do: "aabbccdd-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")
end
