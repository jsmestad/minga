defmodule Minga.Buffer.ConflictIndex do
  @moduledoc """
  Incrementally maintained merge conflict coordinates for one buffer.

  The index stores marker lines and lightweight regions. An edit scans only the replaced lines, shifts later markers, and rebuilds region structure from the marker sequence. Conflict side text stays in the document and is read only when a resolution command needs it.
  """

  alias Minga.Buffer.Document
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Lines
  alias Minga.Git.MergeConflict.Entry
  alias Minga.Git.MergeConflict.Marker

  @type marker :: {line :: non_neg_integer(), {Marker.kind(), pos_integer()}}

  @enforce_keys [:markers, :entries]
  defstruct markers: [], entries: []

  @type t :: %__MODULE__{markers: [marker()], entries: [Entry.t()]}

  @marker_prefixes [start: "<<<<<<<", base: "|||||||", separator: "=======", end: ">>>>>>>"]
  @line_start_marker_patterns for {_kind, prefix} <- @marker_prefixes, do: "\n" <> prefix
  @marker_prefix_bytes 7

  @doc """
  Builds the initial index from a document.

  Documents where no line starts with a marker prefix return an empty index without splitting lines.
  """
  @spec new(Document.t()) :: t()
  def new(%Document{} = document) do
    if marker_line?(document) do
      markers = marker_lines(document, 0, Document.line_count(document) - 1)
      %__MODULE__{markers: markers, entries: parse_entries(document, markers)}
    else
      %__MODULE__{markers: [], entries: []}
    end
  end

  @doc "Updates the index after one edit."
  @spec apply_edit(t(), Document.t(), EditDelta.t()) :: t()
  def apply_edit(%__MODULE__{} = index, %Document{} = document, %EditDelta{} = delta) do
    {start_line, _start_column} = delta.start_position
    {old_end_line, _old_end_column} = delta.old_end_position
    {new_end_line, _new_end_column} = delta.new_end_position
    line_shift = new_end_line - old_end_line

    markers =
      update_markers(index.markers, document, start_line, old_end_line, new_end_line, line_shift)

    %__MODULE__{markers: markers, entries: parse_entries(document, markers)}
  end

  @doc "Returns the indexed conflict entries."
  @spec entries(t()) :: [Entry.t()]
  def entries(%__MODULE__{entries: entries}), do: entries

  @doc "Returns the conflict count."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{entries: entries}), do: length(entries)

  @spec update_markers(
          [marker()],
          Document.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          integer()
        ) :: [marker()]
  defp update_markers(markers, document, start_line, old_end_line, new_end_line, line_shift) do
    prefix = Enum.take_while(markers, fn {line, _kind} -> line < start_line end)

    changed = marker_lines(document, start_line, new_end_line)

    suffix =
      markers
      |> Enum.drop_while(fn {line, _kind} -> line <= old_end_line end)
      |> Enum.map(fn {line, kind} -> {line + line_shift, kind} end)

    prefix ++ changed ++ suffix
  end

  @spec parse_entries(Document.t(), [marker()]) :: [Entry.t()]
  defp parse_entries(document, markers),
    do: do_parse_entries(document, markers, []) |> Enum.reverse()

  @spec do_parse_entries(Document.t(), [marker()], [Entry.t()]) :: [Entry.t()]
  defp do_parse_entries(_document, [], acc), do: acc

  defp do_parse_entries(document, [{start_line, {:start, width}} | rest], acc) do
    case find_separator(rest, width, nil) do
      {:ok, base_line, separator_line, after_separator} ->
        finish_entry(
          document,
          {start_line, width},
          base_line,
          separator_line,
          after_separator,
          rest,
          acc
        )

      :error ->
        acc
    end
  end

  defp do_parse_entries(document, [_marker | rest], acc),
    do: do_parse_entries(document, rest, acc)

  @spec find_separator([marker()], pos_integer(), non_neg_integer() | nil) ::
          {:ok, non_neg_integer() | nil, non_neg_integer(), [marker()]} | :error
  defp find_separator([], _width, _base_line), do: :error

  defp find_separator([{line, {:separator, width}} | rest], width, base_line),
    do: {:ok, base_line, line, rest}

  defp find_separator([{line, {:base, width}} | rest], width, nil),
    do: find_separator(rest, width, line)

  defp find_separator([_marker | rest], width, base_line),
    do: find_separator(rest, width, base_line)

  @spec finish_entry(
          Document.t(),
          {non_neg_integer(), pos_integer()},
          non_neg_integer() | nil,
          non_neg_integer(),
          [marker()],
          [marker()],
          [Entry.t()]
        ) :: [Entry.t()]
  defp finish_entry(
         document,
         {start_line, width},
         base_line,
         separator_line,
         after_separator,
         rest,
         acc
       ) do
    case Enum.find(after_separator, fn {_line, marker} -> marker == {:end, width} end) do
      {end_line, {:end, ^width}} ->
        entry =
          Entry.new(
            start_line,
            base_line,
            separator_line,
            end_line,
            marker_label(document, start_line, width),
            optional_marker_label(document, base_line, width),
            marker_label(document, end_line, width)
          )

        remaining = Enum.drop_while(rest, fn {line, _kind} -> line <= end_line end)
        do_parse_entries(document, remaining, [entry | acc])

      nil ->
        acc
    end
  end

  # Search the gap halves in place; only the small boundary window may need a copy.
  # Separate single-pattern searches avoid the per-byte cost of the multi-pattern matcher.
  @spec marker_line?(Document.t()) :: boolean()
  defp marker_line?(document) do
    size = Document.content_byte_size(document)
    gap = Document.cursor_offset(document)
    window_before = min(gap, @marker_prefix_bytes)
    window_size = window_before + min(size - gap, @marker_prefix_bytes)
    first_bytes = Document.slice_byte_range(document, 0, min(size, @marker_prefix_bytes))

    marker_prefix?(first_bytes) or
      line_start_marker?(Document.slice_byte_range(document, 0, gap)) or
      line_start_marker?(Document.slice_byte_range(document, gap, size - gap)) or
      line_start_marker?(Document.slice_byte_range(document, gap - window_before, window_size))
  end

  @spec line_start_marker?(binary()) :: boolean()
  defp line_start_marker?(segment),
    do: Enum.any?(@line_start_marker_patterns, &(:binary.match(segment, &1) != :nomatch))

  @spec marker_label(Document.t(), non_neg_integer(), pos_integer()) :: String.t()
  defp marker_label(document, line, width) do
    <<_marker::binary-size(^width), label::binary>> = Lines.fetch(document, line)
    String.trim(label)
  end

  @spec optional_marker_label(Document.t(), non_neg_integer() | nil, pos_integer()) ::
          String.t() | nil
  defp optional_marker_label(_document, nil, _width), do: nil
  defp optional_marker_label(document, line, width), do: marker_label(document, line, width)

  @spec marker_lines(Document.t(), non_neg_integer(), non_neg_integer()) :: [marker()]
  defp marker_lines(document, first, last) do
    size = Document.content_byte_size(document)

    first..min(last, Document.line_count(document) - 1)//1
    |> Enum.reduce([], fn line, markers ->
      start = Lines.start_of(document, line)

      # None of the marker prefixes contains a line break, so a short line cannot match across one.
      count = min(size - start, @marker_prefix_bytes)
      prefix = Document.slice_byte_range(document, start, count)

      marker = if marker_prefix?(prefix), do: Marker.classify(Lines.fetch(document, line))

      case marker do
        {kind, width, _label} -> [{line, {kind, width}} | markers]
        nil -> markers
      end
    end)
    |> Enum.reverse()
  end

  @spec marker_prefix?(String.t()) :: boolean()
  for {_kind, prefix} <- @marker_prefixes do
    defp marker_prefix?(unquote(prefix)), do: true
  end

  defp marker_prefix?(_line), do: false
end
