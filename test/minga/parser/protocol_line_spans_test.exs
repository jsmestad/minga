defmodule Minga.Parser.ProtocolLineSpansTest do
  @moduledoc """
  Framing of the parser's `highlight_line_spans` message (#4475).

  The decoder checks the line count, every line's record count and the total length, and slices one binary per line without decoding a record.
  """

  use ExUnit.Case, async: true

  alias Minga.Parser.Protocol
  alias Minga.Protocol.Opcodes

  @op Opcodes.highlight_line_spans()

  defp record(start_col, end_col, width, flags \\ 0),
    do: <<start_col::32, end_col::32, width::32, 1::16, 2::16, 0::16, flags::8>>

  defp frame(lines) do
    body =
      for records <- lines,
          into: <<>>,
          do: <<length(records)::32, IO.iodata_to_binary(records)::binary>>

    <<@op, 7::32, 3::32, length(lines)::32, body::binary>>
  end

  describe "decode_event/1 for highlight_line_spans" do
    test "returns one binary per line, holding that line's records in order" do
      a = record(0, 0xFFFF_FFFF, 9, 2)
      b = record(4, 6, 2)
      c = record(0, 3, 9, 1)

      assert {:ok, {:highlight_line_spans, 7, 3, lines}} =
               Protocol.decode_event(frame([[a, b], [], [c]]))

      assert lines == {a <> b, "", c}
    end

    test "a frame with zero lines decodes to an empty tuple" do
      assert {:ok, {:highlight_line_spans, 7, 3, {}}} = Protocol.decode_event(frame([]))
    end

    test "every line of an empty highlight is present with no records" do
      assert {:ok, {:highlight_line_spans, 7, 3, {"", "", ""}}} =
               Protocol.decode_event(frame([[], [], []]))
    end

    test "rejects every truncation, trailing bytes, and counts that disagree with the bytes" do
      payload = frame([[record(0, 2, 2), record(3, 5, 2)], [], [record(0, 1, 1)]])

      for size <- 13..(byte_size(payload) - 1) do
        truncated = binary_part(payload, 0, size)
        assert Protocol.decode_event(truncated) == {:error, :malformed}, "accepted #{size} bytes"
      end

      assert Protocol.decode_event(payload <> <<0>>) == {:error, :malformed}

      <<head::binary-size(9), _line_count::32, body::binary>> = payload
      assert Protocol.decode_event(<<head::binary, 2::32, body::binary>>) == {:error, :malformed}
      assert Protocol.decode_event(<<head::binary, 4::32, body::binary>>) == {:error, :malformed}

      assert Protocol.decode_event(<<head::binary, 0xFFFF_FFFF::32, body::binary>>) ==
               {:error, :malformed}

      <<prefix::binary-size(13), _count::32, rest::binary>> = payload

      assert Protocol.decode_event(<<prefix::binary, 1::32, rest::binary>>) ==
               {:error, :malformed}

      assert Protocol.decode_event(<<prefix::binary, 3::32, rest::binary>>) ==
               {:error, :malformed}

      assert Protocol.decode_event(<<prefix::binary, 0xFFFF_FFFF::32, rest::binary>>) ==
               {:error, :malformed}
    end

    test "a header shorter than the line count is not a line spans event" do
      assert Protocol.decode_event(<<@op, 7::32, 3::32>>) == :unknown
    end

    test "lines longer than 64 bytes are slices of the payload, not copies" do
      # The BEAM copies a slice of 64 bytes or less into its own small binary, so the long lines prove sharing.
      long = Enum.map(1..4, &record(&1, &1 + 1, 1))
      payload = frame([long, [record(0, 1, 1)], long])

      assert {:ok, {:highlight_line_spans, _id, _version, {first, short, last}}} =
               Protocol.decode_event(payload)

      assert byte_size(first) == 4 * 19
      assert :binary.referenced_byte_size(first) == byte_size(payload)
      assert :binary.referenced_byte_size(last) == byte_size(payload)
      assert short == record(0, 1, 1)
    end
  end
end
