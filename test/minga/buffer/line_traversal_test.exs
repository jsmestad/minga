defmodule Minga.Buffer.LineTraversalTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer

  test "an insertion before an unvisited line follows that line rather than its old index" do
    buffer = start_supervised!({Buffer, content: "hit one\nneighbor\nhit two\nfoot"})
    {_, sequence} = Buffer.sync_revision(buffer)
    assert {:ok, traversal} = Buffer.start_line_traversal(buffer, sequence, [0, 2])

    assert :ok = Buffer.visit_next_line(buffer, traversal)
    assert Buffer.cursor(buffer) == {0, 0}
    Buffer.insert_lines_above(buffer, "hit inserted\n")

    assert :ok = Buffer.visit_next_line(buffer, traversal)
    assert Buffer.cursor(buffer) == {3, 0}
    assert :done = Buffer.visit_next_line(buffer, traversal)
    Buffer.end_line_traversal(buffer, traversal)
  end

  test "redo of an identical inserted row follows the original row rather than the copy" do
    buffer = start_supervised!({Buffer, content: "hit\nneighbor"})
    Buffer.insert_lines_above(buffer, "hit\n")
    assert :ok = Buffer.undo(buffer)

    {_, sequence} = Buffer.sync_revision(buffer)
    assert {:ok, traversal} = Buffer.start_line_traversal(buffer, sequence, [0])
    assert :ok = Buffer.redo(buffer)

    assert Buffer.content(buffer) == "hit\nhit\nneighbor"
    assert :ok = Buffer.visit_next_line(buffer, traversal)
    assert Buffer.cursor(buffer) == {1, 0}
    assert :done = Buffer.visit_next_line(buffer, traversal)
    Buffer.end_line_traversal(buffer, traversal)
  end

  test "a stale selection cannot begin visiting lines after an intervening edit" do
    buffer = start_supervised!({Buffer, content: "head\nhit"})
    {_, sequence} = Buffer.sync_revision(buffer)
    Buffer.insert_lines_above(buffer, "inserted\n")

    assert :stale = Buffer.start_line_traversal(buffer, sequence, [1])
  end

  @tag :tmp_dir
  test "opening another document does not visit its numerically corresponding lines", %{
    tmp_dir: dir
  } do
    buffer = start_supervised!({Buffer, content: "head\nhit one\nhit two"})
    {_, sequence} = Buffer.sync_revision(buffer)
    assert {:ok, traversal} = Buffer.start_line_traversal(buffer, sequence, [1, 2])
    assert :ok = Buffer.visit_next_line(buffer, traversal)

    path = Path.join(dir, "replacement.txt")
    File.write!(path, "first\nsecond\nthird")
    assert :ok = Buffer.open(buffer, path)

    assert :done = Buffer.visit_next_line(buffer, traversal)
    assert Buffer.cursor(buffer) == {0, 0}
    Buffer.end_line_traversal(buffer, traversal)
  end
end
