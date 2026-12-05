defmodule Minga.Buffer.ReviewHunks do
  @moduledoc "Line summaries and anchored source hunks for an exact review unit's affected windows."

  alias Minga.Buffer.{Document, Lines}
  alias Minga.Core.{Diff, Unicode}

  @type counts :: {added :: non_neg_integer(), removed :: non_neg_integer()}
  @type summary ::
          {hunks :: non_neg_integer(), added :: non_neg_integer(), removed :: non_neg_integer()}
  @typep splice ::
           {offset :: non_neg_integer(), removed :: non_neg_integer(), inserted :: binary()}
  @typep window :: {first_line :: non_neg_integer(), last_line :: non_neg_integer(), [splice()]}
  @typep shared_span ::
           {before_offset :: non_neg_integer(), current_offset :: non_neg_integer(),
            bytes :: pos_integer()}
  @typep anchor ::
           {before_start :: non_neg_integer(), current_start :: non_neg_integer(),
            bytes :: non_neg_integer(), lines :: non_neg_integer()}
  @typep projection ::
           {before_offset :: non_neg_integer(), current_offset :: non_neg_integer(),
            old_line :: non_neg_integer(), live_line :: non_neg_integer(), [Diff.hunk()]}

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

  @doc """
  Projects the inverse splices onto the live document's line coordinates.

  Unchanged complete lines between splices are anchored by their actual byte identity,
  not by an equal-text match elsewhere in a diff. Only the intervening changed
  line windows are compared. Returns `:unavailable` for a rewrite beyond the line
  diff budget or an inverse that would not be valid UTF-8.
  """
  @spec project(Document.t(), [splice()]) :: {:ok, [Diff.hunk()]} | :unavailable
  def project(document, splices) do
    windows =
      splices
      |> Enum.reduce([], &merge_window(&1, &2, document))
      |> Enum.reverse()

    case Enum.reduce_while(windows, {0, []}, &project_change_window(document, &1, &2)) do
      {_, hunks} -> {:ok, Enum.reverse(hunks)}
      :unavailable -> :unavailable
    end
  end

  @spec project_change_window(Document.t(), window(), {integer(), [Diff.hunk()]}) ::
          {:cont, {integer(), [Diff.hunk()]}} | {:halt, :unavailable}
  defp project_change_window(document, {first, _, _} = window, {delta, hunks}) do
    {before, current, shared} = window_text(document, window, [])

    case project_window(before, current, shared, first + delta, first, hunks) do
      {:ok, delta, hunks} -> {:cont, {delta, hunks}}
      :unavailable -> {:halt, :unavailable}
    end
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

  @spec window_text(Document.t(), window(), [shared_span()] | nil) ::
          {binary(), binary(), [shared_span()] | nil}
  defp window_text(document, {first, last, reversed}, shared) do
    start = Lines.start_of(document, first)

    stop =
      if last + 1 < Document.line_count(document),
        do: Lines.start_of(document, last + 1),
        else: Document.content_byte_size(document)

    current = Document.slice_byte_range(document, start, stop - start)

    {parts, shared, point, before_point} =
      Enum.reduce(Enum.reverse(reversed), {[], shared, start, 0}, fn {offset, removed, inserted},
                                                                     {parts, shared, point, old} ->
        bytes = offset - point

        parts = [inserted, binary_part(current, point - start, bytes) | parts]
        shared = add_shared(shared, old, point - start, bytes)
        {parts, shared, offset + removed, old + bytes + byte_size(inserted)}
      end)

    bytes = stop - point

    before =
      [binary_part(current, point - start, bytes) | parts]
      |> Enum.reverse()
      |> :erlang.iolist_to_binary()

    shared = add_shared(shared, before_point, point - start, bytes)
    {before, current, if(shared, do: Enum.reverse(shared))}
  end

  @spec add_shared([shared_span()] | nil, non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          [shared_span()] | nil
  defp add_shared(nil, _before, _current, _bytes), do: nil
  defp add_shared(shared, _before, _current, 0), do: shared
  defp add_shared(shared, before, current, bytes), do: [{before, current, bytes} | shared]

  @spec summarize_window(Document.t(), window()) :: summary() | nil
  defp summarize_window(document, {first, _, _} = window) do
    {before, current, nil} = window_text(document, window, nil)

    cond do
      before == current ->
        {0, 0, 0}

      not Unicode.valid_utf8?(before) ->
        nil

      before == "" and first == 0 and byte_size(current) == Document.content_byte_size(document) ->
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

  @spec project_window(
          binary(),
          binary(),
          [shared_span()],
          non_neg_integer(),
          non_neg_integer(),
          [Diff.hunk()]
        ) :: {:ok, integer(), [Diff.hunk()]} | :unavailable
  defp project_window(before, current, shared, old_line, live_line, hunks) do
    if Unicode.valid_utf8?(before) do
      anchors = Enum.flat_map(shared, &shared_anchor(before, current, &1))
      initial = {0, 0, old_line, live_line, hunks}

      with {:ok, projection} <- project_anchors(before, current, anchors, initial),
           {:ok, {_, _, old_end, live_end, hunks}} <-
             project_between(before, current, byte_size(before), byte_size(current), projection) do
        {:ok, old_end - live_end, hunks}
      end
    else
      :unavailable
    end
  end

  # A shared span can start or end in different lines on the two sides of the
  # inverse. Only actual common line boundaries and whole shared lines are
  # safe anchors, even when the text of an edited line matches another line.
  @spec shared_anchor(binary(), binary(), shared_span()) :: [anchor()]
  defp shared_anchor(before, current, {old, live, bytes}) do
    text = binary_part(current, live, bytes)
    {first_newline, last_newline, newline_count} = newline_bounds(text, bytes)

    first =
      if line_boundary?(before, old) and line_boundary?(current, live),
        do: 0,
        else: first_newline

    last =
      if old + bytes == byte_size(before) and live + bytes == byte_size(current),
        do: bytes,
        else: last_newline

    cond do
      first < last ->
        lines =
          newline_count - if(first > 0, do: 1, else: 0) + if(last > last_newline, do: 1, else: 0)

        [{old + first, live + first, last - first, lines}]

      first == last and line_boundary?(before, old + first) and
          line_boundary?(current, live + first) ->
        [{old + first, live + first, 0, 0}]

      true ->
        []
    end
  end

  @spec newline_bounds(binary(), pos_integer()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp newline_bounds(text, bytes) do
    case :binary.matches(text, "\n") do
      [{offset, 1} | rest] ->
        {last, count} =
          Enum.reduce(rest, {offset + 1, 1}, fn {offset, 1}, {_last, count} ->
            {offset + 1, count + 1}
          end)

        {offset + 1, last, count}

      [] ->
        {bytes, 0, 0}
    end
  end

  @spec line_boundary?(binary(), non_neg_integer()) :: boolean()
  defp line_boundary?(_text, 0), do: true
  defp line_boundary?(text, offset), do: :binary.at(text, offset - 1) == ?\n

  @spec project_anchors(binary(), binary(), [anchor()], projection()) ::
          {:ok, projection()} | :unavailable
  defp project_anchors(before, current, anchors, initial) do
    Enum.reduce_while(anchors, {:ok, initial}, fn {old, live, bytes, lines}, {:ok, projection} ->
      case project_between(before, current, old, live, projection) do
        {:ok, {_, _, old_line, live_line, hunks}} ->
          {:cont, {:ok, {old + bytes, live + bytes, old_line + lines, live_line + lines, hunks}}}

        :unavailable ->
          {:halt, :unavailable}
      end
    end)
  end

  @spec project_between(binary(), binary(), non_neg_integer(), non_neg_integer(), projection()) ::
          {:ok, projection()} | :unavailable
  defp project_between(
         before,
         current,
         old_end,
         live_end,
         {old, live, old_line, live_line, hunks}
       ) do
    old_text = binary_part(before, old, old_end - old)
    live_text = binary_part(current, live, live_end - live)

    case project_chunk(old_text, live_text) do
      {:ok, old_count, live_count, changes} ->
        hunks =
          Enum.reduce(changes, hunks, fn hunk, acc ->
            changed = %{
              hunk
              | start_line: live_line + hunk.start_line,
                old_start: old_line + hunk.old_start
            }

            [changed | acc]
          end)

        {:ok, {old_end, live_end, old_line + old_count, live_line + live_count, hunks}}

      :over_budget ->
        :unavailable
    end
  end

  @spec project_chunk(binary(), binary()) ::
          {:ok, non_neg_integer(), non_neg_integer(), [Diff.hunk()]} | :over_budget
  defp project_chunk("", ""), do: {:ok, 0, 0, []}

  defp project_chunk("", current) do
    count = newline_terminated_line_count(current)

    hunk = %{
      type: :added,
      start_line: 0,
      count: count,
      old_start: 0,
      old_count: 0,
      old_lines: []
    }

    {:ok, 0, count, [hunk]}
  end

  defp project_chunk(before, "") do
    lines = split_lines(before)
    {:ok, length(lines), 0, Diff.diff_lines(lines, [])}
  end

  defp project_chunk(before, current) do
    # A newline-only edit changes the final empty editor row, but a normal
    # line addition/deletion must not count a terminal split sentinel.
    {before_lines, current_lines} =
      if newline_only_change?(before, current) do
        {:binary.split(before, "\n", [:global]), :binary.split(current, "\n", [:global])}
      else
        {split_lines(before), split_lines(current)}
      end

    case bounded_diff(before_lines, current_lines) do
      {:ok, changes} -> {:ok, length(before_lines), length(current_lines), changes}
      :over_budget -> :over_budget
    end
  end

  @spec newline_only_change?(nonempty_binary(), nonempty_binary()) :: boolean()
  defp newline_only_change?(before, current) when byte_size(before) == byte_size(current) + 1,
    do: newline_only_change?(current, before)

  defp newline_only_change?(before, current) when byte_size(current) == byte_size(before) + 1,
    do: :binary.last(current) == ?\n and binary_part(current, 0, byte_size(before)) == before

  defp newline_only_change?(_before, _current), do: false

  # An empty side contains no source lines; a trailing newline terminates the
  # preceding line rather than introducing an additional signed empty line.
  @spec split_lines(binary()) :: [binary()]
  defp split_lines(""), do: []

  defp split_lines(text) do
    bytes = byte_size(text)
    text = if :binary.last(text) == ?\n, do: binary_part(text, 0, bytes - 1), else: text
    :binary.split(text, "\n", [:global])
  end

  @spec bounded_diff([binary()], [binary()]) :: {:ok, [Diff.hunk()]} | :over_budget
  defp bounded_diff(before, current) do
    {trimmed_before, trimmed_current} = trim_shared(before, current)
    prefix = length(before) - length(trimmed_before)

    {before, current} =
      trim_shared(Enum.reverse(trimmed_before), Enum.reverse(trimmed_current))

    before = Enum.reverse(before)
    current = Enum.reverse(current)

    result =
      case {before, current} do
        {[], _} -> {:ok, Diff.diff_lines([], current)}
        {_, []} -> {:ok, Diff.diff_lines(before, [])}
        _ -> Diff.diff_lines_within(before, current, @edit_budget)
      end

    case result do
      {:ok, hunks} ->
        {:ok,
         Enum.map(hunks, fn hunk ->
           %{hunk | start_line: hunk.start_line + prefix, old_start: hunk.old_start + prefix}
         end)}

      :over_budget ->
        :over_budget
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
