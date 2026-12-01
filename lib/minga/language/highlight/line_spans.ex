defmodule Minga.Language.Highlight.LineSpans do
  @moduledoc """
  The record format of the parser's `highlight_line_spans` message: one highlight result's spans grouped by line, each clipped to its line (#4475).

  The parser sends this message once per highlight result, before the parse's `parse_complete`. `Minga.Parser.Protocol` checks its framing and slices it into a tuple with one binary per line, in line order, without decoding a record. A line's binary is its records back to back, `record_size/0` bytes each, and is empty when no span touches the line. Because a line's binary describes every span on it and only by columns, an unchanged line has the same bytes in two results, wherever it moved in the document.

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

  Within a line, records keep the order of the parser's spans, which are sorted by start byte: the records of spans that started on earlier lines come first, then those of spans starting on the line. So the k-th record continued from above on a line belongs to the same span as the k-th record that continues below on the line before.

  The parser always sets `continues_below` on a record whose `end_col` is `0xFFFFFFFF`. A store the editor edited (`edit/2`) can also hold such a record with `continues_below` clear: the span covers its line through the line break and ends where the next line starts, as `end_col` = line length + 1 would say.

  `Minga.Language.Highlight.LineSpans.Record` is the decoded form of one record.

  ## The store

  A `t()` holds one buffer's line binaries between results, so the editor can tell which lines changed without building styled segments for every line. Each line carries a revision stamp, and the store a revision counter that every change advances:

    * `replace/2` takes the next result for the same text and stamps only the lines whose bytes differ, plus every line past the shorter of the two line counts.
    * `reset/2` takes a result that cannot be compared line by line, and stamps every line.
    * `splice/2` follows a buffer edit: the lines an edit replaced become new lines, every one of them stamped. The first of them keeps its old records as a stale stand-in until the next result. Every other new line carries a continuation record for each span that continues below the line above it: the whole line, flagged continued above and continuing below, with the span's width, capture, pattern and layer, in the same order. So a line typed inside a string, heredoc or block comment paints and scopes as part of it until the result arrives, and the `continues_below` records of each line, in order, stay the `continued_above` records of the next line through the inserted lines.

  The stand-in describes the whole replaced line, so a single-line span an Enter cut in two leaves its tail on the new line uncovered until the result. A splice that deletes lines can leave the line after it with `continued_above` records that the stand-in does not continue, or the reverse; readers that walk up a span treat a count mismatch as a broken chain.

  `changed_since/2` returns the lines stamped after a revision. It reads the stamp tuple once, so it costs one comparison per line and allocates only the lines it returns. The store keeps no history: a revision older than a line's stamp only means that line changed at some point since then.

  The store always keeps the newest line binaries, even when they equal the old bytes, so only the newest result's binary stays referenced.
  """

  import Bitwise

  alias Minga.Buffer.EditDelta
  alias Minga.Language.Highlight.LineSpans.Record
  alias Minga.Language.Highlight.Span

  @record_size 19
  @continued_above 0x01
  @continues_below 0x02
  @line_end 0xFFFF_FFFF

  @typedoc "One line's records, back to back, `record_size/0` bytes each."
  @type line :: binary()

  @typedoc "Every line's records, in line order, as `Minga.Parser.Protocol` slices them from one message."
  @type lines :: tuple()

  @typedoc "A point in the store's history. Every change to the store moves to a later revision."
  @type revision :: non_neg_integer()

  @typedoc """
  One buffer's line binaries, each line's revision stamp, the newest revision, and how many lines have at least one record.
  """
  @type t :: %__MODULE__{
          lines: lines(),
          stamps: tuple(),
          revision: revision(),
          record_lines: non_neg_integer()
        }

  @enforce_keys [:lines, :stamps, :revision, :record_lines]
  defstruct @enforce_keys

  @doc "Returns a store of `line_count` lines with no records, every line stamped with revision 0."
  @spec new(non_neg_integer()) :: t()
  def new(line_count) when is_integer(line_count) and line_count >= 0 do
    %__MODULE__{
      lines: :erlang.make_tuple(line_count, <<>>),
      stamps: :erlang.make_tuple(line_count, 0),
      revision: 0,
      record_lines: 0
    }
  end

  @doc """
  Takes the next result for the text the store describes.

  A line is stamped with the new revision when its bytes differ from the stored line, and so is every line past the shorter of the two line counts. Other lines keep their stamps. Every line takes the new binary.
  """
  @spec replace(t(), lines()) :: t()
  def replace(%__MODULE__{lines: old, stamps: stamps, revision: revision}, lines)
      when is_tuple(lines) do
    next = revision + 1
    common = min(tuple_size(old), tuple_size(lines))
    {new_stamps, record_lines} = compare_lines(old, stamps, lines, common, next, 0, [], 0)

    %__MODULE__{
      lines: lines,
      stamps: new_stamps,
      revision: next,
      record_lines: record_lines
    }
  end

  @doc "Takes a result that cannot be compared with the stored lines, and stamps every line with the new revision."
  @spec reset(t(), lines()) :: t()
  def reset(%__MODULE__{revision: revision}, lines) when is_tuple(lines) do
    next = revision + 1

    %__MODULE__{
      lines: lines,
      stamps: :erlang.make_tuple(tuple_size(lines), next),
      revision: next,
      record_lines: count_record_lines(lines, tuple_size(lines) - 1, 0)
    }
  end

  @doc """
  Follows a buffer edit given as ascending, disjoint line splices that address the lines before it (`Minga.Buffer.EditDelta.line_splices/1`).

  Each splice's `delete_count` lines become `insert_count` lines. The first new line keeps the records of the first line it replaced, as a stale stand-in until the next result; each other new line carries one continuation record for every span that continues below the line above it. Every new line is stamped with the new revision. A splice that reaches past the stored lines replaces only the lines there are.
  """
  @spec splice(t(), [EditDelta.line_splice()]) :: t()
  def splice(%__MODULE__{} = store, []), do: store

  def splice(%__MODULE__{} = store, splices) when is_list(splices) do
    next = store.revision + 1

    {spliced, _shift} =
      Enum.reduce(splices, {%{store | revision: next}, 0}, fn splice, {store, shift} ->
        splice_one(store, splice, shift)
      end)

    spliced
  end

  @doc """
  Follows one buffer edit, given as its delta.

  Two edits are followed exactly, because the delta says at which column the line breaks:

    * A split: an insertion with a line break, at column `c` of line `L`. Line `L` becomes a head (its text before `c` and the inserted text up to the first line break), any inserted lines, and a tail (the inserted text after the last line break and the line's text from `c`). A record that ends at or before `c` stays on the head. A record that starts at or after `c` moves to the tail, its columns shifted by the tail's inserted text minus `c`. A record across `c` is cut: the head keeps it from its start, continuing below, every inserted line continues it, and the tail continues it from column 0 to its shifted end.
    * A join: an edit that deletes from column `c` of line `L` to column `d` of line `L + 1` and inserts text without a line break. The joined line holds the head's records, then the next line's, shifted by `c` plus the inserted text minus `d`. A span the deletion empties is dropped, a span that ended in the deleted text ends at `c`, a span that started in it starts after the inserted text, and the two records of a span that continued from `L` to `L + 1` become one. A join from column 0 can make a span from the line above end where the joined line starts; it then stops continuing on the line above, which is stamped too.

  Either way the new lines are stamped, record widths stay as they were until the next result (they only order precedence), and the `continues_below` records of each line, in order, stay the `continued_above` records of the next. Same-line edits and any other edit go through `splice/2` with `Minga.Buffer.EditDelta.line_splices/1`. Columns within a line are not shifted for text inserted or deleted on it.
  """
  @spec edit(t(), EditDelta.t()) :: t()
  def edit(%__MODULE__{} = store, %EditDelta{} = delta) do
    case exact_edit(store, delta) do
      {:ok, at, removed, inserted} ->
        install(%{store | revision: store.revision + 1}, at, removed, inserted)

      :inexact ->
        splice(store, EditDelta.line_splices([delta]))
    end
  end

  @spec exact_edit(t(), EditDelta.t()) :: {:ok, non_neg_integer(), [line()], [line()]} | :inexact
  defp exact_edit(
         %__MODULE__{lines: lines},
         %EditDelta{
           start_position: {line, col},
           old_end_position: {line, col},
           inserted_text: text
         }
       )
       when line < tuple_size(lines) do
    case :binary.matches(text, "\n") do
      [] ->
        :inexact

      breaks ->
        {last_break, 1} = :lists.last(breaks)
        old = elem(lines, line)
        {head, tail} = split_records(records(old), col, byte_size(text) - last_break - 1)
        between = List.duplicate(continuation(head), length(breaks) - 1)
        {:ok, line, [old], [head | between] ++ [tail]}
    end
  end

  defp exact_edit(
         %__MODULE__{lines: lines},
         %EditDelta{
           start_position: {line, col},
           old_end_position: {next, next_col},
           inserted_text: text
         }
       )
       when next == line + 1 and next < tuple_size(lines) do
    if String.contains?(text, "\n") do
      :inexact
    else
      head = records(elem(lines, line))
      tail = records(elem(lines, next))

      with {:ok, joined} <- join_records(head, tail, col, next_col, byte_size(text)) do
        end_above(lines, line, joined, [elem(lines, line), elem(lines, next)])
      end
    end
  end

  defp exact_edit(_store, _delta), do: :inexact

  # Distributes one line's records over the head and the tail of a split at column `col`; `shift` is the tail's
  # inserted text, which comes before the line's text from `col`.
  @spec split_records([Record.t()], non_neg_integer(), non_neg_integer()) :: {line(), line()}
  defp split_records(records, col, shift) do
    {head, tail} =
      Enum.reduce(records, {[], []}, fn record, {head, tail} ->
        case split_side(record, col) do
          :head ->
            {[record | head], tail}

          :tail ->
            {head, [moved(record, shift - col) | tail]}

          :both ->
            {[%{record | end_col: :line_end, continues_below: true} | head],
             [cut_tail(record, col, shift) | tail]}
        end
      end)

    {encode(Enum.reverse(head)), encode(Enum.reverse(tail))}
  end

  @spec split_side(Record.t(), non_neg_integer()) :: :head | :tail | :both
  defp split_side(%Record{end_col: end_col}, col) when is_integer(end_col) and end_col <= col,
    do: :head

  defp split_side(%Record{continued_above: false, start_col: start}, col) when start >= col,
    do: :tail

  defp split_side(%Record{}, _col), do: :both

  @spec moved(Record.t(), integer()) :: Record.t()
  defp moved(%Record{} = record, offset),
    do: %{
      record
      | start_col: record.start_col + offset,
        end_col: shift_end(record.end_col, offset)
    }

  @spec cut_tail(Record.t(), non_neg_integer(), non_neg_integer()) :: Record.t()
  defp cut_tail(%Record{} = record, col, shift),
    do: %{
      record
      | start_col: 0,
        end_col: shift_end(record.end_col, shift - col),
        continued_above: true
    }

  @spec shift_end(non_neg_integer() | :line_end, integer()) :: non_neg_integer() | :line_end
  defp shift_end(:line_end, _offset), do: :line_end
  defp shift_end(end_col, offset), do: end_col + offset

  # Joins the head's records, cut at `col`, with the next line's, cut at `next_col`, around `inserted` new bytes.
  # The head's continuing records pair in order with the next line's continued ones; a mismatch is not joined exactly.
  @spec join_records(
          [Record.t()],
          [Record.t()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:ok, [Record.t()]} | :inexact
  defp join_records(head, tail, col, next_col, inserted) do
    {continued, own} = Enum.split_with(tail, & &1.continued_above)

    if Enum.count(head, & &1.continues_below) == length(continued) do
      cut = %{
        col: col,
        next_col: next_col,
        after: col + inserted,
        offset: col + inserted - next_col
      }

      {joined, []} = Enum.flat_map_reduce(head, continued, &join_head(&1, &2, cut))
      moved = for record <- own, kept = join_tail(record, cut), do: kept
      {:ok, joined ++ moved}
    else
      :inexact
    end
  end

  # `col` and `next_col` bound the deleted text, `after` is where text that followed it starts, and `offset` moves a
  # column of the next line onto the joined line.
  @typep cut :: %{
           col: non_neg_integer(),
           next_col: non_neg_integer(),
           after: non_neg_integer(),
           offset: integer()
         }

  # A head record that ends by `col` stays; one that starts before `col` ends there; one inside the deleted text goes.
  # A continuing record takes its partner on the next line: it ends at `col` when the partner ends in the deleted
  # text, and otherwise becomes one record with the partner's shifted end.
  @spec join_head(Record.t(), [Record.t()], cut()) :: {[Record.t()], [Record.t()]}
  defp join_head(%Record{continues_below: true} = record, [partner | rest], cut) do
    before? = record.continued_above or record.start_col < cut.col

    cond do
      ends_by?(partner, cut.next_col) and before? ->
        {[%{record | end_col: cut.col, continues_below: false}], rest}

      ends_by?(partner, cut.next_col) ->
        {[], rest}

      true ->
        merged = %{
          record
          | start_col: if(before?, do: record.start_col, else: cut.after),
            end_col: shift_end(partner.end_col, cut.offset),
            continues_below: partner.continues_below
        }

        {[merged], rest}
    end
  end

  defp join_head(%Record{} = record, rest, cut) do
    cond do
      ends_by?(record, cut.col) ->
        {[record], rest}

      record.continued_above or record.start_col < cut.col ->
        {[%{record | end_col: cut.col}], rest}

      true ->
        {[], rest}
    end
  end

  # A next-line record that ends by `next_col` was deleted; one that starts before it starts after the inserted text.
  @spec join_tail(Record.t(), cut()) :: Record.t() | nil
  defp join_tail(%Record{} = record, cut) do
    cond do
      ends_by?(record, cut.next_col) ->
        nil

      record.start_col < cut.next_col ->
        %{record | start_col: cut.after, end_col: shift_end(record.end_col, cut.offset)}

      true ->
        moved(record, cut.offset)
    end
  end

  # A join from column 0 can cut a span that came from the line above so that it ends where the joined line starts.
  # Such a span has no record on the joined line, and on the line above it no longer continues below: it covers
  # that line through its line break, which `end_col` `:line_end` with `continues_below` clear says.
  @spec end_above(lines(), non_neg_integer(), [Record.t()], [line()]) ::
          {:ok, non_neg_integer(), [line()], [line()]} | :inexact
  defp end_above(lines, line, joined, removed) do
    ended =
      for {%Record{end_col: 0}, ordinal} <-
            joined |> Enum.filter(& &1.continued_above) |> Enum.with_index(),
          into: MapSet.new(),
          do: ordinal

    kept = Enum.reject(joined, &(&1.continued_above and &1.end_col == 0))

    cond do
      MapSet.size(ended) == 0 ->
        {:ok, line, removed, [encode(kept)]}

      line == 0 ->
        :inexact

      true ->
        above = lines |> elem(line - 1) |> records() |> stop_continuing(ended)
        {:ok, line - 1, [elem(lines, line - 1) | removed], [encode(above), encode(kept)]}
    end
  end

  # Clears `continues_below` on the continuing records at the given positions among the line's continuing records.
  @spec stop_continuing([Record.t()], MapSet.t(non_neg_integer())) :: [Record.t()]
  defp stop_continuing(records, ordinals) do
    {stopped, _next} =
      Enum.map_reduce(records, 0, fn
        %Record{continues_below: true} = record, ordinal ->
          if MapSet.member?(ordinals, ordinal),
            do: {%{record | continues_below: false}, ordinal + 1},
            else: {record, ordinal + 1}

        record, ordinal ->
          {record, ordinal}
      end)

    stopped
  end

  @spec ends_by?(Record.t(), non_neg_integer()) :: boolean()
  defp ends_by?(%Record{end_col: :line_end}, _col), do: false
  defp ends_by?(%Record{end_col: end_col}, col), do: end_col <= col

  @spec encode([Record.t()]) :: line()
  defp encode(records) do
    for %Record{} = r <- records, into: <<>> do
      end_col = if r.end_col == :line_end, do: @line_end, else: r.end_col

      flags =
        if(r.continued_above, do: @continued_above, else: 0) +
          if(r.continues_below, do: @continues_below, else: 0)

      <<r.start_col::32, end_col::32, r.width::32, r.capture_id::16, r.pattern_index::16,
        r.layer::16, flags::8>>
    end
  end

  @doc "Returns the lines stamped after `revision`, ascending."
  @spec changed_since(t(), revision()) :: [non_neg_integer()]
  def changed_since(%__MODULE__{stamps: stamps}, revision) when is_integer(revision),
    do: stamped_after(stamps, revision, tuple_size(stamps) - 1, [])

  @doc "Decodes the records of the line at `index`. A line past the stored lines has none."
  @spec records(t(), non_neg_integer()) :: [Record.t()]
  def records(%__MODULE__{} = store, index), do: records(line_binary(store, index))

  @doc "Returns the binary of the line at `index`, or an empty binary past the stored lines."
  @spec line_binary(t(), non_neg_integer()) :: line()
  def line_binary(%__MODULE__{lines: lines}, index)
      when is_integer(index) and index >= 0 and index < tuple_size(lines),
      do: elem(lines, index)

  def line_binary(%__MODULE__{}, index) when is_integer(index) and index >= 0, do: <<>>

  @doc "Returns every stored line binary, in line order."
  @spec lines(t()) :: lines()
  def lines(%__MODULE__{lines: lines}), do: lines

  @doc "Returns the newest revision."
  @spec revision(t()) :: revision()
  def revision(%__MODULE__{revision: revision}), do: revision

  @doc "Returns the number of stored lines."
  @spec line_count(t()) :: non_neg_integer()
  def line_count(%__MODULE__{lines: lines}), do: tuple_size(lines)

  @doc "Returns whether any line has a record, without reading the lines."
  @spec any_records?(t()) :: boolean()
  def any_records?(%__MODULE__{record_lines: record_lines}), do: record_lines > 0

  @spec compare_lines(
          lines(),
          tuple(),
          lines(),
          non_neg_integer(),
          revision(),
          non_neg_integer(),
          [revision()],
          non_neg_integer()
        ) :: {tuple(), non_neg_integer()}
  defp compare_lines(_old, _stamps, lines, _common, _next, index, acc, record_lines)
       when index == tuple_size(lines),
       do: {acc |> :lists.reverse() |> List.to_tuple(), record_lines}

  defp compare_lines(old, stamps, lines, common, next, index, acc, record_lines) do
    line = elem(lines, index)

    stamp =
      if index < common and elem(old, index) == line, do: elem(stamps, index), else: next

    compare_lines(
      old,
      stamps,
      lines,
      common,
      next,
      index + 1,
      [stamp | acc],
      record_lines + record_line(line)
    )
  end

  @spec count_record_lines(lines(), integer(), non_neg_integer()) :: non_neg_integer()
  defp count_record_lines(_lines, -1, count), do: count

  defp count_record_lines(lines, index, count),
    do: count_record_lines(lines, index - 1, count + record_line(elem(lines, index)))

  @spec record_line(line()) :: 0 | 1
  defp record_line(<<>>), do: 0
  defp record_line(_line), do: 1

  # Applies one splice, addressed in the lines before the edit, to a store that took the splices before it.
  # `shift` is the net number of lines those splices added.
  @spec splice_one(t(), EditDelta.line_splice(), integer()) :: {t(), integer()}
  defp splice_one(%__MODULE__{lines: lines} = store, {start, delete_count, insert_count}, shift) do
    at = min(start + shift, tuple_size(lines))
    delete_count = min(delete_count, tuple_size(lines) - at)
    removed = for index <- at..(at + delete_count - 1)//1, do: elem(lines, index)
    above = if at > 0, do: elem(lines, at - 1), else: <<>>
    inserted = inserted_lines(removed, above, insert_count)

    {install(store, at, removed, inserted), shift + insert_count - delete_count}
  end

  # Replaces `removed`, the lines from `at`, with `inserted`, stamping every inserted line with the store's revision.
  @spec install(t(), non_neg_integer(), [line()], [line()]) :: t()
  defp install(%__MODULE__{lines: lines} = store, at, removed, inserted) do
    delete_count = length(removed)

    %{
      store
      | lines: replace_range(lines, at, delete_count, inserted),
        stamps:
          replace_range(
            store.stamps,
            at,
            delete_count,
            List.duplicate(store.revision, length(inserted))
          ),
        record_lines:
          store.record_lines - Enum.sum_by(removed, &record_line/1) +
            Enum.sum_by(inserted, &record_line/1)
    }
  end

  # The first new line stands in with the records of the first line it replaced. Every later new line continues the
  # spans that go on below the line above it, so it holds the same continuation for each.
  # With no replaced line, the line above the splice is the one the new lines continue.
  @spec inserted_lines([line()], line(), non_neg_integer()) :: [line()]
  defp inserted_lines(_removed, _above, 0), do: []

  defp inserted_lines([stand_in | _rest], _above, insert_count),
    do: [stand_in | List.duplicate(continuation(stand_in), insert_count - 1)]

  defp inserted_lines([], above, insert_count),
    do: List.duplicate(continuation(above), insert_count)

  # One record for each record of `line` that continues below, in order: the whole line, continued from above and
  # continuing below, with the span's width, capture, pattern and layer.
  @spec continuation(line()) :: line()
  defp continuation(line) do
    for <<_start::32, _end::32, width::32, capture_id::16, pattern_index::16, layer::16,
          flags::8 <- line>>,
        band(flags, @continues_below) != 0,
        into: <<>>,
        do:
          <<0::32, @line_end::32, width::32, capture_id::16, pattern_index::16, layer::16,
            bor(@continued_above, @continues_below)::8>>
  end

  # A keystroke replaces one line with one line, which needs one element written instead of a rebuilt tuple.
  @spec replace_range(tuple(), non_neg_integer(), non_neg_integer(), list()) :: tuple()
  defp replace_range(tuple, at, 1, [item]), do: put_elem(tuple, at, item)

  defp replace_range(tuple, at, delete_count, items) do
    {before, rest} = tuple |> Tuple.to_list() |> Enum.split(at)
    List.to_tuple(before ++ items ++ Enum.drop(rest, delete_count))
  end

  @spec stamped_after(tuple(), revision(), integer(), [non_neg_integer()]) :: [non_neg_integer()]
  defp stamped_after(_stamps, _revision, -1, acc), do: acc

  defp stamped_after(stamps, revision, index, acc) when elem(stamps, index) > revision,
    do: stamped_after(stamps, revision, index - 1, [index | acc])

  defp stamped_after(stamps, revision, index, acc),
    do: stamped_after(stamps, revision, index - 1, acc)

  @doc """
  Packs lines into one binary: the line count, then each line's record count and records, the layout of the message body.

  A value that crosses processes, such as a review side's result in a render snapshot, then copies one binary instead of one term per line. `unpack/1` slices it back.
  """
  @spec pack(lines()) :: binary()
  def pack(lines) when is_tuple(lines) do
    body =
      for line <- Tuple.to_list(lines),
          into: <<>>,
          do: <<div(byte_size(line), @record_size)::32, line::binary>>

    <<tuple_size(lines)::32, body::binary>>
  end

  @doc """
  Slices a binary `pack/1` made back into lines. Raises `ArgumentError` for a binary `pack/1` did not make.
  """
  @spec unpack(binary()) :: lines()
  def unpack(packed) when is_binary(packed) do
    with <<line_count::32, body::binary>> <- packed,
         {:ok, lines} <- slice(body, line_count) do
      lines
    else
      _malformed -> raise ArgumentError, "packed line spans do not match their line count"
    end
  end

  @doc """
  Slices `line_count` lines, each a record count and that many records, into one binary per line, without decoding a record. The body must end after the last line.

  Each line is a sub-binary of `body`: a line longer than 64 bytes shares it, and the BEAM copies a shorter one, which costs no more. O(lines).
  """
  @spec slice(binary(), non_neg_integer()) :: {:ok, lines()} | :error
  def slice(body, line_count) when is_binary(body) and is_integer(line_count) and line_count >= 0,
    do: slice_lines(body, line_count, [])

  @spec slice_lines(binary(), non_neg_integer(), [line()]) :: {:ok, lines()} | :error
  defp slice_lines(<<>>, 0, acc), do: {:ok, acc |> :lists.reverse() |> List.to_tuple()}

  defp slice_lines(
         <<count::32, line::binary-size(count * @record_size), rest::binary>>,
         left,
         acc
       )
       when left > 0,
       do: slice_lines(rest, left - 1, [line | acc])

  defp slice_lines(_rest, _left, _acc), do: :error

  @doc "Bytes of one record on the wire."
  @spec record_size() :: pos_integer()
  def record_size, do: @record_size

  @doc """
  Encodes the record of a span that starts and ends on one line, from `start_col` to `end_col`, so its width is `end_col - start_col` and no flag is set.

  A producer other than the parser, such as the semantic token conversion, builds its lines from these. Raises `ArgumentError` when `end_col` is before `start_col` or a value does not fit its field.
  """
  @spec line_record(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: binary()
  def line_record(start_col, end_col, capture_id, pattern_index, layer)
      when is_integer(start_col) and start_col >= 0 and is_integer(end_col) and
             end_col >= start_col and end_col < @line_end and capture_id in 0..0xFFFF and
             pattern_index in 0..0xFFFF and layer in 0..0xFFFF,
      do:
        <<start_col::32, end_col::32, end_col - start_col::32, capture_id::16, pattern_index::16,
          layer::16, 0::8>>

  def line_record(start_col, end_col, capture_id, pattern_index, layer),
    do:
      raise(
        ArgumentError,
        "not a one-line record: #{inspect({start_col, end_col, capture_id, pattern_index, layer})}"
      )

  @doc """
  Decodes one line's records, in order.

  Raises `ArgumentError` unless the binary is a whole number of records, which every line sliced by `Minga.Parser.Protocol` is.
  """
  @spec records(line()) :: [Record.t()]
  def records(line) when is_binary(line), do: decode_records(line, [])

  @doc """
  Rebuilds the absolute spans of a result from its lines and the text it was parsed from.

  The result is the parser's spans in start order. Only records that start a span are read: each gives a span from the line's start plus `start_col`, `width` bytes long. Tests use it to compare a result with an independent expectation; the editor does not expand lines.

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
