defmodule MingaEditor.Renderer.EditHistoryTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.RendererConsume
  alias MingaEditor.Renderer.EditHistory

  defp delta(line), do: EditDelta.insertion(0, {line, 0}, "x", {line, 1})

  defp consumed(sequence, changes) do
    %RendererConsume{
      version: sequence,
      line_count: 10,
      change_sequence: sequence,
      changes: changes,
      snapshot: nil,
      review_lease: nil,
      review_damage: :reset_required
    }
  end

  test "observations that continue each other give every edit between two sequences, in edit order" do
    history =
      nil
      |> EditHistory.record(consumed(3, {:ok, [delta(1)]}))
      |> EditHistory.record(consumed(5, {:ok, [delta(2), delta(3)]}))
      |> EditHistory.record(consumed(5, {:ok, []}))

    assert EditHistory.between(history, 2, 5) == {:ok, [delta(1), delta(2), delta(3)]}
    assert EditHistory.between(history, 3, 4) == {:ok, [delta(2)]}
    assert EditHistory.between(history, 5, 5) == {:ok, []}
  end

  # {name, observations, from, to}
  @unavailable [
    {"before the first observation", [{3, {:ok, [:d]}}], 1, 3},
    {"after the last observation", [{3, {:ok, [:d]}}], 2, 4},
    {"across a reset", [{3, {:ok, [:d]}}, {6, :reset_required}, {7, {:ok, [:d]}}], 2, 7},
    {"across a gap", [{3, {:ok, [:d]}}, {7, {:ok, [:d]}}], 2, 7}
  ]

  for {name, observations, from, to} <- @unavailable do
    test "edits are unavailable #{name}" do
      history =
        Enum.reduce(unquote(Macro.escape(observations)), nil, fn {sequence, changes}, history ->
          changes = with {:ok, list} <- changes, do: {:ok, Enum.map(list, fn :d -> delta(0) end)}
          EditHistory.record(history, consumed(sequence, changes))
        end)

      assert EditHistory.between(history, unquote(from), unquote(to)) == :unavailable
    end
  end

  test "a long session keeps only its newest edits" do
    history = EditHistory.record(nil, consumed(1_000, {:ok, Enum.map(1..1_000, &delta/1)}))

    assert EditHistory.between(history, 0, 1_000) == :unavailable
    assert {:ok, edits} = EditHistory.between(history, 1_000 - 256, 1_000)
    assert [newest | _older] = Enum.reverse(edits)
    assert newest == delta(1_000)
    assert Enum.count(edits) == 256
  end
end
