defmodule Minga.Language.Highlight.LineSpans do
  @moduledoc """
  The record format of the parser's `highlight_line_spans` message: one highlight result's spans grouped by line, each clipped to its line (#4475).

  The parser sends this message right after `highlight_spans`, for the same spans. `Minga.Parser.Protocol` checks its framing and slices it into a tuple with one binary per line, in line order, without decoding a record. A line's binary is its records back to back, `record_size/0` bytes each, and is empty when no span touches the line. Because a line's binary describes every span on it and only by columns, an unchanged line has the same bytes in two results, wherever it moved in the document.

  ## Lines

  Lines are split at `\\n` only, as `Minga.Buffer.Document` counts them: there is one line more than there are `\\n` bytes, so an empty text has one line and a text ending in `\\n` has an empty last line. A line runs from its start up to and including its `\\n`; the `\\r` of a CRLF ending is an ordinary byte of the line. Columns are byte offsets from the line's start.

  ## Records

  Each record is 19 bytes, big-endian:

      start_col:u32  end_col:u32  width:u32  capture_id:u16  pattern_index:u16  layer:u16  flags:u8

  A span has a record on the line where it starts and on every later line that starts before the span's end:

    * On its first line, `start_col` is the span's start column. On later lines it is 0 and flag bit 0 (`continued_above`) is set.
    * On its last line, `end_col` is the span's end column. A span that ends exactly at the start of a line therefore has no record on that line, and its `end_col` on the line before counts the `\\n`. On every other line `end_col` is `0xFFFFFFFF` and flag bit 1 (`continues_below`) is set.
    * A zero-width span has one record, on its start line, with `start_col == end_col`.
    * `width` is the whole span's byte width on every record. `capture_id`, `pattern_index` and `layer` are those of the span.

  Within a line, records keep the order of the spans in `highlight_spans`, which are sorted by start byte: the records of spans that started on earlier lines come first, then those of spans starting on the line.

  `Minga.Language.Highlight.LineSpans.Record` is the decoded form of one record.
  """

  import Bitwise

  alias Minga.Language.Highlight.LineSpans.Record
  alias Minga.Language.Highlight.Span

  @record_size 19
  @continued_above 0x01

  @typedoc "One line's records, back to back, `record_size/0` bytes each."
  @type line :: binary()

  @typedoc "Every line's records, in line order, as `Minga.Parser.Protocol` slices them from one message."
  @type lines :: tuple()

  @doc "Bytes of one record on the wire."
  @spec record_size() :: pos_integer()
  def record_size, do: @record_size

  @doc """
  Decodes one line's records, in order.

  Raises `ArgumentError` unless the binary is a whole number of records, which every line sliced by `Minga.Parser.Protocol` is.
  """
  @spec records(line()) :: [Record.t()]
  def records(line) when is_binary(line), do: decode_records(line, [])

  @doc """
  Rebuilds the absolute spans of a result from its lines and the text it was parsed from.

  The result equals the spans of the `highlight_spans` message sent with these lines, in the same order. Only records that start a span are read: each gives a span from the line's start plus `start_col`, `width` bytes long. This exists to check the equivalence of the two messages, here and in later slices' tests; the editor does not expand lines.

  Returns `{:error, :line_count_mismatch}` when `text` has a different number of lines than `lines`.
  """
  @spec expand(lines(), String.t()) :: {:ok, [Span.t()]} | {:error, :line_count_mismatch}
  def expand(lines, text) when is_tuple(lines) and is_binary(text) do
    starts = [0 | for({at, 1} <- :binary.matches(text, "\n"), do: at + 1)]
    expand_lines(lines, 0, starts, [])
  end

  @spec expand_lines(lines(), non_neg_integer(), [non_neg_integer()], [Span.t()]) ::
          {:ok, [Span.t()]} | {:error, :line_count_mismatch}
  defp expand_lines(lines, index, [], acc) when index == tuple_size(lines),
    do: {:ok, Enum.reverse(acc)}

  defp expand_lines(lines, index, [line_start | starts], acc) when index < tuple_size(lines),
    do: expand_lines(lines, index + 1, starts, expand_line(elem(lines, index), line_start, acc))

  defp expand_lines(_lines, _index, _starts, _acc), do: {:error, :line_count_mismatch}

  @spec decode_records(binary(), [Record.t()]) :: [Record.t()]
  defp decode_records(<<>>, acc), do: Enum.reverse(acc)

  defp decode_records(
         <<start_col::32, end_col::32, width::32, capture_id::16, pattern_index::16, layer::16,
           flags::8, rest::binary>>,
         acc
       ) do
    record = Record.new(start_col, end_col, width, capture_id, pattern_index, layer, flags)
    decode_records(rest, [record | acc])
  end

  defp decode_records(rest, _acc) do
    raise ArgumentError,
          "a line's records are #{@record_size} bytes each, #{byte_size(rest)} bytes are left over"
  end

  @spec expand_line(binary(), non_neg_integer(), [Span.t()]) :: [Span.t()]
  defp expand_line(<<>>, _line_start, acc), do: acc

  defp expand_line(
         <<start_col::32, _end_col::32, width::32, capture_id::16, pattern_index::16, layer::16,
           flags::8, rest::binary>>,
         line_start,
         acc
       )
       when band(flags, @continued_above) == 0 do
    start_byte = line_start + start_col
    span = Span.new(start_byte, start_byte + width, capture_id, pattern_index, layer)
    expand_line(rest, line_start, [span | acc])
  end

  defp expand_line(<<_continued::binary-size(@record_size), rest::binary>>, line_start, acc),
    do: expand_line(rest, line_start, acc)
end
