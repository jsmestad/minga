defmodule Minga.Buffer.Selection do
  @moduledoc """
  Owns editor selection semantics for document text.

  `Document` stores and mutates the gap buffer. This module decides what a characterwise or linewise selection means, then returns content or a new document from that selection.
  """

  alias Minga.Buffer.{Document, Lines, Position, Span}

  @enforce_keys [:kind, :span, :cursor]
  defstruct [:kind, :span, :cursor]

  @type kind :: :characterwise | :linewise
  @type t :: %__MODULE__{kind: kind(), span: Span.t(), cursor: Document.position()}

  @doc "Builds a characterwise selection between two editor positions."
  @spec characterwise(Document.t(), Document.position(), Document.position()) :: t()
  def characterwise(%Document{} = doc, from_pos, to_pos) do
    doc |> Lines.snapshot() |> characterwise_in(from_pos, to_pos)
  end

  @doc "Builds a characterwise selection against an existing line-indexed snapshot of a document."
  @spec characterwise_in(Lines.snapshot(), Document.position(), Document.position()) :: t()
  def characterwise_in({line_starts, text}, from_pos, to_pos) do
    text_size = byte_size(text)
    from_point = Position.point_in(line_starts, elem(from_pos, 0), elem(from_pos, 1), text_size)
    to_point = Position.point_in(line_starts, elem(to_pos, 0), elem(to_pos, 1), text_size)
    cursor = if from_point <= to_point, do: from_pos, else: to_pos

    %__MODULE__{
      kind: :characterwise,
      span: Span.characterwise(text, from_point, to_point),
      cursor: cursor
    }
  end

  @doc """
  Builds the characterwise selection that a range replacement covers, against an existing line-indexed snapshot.

  Each position is first clamped with `Minga.Buffer.Position.clamp_in/2`, so a column past its line's end means the line end and a line past the final line means the final line. The selection's cursor is then the start of its span.
  """
  @spec clamped_characterwise_in(Lines.snapshot(), Document.position(), Document.position()) ::
          t()
  def clamped_characterwise_in(snapshot, from_pos, to_pos) do
    characterwise_in(
      snapshot,
      Position.clamp_in(snapshot, from_pos),
      Position.clamp_in(snapshot, to_pos)
    )
  end

  @doc "Builds a linewise selection between two line numbers."
  @spec linewise(Document.t(), non_neg_integer(), non_neg_integer()) :: t()
  def linewise(%Document{} = doc, start_line, end_line) when start_line >= 0 and end_line >= 0 do
    {line_starts, text} = Lines.snapshot(doc)
    text_size = byte_size(text)
    total_lines = tuple_size(line_starts)
    {first_line, last_line} = ordered_lines(start_line, end_line)
    first_line = min(first_line, total_lines - 1)
    last_line = min(last_line, total_lines - 1)
    start_point = Lines.start(line_starts, first_line)
    stop_point = linewise_stop(line_starts, last_line, total_lines, text_size)
    remaining_lines = total_lines - (last_line - first_line + 1)

    # When the range ends at the final terminated row, the surviving EOF caret
    # is not a normal-mode cursor destination.
    remaining_lines =
      if last_line == total_lines - 2 and stop_point == text_size,
        do: remaining_lines - 1,
        else: remaining_lines

    cursor_line = min(first_line, max(0, remaining_lines - 1))

    %__MODULE__{
      kind: :linewise,
      span: Span.between(start_point, stop_point),
      cursor: {cursor_line, 0}
    }
  end

  @doc "Returns the selected text."
  @spec contents(Document.t(), t()) :: String.t()
  def contents(%Document{} = doc, %__MODULE__{span: %Span{start: start_point, stop: stop_point}}) do
    Document.slice_byte_range(doc, start_point, stop_point - start_point)
  end

  @doc "Returns the grapheme length of the selected text."
  @spec length(Document.t(), t()) :: non_neg_integer()
  def length(%Document{} = doc, %__MODULE__{} = selection) do
    doc |> contents(selection) |> String.length()
  end

  @doc "Returns the joined text for a linewise selection, without a trailing newline."
  @spec line_contents(Document.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  def line_contents(%Document{} = doc, start_line, end_line)
      when start_line >= 0 and end_line >= 0 do
    {first_line, last_line} = ordered_lines(start_line, end_line)
    count = last_line - first_line + 1
    doc |> Lines.slice(first_line, count) |> Enum.join("\n")
  end

  @doc """
  Returns the selected logical rows for a linewise register, each followed by LF.

  Only actual line terminators are converted. An unterminated final row,
  including any literal trailing CR, receives a synthetic LF afterwards.
  """
  @spec linewise_register_text(Document.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  def linewise_register_text(%Document{} = doc, start_line, end_line)
      when start_line >= 0 and end_line >= 0 do
    {first_line, last_line} = ordered_lines(start_line, end_line)
    final_line = Document.line_count(doc) - 1
    first = Lines.start_of(doc, first_line)

    stop =
      if last_line < final_line,
        do: Lines.start_of(doc, last_line + 1),
        else: Document.content_byte_size(doc)

    text =
      doc
      |> Document.slice_byte_range(first, stop - first)
      |> :binary.replace("\r\n", "\n", [:global])

    if last_line < final_line, do: text, else: text <> "\n"
  end

  @doc "Deletes a selection and places the cursor where that selection began."
  @spec delete(Document.t(), t()) :: Document.t()
  def delete(%Document{} = doc, %__MODULE__{} = selection) do
    {new_doc, _span} = delete_with_span(doc, selection)
    new_doc
  end

  @doc """
  Deletes a selection and returns the updated document and the removed byte span.

  A linewise deletion ending at an unterminated EOF removes the preceding
  line terminator, if present. A terminated file retains the preceding
  terminator, unless only the empty EOF position is selected.
  The returned span uses points in the original document.
  """
  @spec delete_with_span(Document.t(), t()) :: {Document.t(), Span.t()}
  def delete_with_span(%Document{} = doc, %__MODULE__{} = selection) do
    span = deletion_span(doc, selection)

    new_doc =
      doc
      |> Document.content()
      |> Span.delete(span)
      |> Document.new()
      |> Document.move_to(selection.cursor)

    {new_doc, span}
  end

  @doc "Clears one line and leaves an empty line behind."
  @spec clear_line(Document.t(), non_neg_integer()) :: {String.t(), Document.t()}
  def clear_line(%Document{} = doc, line) when line >= 0 do
    case Lines.fetch(doc, line) do
      nil ->
        {"", doc}

      "" ->
        {"", Document.move_to(doc, {line, 0})}

      text ->
        {text,
         delete(doc, characterwise(doc, {line, 0}, {line, Position.last_character_on_line(text)}))}
    end
  end

  @spec ordered_lines(non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp ordered_lines(start_line, end_line) do
    if start_line <= end_line, do: {start_line, end_line}, else: {end_line, start_line}
  end

  @spec linewise_stop(Lines.line_starts(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp linewise_stop(line_starts, line, total_lines, _text_size) when line + 1 < total_lines do
    Lines.start(line_starts, line + 1)
  end

  defp linewise_stop(_line_starts, _line, _total_lines, text_size), do: text_size

  @spec deletion_span(Document.t(), t()) :: Span.t()
  defp deletion_span(doc, %__MODULE__{
         kind: :linewise,
         span: %Span{start: start, stop: stop} = span
       })
       when start > 0 do
    if stop == Document.content_byte_size(doc) and
         (start == stop or not Document.ends_with_newline?(doc)) and
         Document.byte_at(doc, start - 1) == ?\n do
      separator_size = if start >= 2 and Document.byte_at(doc, start - 2) == ?\r, do: 2, else: 1
      Span.between(start - separator_size, stop)
    else
      span
    end
  end

  defp deletion_span(_doc, %__MODULE__{span: span}), do: span
end
