defmodule Minga.Buffer.ReviewHunks do
  @moduledoc "Line counts for an exact review unit, computed only over its affected line windows."

  alias Minga.Buffer.{Document, Lines}
  alias Minga.Core.{Diff, Unicode}

  @type counts :: {added :: non_neg_integer(), removed :: non_neg_integer()}
  @type summary ::
          {hunks :: non_neg_integer(), added :: non_neg_integer(), removed :: non_neg_integer()}
  @typep splice ::
           {offset :: non_neg_integer(), removed :: non_neg_integer(), inserted :: binary()}
  @typep window :: {first_line :: non_neg_integer(), last_line :: non_neg_integer(), [splice()]}

  # Leave very large rewrites unquantified rather than run an unbounded Myers search on the buffer owner.
  @edit_budget 256

  @doc "Compares the current document with the unit's inverse splices (in source order)."
  @spec summarize(Document.t(), [splice()]) :: summary() | nil
  def summarize(document, splices) do
    windows = Enum.reduce(splices, [], &merge_window(&1, &2, document))

    Enum.reduce_while(windows, {0, 0, 0}, fn window, {hunks, added, removed} ->
      case summarize_window(document, window) do
        {h, a, r} -> {:cont, {hunks + h, added + a, removed + r}}
        nil -> {:halt, nil}
      end
    end)
  end

  @spec merge_window(splice(), [window()], Document.t()) :: [window()]
  defp merge_window({offset, removed, _inserted} = splice, windows, document) do
    {first, _} = Lines.containing(document, offset)
    {last, _} = Lines.containing(document, offset + removed)

    case windows do
      [{start, stop, splices} | rest] when first <= stop + 1 ->
        [{start, max(stop, last), [splice | splices]} | rest]

      _ ->
        [{first, last, [splice]} | windows]
    end
  end

  @spec summarize_window(Document.t(), window()) :: summary() | nil
  defp summarize_window(document, {first, last, reversed}) do
    start = Lines.start_of(document, first)

    stop =
      if last + 1 < Document.line_count(document),
        do: Lines.start_of(document, last + 1),
        else: Document.content_byte_size(document)

    current = Document.slice_byte_range(document, start, stop - start)

    {parts, point} =
      Enum.reduce(Enum.reverse(reversed), {[], start}, fn {offset, removed, inserted},
                                                          {parts, point} ->
        {[inserted, binary_part(current, point - start, offset - point) | parts],
         offset + removed}
      end)

    before =
      [binary_part(current, point - start, stop - point) | parts]
      |> Enum.reverse()
      |> :erlang.iolist_to_binary()

    cond do
      before == current ->
        {0, 0, 0}

      not Unicode.valid_utf8?(before) ->
        nil

      before == "" and start == 0 and stop == Document.content_byte_size(document) ->
        {1,
         Document.line_count(document) - if(Document.ends_with_newline?(document), do: 1, else: 0),
         0}

      before == "" ->
        {1, newline_terminated_line_count(current), 0}

      current == "" ->
        {1, 0, newline_terminated_line_count(before)}

      true ->
        compare_lines(before, current)
    end
  end

  @spec newline_terminated_line_count(nonempty_binary()) :: pos_integer()
  defp newline_terminated_line_count(text) do
    newlines = text |> :binary.matches("\n") |> length()
    if :binary.last(text) == ?\n, do: newlines, else: newlines + 1
  end

  @spec compare_lines(binary(), binary()) :: summary() | nil
  defp compare_lines(before, current) do
    {before, current} =
      trim_shared(:binary.split(before, "\n", [:global]), :binary.split(current, "\n", [:global]))

    {before, current} = trim_shared(Enum.reverse(before), Enum.reverse(current))

    case {before, current} do
      {[], after_lines} ->
        {1, length(after_lines), 0}

      {before_lines, []} ->
        {1, 0, length(before_lines)}

      {before_lines, after_lines} ->
        compare_reversed_lines(before_lines, after_lines)
    end
  end

  @spec compare_reversed_lines([binary()], [binary()]) :: summary() | nil
  defp compare_reversed_lines(before, current) do
    case Diff.diff_lines_within(Enum.reverse(before), Enum.reverse(current), @edit_budget) do
      {:ok, hunks} ->
        Enum.reduce(hunks, {0, 0, 0}, fn hunk, {count, added, removed} ->
          {count + 1, added + hunk.count, removed + hunk.old_count}
        end)

      :over_budget ->
        nil
    end
  end

  @spec trim_shared([binary()], [binary()]) :: {[binary()], [binary()]}
  defp trim_shared([line | before], [line | current]), do: trim_shared(before, current)
  defp trim_shared(before, current), do: {before, current}
end
