defmodule MingaEditor.Commands.BufferManagementRangeTest do
  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers, only: [command_state: 1, start_buffer: 1]

  alias Minga.Buffer
  alias Minga.Command.Parser
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Shell.Traditional.NoticeWorkflow

  test "sort changes only the selected lines and keeps the final newline" do
    buffer = start_buffer("z head\npear\napple\nlime\na foot\n")

    state = execute_ex(buffer, "2,4sort")

    assert Buffer.content(buffer) == "z head\napple\nlime\npear\na foot\n"
    assert NoticeWorkflow.message(state) == "Sorted lines 2-4"
  end

  test "whole-file sort orders real lines without moving the final terminator" do
    for {source, expected} <- [
          {"pear\napple\n", "apple\npear\n"},
          {"pear\r\napple\r\n", "apple\r\npear\r\n"},
          {"pear\r\napple", "apple\r\npear"},
          {"z\r\na\nm\r\n", "a\r\nm\nz\r\n"},
          {"pear\n\napple\n", "\napple\npear\n"}
        ] do
      buffer = start_buffer(source)
      execute_ex(buffer, "%sort")
      assert Buffer.content(buffer) == expected
      Buffer.undo(buffer)
      assert Buffer.content(buffer) == source
    end
  end

  test "unique sort compares row text, not its separator, including at unterminated EOF" do
    buffer = start_buffer("head\npear\r\napple\r\npear")
    execute_ex(buffer, "2,4sort u")
    assert Buffer.content(buffer) == "head\napple\r\npear"
  end

  test "an unchanged sort creates no undo entry and a phantom EOF address is rejected" do
    buffer = start_buffer("apple\npear\n")
    version = Buffer.version(buffer)
    execute_ex(buffer, "sort")
    assert Buffer.version(buffer) == version
    state = execute_ex(buffer, "1,3sort")
    assert NoticeWorkflow.message(state) == "Invalid range: 1,3"
    assert Buffer.content(buffer) == "apple\npear\n"
  end

  test "a stale Visual sort or a read-only file reports refusal instead of sorting" do
    buffer = start_buffer("pear\napple\n")
    visual = Minga.Mode.CommandState.for_visual(buffer, Buffer.version(buffer), 0, 1)

    state =
      MingaEditor.CommandStateHelpers.command_state(buffer, mode: :command, mode_state: visual)

    Buffer.insert_text(buffer, "new\n")
    refused = BufferManagement.execute(state, {:execute_ex_command, {:sort, :visual, []}})
    assert NoticeWorkflow.message(refused) =~ "Select the lines again"
    assert Buffer.content(buffer) == "new\npear\napple\n"

    Buffer.set_read_only(buffer, true)
    assert NoticeWorkflow.message(execute_ex(buffer, "sort")) =~ "read-only"
    assert Buffer.content(buffer) == "new\npear\napple\n"
  end

  test "sort nru reverses numeric ties before removing identical lines" do
    content = "head\n 2 first\n2 second\n2 third\n 2 first\n10 high\nplain\n-3 low\nfoot\n"
    buffer = start_buffer(content)

    execute_ex(buffer, "2,8sort nru")

    expected = "head\n10 high\n 2 first\n2 third\n2 second\nplain\n-3 low\nfoot\n"
    assert Buffer.content(buffer) == expected
  end

  test "global applies a nested command only to lines matching the regex" do
    buffer = start_buffer("hit 1\nhit 3\nbefore hit 2\nhit 2")

    execute_ex(buffer, "g/^hit [12]$/.normal rX")

    assert Buffer.content(buffer) == "Xit 1\nhit 3\nbefore hit 2\nXit 2"
  end

  test "global treats an invalid regex as a literal substring" do
    buffer = start_buffer("a[b\nabc\n[d\n")

    execute_ex(buffer, "g/[/.normal rX")

    assert Buffer.content(buffer) == "X[b\nabc\nXd\n"
  end

  test "global reports a miss without moving the cursor or running the nested command" do
    content = "no match\nmatch no\n"
    buffer = start_buffer(content)
    Buffer.move_to(buffer, {1, 2})

    state = execute_ex(buffer, "g/^match$/.normal dd")

    assert Buffer.content(buffer) == content
    assert Buffer.cursor(buffer) == {1, 2}
    assert NoticeWorkflow.message(state) == "Pattern not found: ^match$"
  end

  test "global deletes original matching lines and keeps their nonmatching neighbors" do
    buffer = start_buffer("head\nhit one\nfirst neighbor\nhit two\nsecond neighbor\nfoot")

    execute_ex(buffer, "g/^hit/.normal dd")

    assert Buffer.content(buffer) == "head\nfirst neighbor\nsecond neighbor\nfoot"
  end

  test "normal runs a key sequence on the selected lines and carries mode state between them" do
    buffer = start_buffer("head\nalpha\nbeta\nfoot\n")

    # The first x deletes; the second x is the replacement requested by the first r.
    state = execute_ex(buffer, "2,3normal xr")

    assert Buffer.content(buffer) == "head\nlpha\nxeta\nfoot\n"
    assert NoticeWorkflow.message(state) == "Normal executed on 2-3"
  end

  test "normal rejects an invalid range without moving the cursor or editing" do
    content = "head\nalpha\nbeta\nfoot\n"
    buffer = start_buffer(content)
    Buffer.move_to(buffer, {2, 2})

    state = execute_ex(buffer, "2,8normal rX")

    assert Buffer.content(buffer) == content
    assert Buffer.cursor(buffer) == {2, 2}
    assert NoticeWorkflow.message(state) == "Invalid range: 2,8"
  end

  defp execute_ex(buffer, input) do
    BufferManagement.execute(command_state(buffer), {:execute_ex_command, Parser.parse(input)})
  end
end
