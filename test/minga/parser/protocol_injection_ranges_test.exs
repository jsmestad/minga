defmodule Minga.Parser.ProtocolInjectionRangesTest do
  @moduledoc """
  Decoding `injection_ranges` (0x34), whose count is a u32: nested regions are all reported, so a large Markdown file can send more ranges than a u16 counts (#4524).
  """

  use ExUnit.Case, async: true

  alias Minga.Language.Highlight.InjectionRange
  alias Minga.Parser.Protocol
  alias Minga.Protocol.Opcodes

  defp frame(buffer_id, ranges, count \\ nil) do
    body =
      for {start_byte, end_byte, language} <- ranges, into: <<>> do
        <<start_byte::32, end_byte::32, byte_size(language)::16, language::binary>>
      end

    <<Opcodes.injection_ranges(), buffer_id::32, count || length(ranges)::32, body::binary>>
  end

  test "more ranges than a u16 counts decode in order" do
    ranges =
      for i <- 0..70_000, do: {i, i + 1, if(rem(i, 3) == 0, do: "markdown_inline", else: "html")}

    assert {:ok, {:injection_ranges, 7, decoded}} = Protocol.decode_event(frame(7, ranges))
    assert decoded == for({s, e, language} <- ranges, do: InjectionRange.new(s, e, language))
  end

  test "an empty list decodes, and replaces the ranges the BEAM holds" do
    assert {:ok, {:injection_ranges, 3, []}} = Protocol.decode_event(frame(3, []))
  end

  test "a count that disagrees with the ranges that follow is malformed, never a crash" do
    ranges = [{0, 4, "html"}, {5, 9, "css"}]

    assert {:error, :malformed} = Protocol.decode_event(frame(1, ranges, 3))
    assert {:error, :malformed} = Protocol.decode_event(frame(1, ranges, 1))
    assert {:error, :malformed} = Protocol.decode_event(frame(1, ranges, 0xFFFF_FFFF))

    truncated = binary_part(frame(1, ranges), 0, byte_size(frame(1, ranges)) - 2)
    assert {:error, :malformed} = Protocol.decode_event(truncated)
  end
end
