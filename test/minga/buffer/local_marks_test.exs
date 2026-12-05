defmodule Minga.Buffer.LocalMarksTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer
  alias Minga.Buffer.{Document, EditDelta, EditSource, LocalMarks, Operation}

  property "inserting complete lines and deleting those same lines returns surviving marks to their original positions" do
    check all(
            total <- integer(1..20),
            at <- integer(0..(total - 1)),
            count <- integer(1..5),
            marked <- integer(0..(total - 1)),
            column <- integer(0..3)
          ) do
      document = Document.new(Enum.map_join(1..total, "\n", fn _ -> "text" end))
      document = Document.move_to(document, {at, 0})
      marks = %{"a" => {marked, column}}

      {:edited, inserted, delta} =
        Operation.insert_at_cursor(document, String.duplicate("new\n", count))

      shifted = LocalMarks.adjust(marks, EditDelta.mark_whole_line_splice(delta))
      assert shifted == %{"a" => {if(marked >= at, do: marked + count, else: marked), column}}

      {:edited, restored, deletion} = Operation.delete_lines(inserted, at, at + count - 1)
      assert Document.content(restored) == Document.content(document)
      assert LocalMarks.adjust(shifted, deletion) == marks
    end
  end

  test "file-jump deletion preserves marks before the range and moves the surviving EOF mark" do
    buffer = start_supervised!({Buffer, content: "aa\r\nbb\r\ncc\r\n"})
    :ok = Buffer.move_to(buffer, {0, 1})
    :ok = Buffer.set_local_mark(buffer, "a")
    :ok = Buffer.move_to(buffer, {2, 0})
    :ok = Buffer.set_local_mark(buffer, "b")
    :ok = Buffer.move_to(buffer, {3, 0})
    :ok = Buffer.set_local_mark(buffer, "c")
    :ok = Buffer.move_to(buffer, {1, 1})

    assert {:ok, "bb\ncc\n", {1, 0}, {2, 0}} =
             Buffer.apply_file_jump_operator(
               buffer,
               :document_end,
               :delete,
               %Minga.Core.WidthOracle.Monospace{}
             )

    assert Buffer.content_and_cursor(buffer) == {"aa\r\n", {0, 1}}
    assert {:ok, _, {0, 1}} = Buffer.jump_to_local_mark(buffer, "a", :exact)
    assert :unset = Buffer.jump_to_local_mark(buffer, "b", :exact)
    assert {:ok, _, {1, 0}} = Buffer.jump_to_local_mark(buffer, "c", :exact)

    :ok = Buffer.undo(buffer)
    assert Buffer.content_and_cursor(buffer) == {"aa\r\nbb\r\ncc\r\n", {1, 1}}
    assert {:ok, _, {0, 1}} = Buffer.jump_to_local_mark(buffer, "a", :exact)
    assert {:ok, _, {2, 0}} = Buffer.jump_to_local_mark(buffer, "b", :exact)
    assert {:ok, _, {3, 0}} = Buffer.jump_to_local_mark(buffer, "c", :exact)
  end

  test "marks belong to one buffer, and a jump sees every edit committed before it" do
    first = start_supervised!({Buffer, content: "a\nmarked\nz"}, id: :first)
    second = start_supervised!({Buffer, content: "other"}, id: :second)
    :ok = Buffer.move_to(first, {1, 2})
    :ok = Buffer.set_local_mark(first, "a")
    :ok = Buffer.set_local_mark(second, "a")

    :ok = Buffer.move_to(first, {0, 0})
    :ok = Buffer.insert_lines_above(first, "new\n")
    :ok = Buffer.insert_lines_above(first, "another\n")
    :ok = Buffer.delete_lines(first, 0, 0)

    assert {:ok, _, {2, 2}} = Buffer.jump_to_local_mark(first, "a", :exact)
    assert {:ok, _, {0, 0}} = Buffer.jump_to_local_mark(second, "a", :exact)
  end

  test "selective undo follows surviving marks in the current text, not the old revision" do
    buffer = start_supervised!({Buffer, content: "aaa\nmarked\nzzz"})
    :ok = Buffer.move_to(buffer, {1, 2})
    :ok = Buffer.set_local_mark(buffer, "a")
    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_lines_above(buffer, "user\n")

    :ok = Buffer.move_to(buffer, {1, 3})
    :ok = Buffer.insert_text(buffer, "\nagent", EditSource.minga("task", "step"))
    assert {:ok, _, {3, 2}} = Buffer.jump_to_local_mark(buffer, "a", :exact)

    :ok = Buffer.undo(buffer)
    assert Buffer.content(buffer) == "aaa\nagent\nmarked\nzzz"
    assert {:ok, _, {2, 2}} = Buffer.jump_to_local_mark(buffer, "a", :exact)
  end

  test "selective undo removes the actual inserted line rather than an equal line later in the document" do
    buffer = start_supervised!({Buffer, content: "same\nsame\nz"})
    :ok = Buffer.move_to(buffer, {1, 2})
    :ok = Buffer.set_local_mark(buffer, "a")
    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_lines_above(buffer, "same\n")
    :ok = Buffer.move_to(buffer, {3, 1})
    :ok = Buffer.insert_text(buffer, "\nagent", EditSource.minga("task", "step"))

    assert {:ok, _, {2, 2}} = Buffer.jump_to_local_mark(buffer, "a", :exact)
    :ok = Buffer.undo(buffer)
    assert Buffer.content(buffer) == "same\nsame\nz\nagent"
    assert {:ok, _, {1, 2}} = Buffer.jump_to_local_mark(buffer, "a", :exact)
  end
end
