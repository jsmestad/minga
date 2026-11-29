defmodule Minga.Buffer.DecorationsByByteTest do
  @moduledoc """
  `Minga.Buffer.Process.batch_decorations_by_byte/2` places byte offsets where splitting the whole content placed
  them, so callers that used to read the content get the same positions without reading it.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Decorations
  alias Minga.Core.Unicode

  property "the resolver gives the position a split of the content gives, CRLF and multi-byte text included" do
    check all(
            content <- string([?a, ?\s, ?\n, ?\r, ?é, ?→, 0x0301], max_length: 60),
            offsets <-
              list_of(integer(0..(byte_size(content) + 4)), min_length: 1, max_length: 12)
          ) do
      buffer = start_supervised!({BufferProcess, content: content}, id: make_ref())
      test_pid = self()

      :ok =
        BufferProcess.batch_decorations_by_byte(buffer, fn decs, position_at ->
          send(test_pid, {:positions, Enum.map(offsets, position_at)})
          decs
        end)

      assert_receive {:positions, positions}
      lines = String.split(content, "\n")
      assert positions == Enum.map(offsets, &Unicode.position_at_byte_offset(lines, &1))
    end
  end

  test "decorations the function adds are installed in one batch" do
    buffer = start_supervised!({BufferProcess, content: "ab\r\ncdé\nfg"})

    :ok =
      BufferProcess.batch_decorations_by_byte(buffer, fn decs, position_at ->
        {_id, decs} =
          Decorations.add_conceal(decs, position_at.(4), position_at.(8), group: :test)

        decs
      end)

    assert [%{start_pos: {1, 0}, end_pos: {1, 3}, group: :test}] =
             BufferProcess.decorations(buffer).conceal_ranges
  end
end
