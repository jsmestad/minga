defmodule MingaEditor.Commands.BufferManagementGlobalTest do
  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers, only: [command_state: 1, start_buffer: 1]

  alias Minga.Buffer
  alias Minga.Command.Parser
  alias MingaEditor.Commands.BufferManagement

  test "the final line separator does not create an extra matching row" do
    for content <- ["keep\n", "keep\r\n", "keep"] do
      buffer = start_buffer(content)
      execute_ex(buffer, "g/^$/.normal dd")
      assert Buffer.content(buffer) == content
    end
  end

  test "global matches actual blank rows between and at the end of terminated lines" do
    for {content, expected} <- [
          {"keep\n\nstay\n\n", "keep\nstay\n"},
          {"keep\r\n\r\nstay\r\n\r\n", "keep\r\nstay\r\n"},
          {"\n", ""},
          {"\r\n", ""}
        ] do
      buffer = start_buffer(content)
      execute_ex(buffer, "g/^$/.normal dd")
      assert Buffer.content(buffer) == expected
    end
  end

  test "global matches a CRLF line body without stripping an unterminated literal carriage return" do
    for {content, expected} <- [
          {"drop\r\nkeep\r\n", "keep\r\n"},
          {"keep\ndrop", "keep"},
          {"keep\ndrop\r", "keep\ndrop\r"},
          {"drop\r\r\nkeep\r\n", "drop\r\r\nkeep\r\n"}
        ] do
      buffer = start_buffer(content)
      execute_ex(buffer, "g/^drop$/.normal dd")
      assert Buffer.content(buffer) == expected
    end
  end

  test "the empty document has one genuine matching line" do
    buffer = start_buffer("")

    execute_ex(buffer, "g/^$/.normal iX")

    assert Buffer.content(buffer) == "X"
  end

  test "multi-line deletes skip matches removed by an earlier iteration" do
    buffer = start_buffer("head\nhit one\nhit two\nneighbor\nhit three\nfoot")

    execute_ex(buffer, "g/^hit/.normal 2dd")

    assert Buffer.content(buffer) == "head\nneighbor"
  end

  test "edits before the addressed line follow surviving matches without visiting their neighbors" do
    buffer = start_buffer("head\nhit one\nhit two\nneighbor\nhit three\nfoot")

    execute_ex(buffer, "g/^hit/.normal kdd")

    assert Buffer.content(buffer) == "hit two\nhit three\nfoot"
  end

  test "linewise paste never adds newly created matches to the traversal" do
    buffer = start_buffer("head\nhit one\nhit two\nneighbor\nhit three\nfoot")

    execute_ex(buffer, "g/^hit/.normal yyP")

    assert Buffer.content(buffer) ==
             "head\nhit one\nhit one\nhit two\nhit two\nneighbor\nhit three\nhit three\nfoot"
  end

  test "undo follows the surviving duplicate line instead of inferring which duplicate vanished" do
    buffer = start_buffer("hit\nneighbor")
    Buffer.move_to(buffer, {1, 0})
    Buffer.insert_text(buffer, "X")
    Buffer.break_undo_coalescing(buffer)
    Buffer.move_to(buffer, {0, 0})
    Buffer.insert_lines_above(buffer, "hit\n")
    Buffer.break_undo_coalescing(buffer)

    execute_ex(buffer, "g/^hit/.normal u")

    assert Buffer.content(buffer) == "hit\nneighbor"
  end

  test "a surviving original line remains addressed even after its text ceases matching" do
    buffer = start_buffer("head\nhit one\nhit two\nneighbor\nhit three\nfoot")

    execute_ex(buffer, "g/^hit/.normal jrX")

    assert Buffer.content(buffer) == "head\nhit one\nXit two\nXeighbor\nhit three\nXoot"
  end

  test "joining another original match into the current line consumes its identity" do
    buffer = start_buffer("head\nhit one\nhit two\nneighbor\nhit three\nfoot")

    execute_ex(buffer, "g/^hit/.normal J")

    assert Buffer.content(buffer) == "head\nhit one hit two\nneighbor\nhit three foot"
  end

  test "non-mutating traversal finishes on its last original match in top-down order" do
    content = "head\nhit one\nneighbor\nhit two\nfoot"
    buffer = start_buffer(content)

    execute_ex(buffer, "g/^hit/.normal l")

    assert Buffer.content(buffer) == content
    assert Buffer.cursor(buffer) == {3, 1}
  end

  defp execute_ex(buffer, input) do
    BufferManagement.execute(command_state(buffer), {:execute_ex_command, Parser.parse(input)})
  end
end
