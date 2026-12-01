defmodule MingaEditor.UI.HighlightCandidatesTest do
  @moduledoc """
  The lines a renderer compares after a parse result are enough (#4475).

  A model of the editor and its renderer runs random edits, buffer events and parse results in random order, as the matrix in #4456 allows: results for older text, results that arrive before the buffer change they read, frames drawn before a buffer change reaches the highlight, and hydrations at any point. The model keeps the rows the renderer shows and restyles them the way `MingaEditor.RenderModel.Window.ResidentBuild` does: only when the highlight changed and describes the frame's text, comparing the candidate lines `MingaEditor.UI.Highlight.lines_changed_since/2` reports. At every restyle the rows the candidates rebuild must be exactly the rows a compare of every line would rebuild. Once everything has arrived, every row must equal a naive painter's colors for the final spans (`Minga.Test.AbsoluteHighlightOracle`).
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta
  alias Minga.Language.Highlight.Span
  alias Minga.Test.HighlightFixture
  alias Minga.Test.AbsoluteHighlightOracle, as: Oracle
  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.UI.Highlight

  # Every name paints a different color, so a row painted from the wrong capture differs.
  @syntax %{
    "comment" => [fg: 0x111111],
    "string" => [fg: 0x222222],
    "keyword" => [fg: 0x333333],
    "comment.line" => [fg: 0x444444],
    "variable" => [fg: 0x555555],
    "function" => [fg: 0x666666]
  }
  @capture_names ["comment", "string", "keyword", "_internal", "comment.line"]

  # ── Generators ───────────────────────────────────────────────────────

  # Long documents leave room for more separate edits in one frame than its splices keep apart.
  defp text_gen do
    line = list_of(member_of(["a", "b", " ", "#"]), max_length: 12)
    line_count = one_of([integer(1..12), integer(40..60)])

    gen all(count <- line_count, lines <- list_of(map(line, &Enum.join/1), length: count)) do
      Enum.join(lines, "\n")
    end
  end

  # Spans are drawn from seeds and placed in whatever text the parse reads.
  defp spans_gen do
    span =
      tuple(
        {integer(0..10_000), one_of([integer(0..6), integer(0..60)]), integer(0..4),
         integer(0..1), integer(0..1)}
      )

    list_of(span, max_length: 14)
  end

  defp action_gen do
    frequency([
      {4,
       tuple(
         {constant(:edit), integer(0..10_000), member_of([:insert, :delete]),
          member_of(["x", "\n", "ab\n#", "\n\n", "# c"]), integer(1..8)}
       )},
      {2, constant(:event)},
      {3, tuple({constant(:parse), integer(0..3), spans_gen()})},
      {3, constant(:frame)},
      {2, tuple({constant(:burst), integer(14..24)})},
      {1, constant(:hydrate)}
    ])
  end

  # ── The model ────────────────────────────────────────────────────────

  defp start(text) do
    hl = Highlight.new(@syntax) |> Highlight.put_names(@capture_names)

    hydrate(%{
      text: text,
      sequence: 0,
      history: %{0 => text},
      log: %{},
      events: :queue.new(),
      frame_deltas: [],
      generation: make_ref(),
      hl: hl,
      rows: [],
      cursor: nil,
      seen_fp: nil
    })
  end

  defp run(model, {:edit, seed, kind, insert, delete_length}) do
    {delta, text} = edit(model.text, seed, kind, insert, delete_length)
    sequence = model.sequence + 1

    %{
      model
      | text: text,
        sequence: sequence,
        history: Map.put(model.history, sequence, text),
        events: :queue.in({delta, sequence}, model.events),
        log: Map.put(model.log, sequence, delta),
        frame_deltas: [delta | model.frame_deltas]
    }
  end

  defp run(model, :event) do
    case :queue.out(model.events) do
      {{:value, {delta, sequence}}, events} ->
        %{model | events: events, hl: Highlight.apply_buffer_change(model.hl, delta, sequence)}

      {:empty, _events} ->
        model
    end
  end

  defp run(model, {:parse, behind, span_seeds}) do
    sequence = max(model.sequence - behind, 0)
    deliver(model, sequence, spans(Map.fetch!(model.history, sequence), span_seeds))
  end

  # New lines typed at every other line from the bottom, as separate edits.
  defp run(model, {:burst, count}) do
    lines = model.text |> String.split("\n") |> length()

    (lines - 1)..0//-2
    |> Enum.take(count)
    |> Enum.reduce(model, fn line, model ->
      at =
        model.text
        |> String.split("\n")
        |> Enum.take(line)
        |> Enum.reduce(0, &(byte_size(&1) + 1 + &2))

      run(model, {:insert_at, at})
    end)
  end

  defp run(model, {:insert_at, at}), do: run(model, {:edit, at, :insert, "\n", 0})

  defp run(model, :frame), do: frame(model)
  defp run(model, :hydrate), do: model |> apply_frame_edits() |> hydrate()

  # The buffer publishes a result parsed from `sequence` with its edits since, and the copy adopts it.
  defp deliver(model, sequence, spans) do
    text = Map.fetch!(model.history, sequence)
    lines = LineSpansEncoder.encode(spans, text)
    deltas = for s <- (sequence + 1)..model.sequence//1, do: Map.fetch!(model.log, s)
    %{model | hl: HighlightFixture.put_lines(model.hl, lines, sequence, deltas)}
  end

  # The frame's own edits splice their rows first, painted from the highlight as it is now.
  # A highlight change is then restyled only when the highlight describes the frame's text.
  defp frame(model) do
    model = apply_frame_edits(model)
    fingerprint = Highlight.fingerprint(model.hl)

    if fingerprint != model.seen_fp and Highlight.matches?(model.hl, model.sequence),
      do: restyle(model, fingerprint),
      else: model
  end

  defp apply_frame_edits(%{frame_deltas: []} = model), do: model

  defp apply_frame_edits(model) do
    painted = paint_all(painting(model), model.text)
    # The frame's edits, kept newest first.
    {splices, coverage} =
      model.frame_deltas |> Enum.reverse() |> EditDelta.line_splices_with_coverage()

    ranges = EditDelta.inserted_line_ranges(splices)

    {rows, _shift} =
      splices
      |> Enum.zip(ranges)
      |> Enum.reduce({model.rows, 0}, fn {{start, delete_count, _insert}, {first, last}},
                                         {rows, shift} ->
        inserted = Enum.slice(painted, first..last//1)

        rows =
          Enum.take(rows, start + shift) ++
            inserted ++ Enum.drop(rows, start + shift + delete_count)

        {rows, shift + length(inserted) - delete_count}
      end)

    assert length(rows) == length(painted)
    model = %{model | rows: rows, frame_deltas: []}

    # Merged splices repaint unchanged lines too, which the highlight will not stamp, so a frame drawn before the
    # highlight followed the edits forgets what it painted from, as `ResidentBuild` does.
    if coverage == :widened and not Highlight.matches?(model.hl, model.sequence),
      do: %{model | cursor: nil, seen_fp: nil},
      else: model
  end

  defp restyle(model, fingerprint) do
    painted = paint_all(model.hl, model.text)

    full =
      for {{row, now}, line} <- Enum.with_index(Enum.zip(model.rows, painted)),
          row != now,
          do: line

    candidates =
      case Highlight.lines_changed_since(model.hl, model.cursor) do
        :all -> Enum.to_list(0..(length(painted) - 1)//1)
        lines -> Enum.filter(lines, &(&1 < length(painted)))
      end

    rebuilt = Enum.filter(candidates, &(Enum.at(model.rows, &1) != Enum.at(painted, &1)))

    assert rebuilt == full,
           "candidates #{inspect(candidates)} missed rows #{inspect(full -- rebuilt)}"

    %{model | rows: painted, cursor: Highlight.cursor(model.hl), seen_fp: fingerprint}
  end

  # Rows painted from a highlight that does not describe the text are all compared at the next restyle.
  defp hydrate(model) do
    if Highlight.matches?(model.hl, model.sequence),
      do: %{
        model
        | rows: paint_all(model.hl, model.text),
          cursor: Highlight.cursor(model.hl),
          seen_fp: Highlight.fingerprint(model.hl)
      },
      else: %{model | rows: paint_all(painting(model), model.text), cursor: nil, seen_fp: nil}
  end

  # What a frame of the current text paints from: the highlight projected through the edits it has not followed,
  # as the renderer does with its edit history. It must paint exactly as the highlight will once those buffer
  # changes arrive.
  defp painting(model) do
    edits = fn from, to ->
      {:ok, for(sequence <- (from + 1)..to//1, do: Map.fetch!(model.log, sequence))}
    end

    projected = Highlight.following(model.hl, model.sequence, edits)

    # A publication the highlight holds until it follows those changes is not painted before it is adopted.
    followed =
      model.events
      |> :queue.to_list()
      |> Enum.reduce(%{model.hl | pending: nil}, fn {delta, sequence}, hl ->
        Highlight.apply_buffer_change(hl, delta, sequence)
      end)

    assert paint_all(projected, model.text) == paint_all(followed, model.text)
    projected
  end

  # A row's input: its text, its segments, and which of its bytes are comments, the TODO scope the builder adds.
  defp paint_all(hl, text) do
    text
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.map(fn {line, index} ->
      todo_scope =
        if Highlight.has_line_spans?(hl),
          do: Highlight.comment_ranges_for_line(hl, index, line),
          else: :every_marker

      {line, Highlight.styles_for_line(hl, index, line, nil), todo_scope}
    end)
  end

  defp lines_with_offsets(text) do
    {lines, _offset} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(0, fn line, offset -> {{line, offset}, offset + byte_size(line) + 1} end)

    lines
  end

  defp spans(text, seeds) do
    size = byte_size(text)

    seeds
    |> Enum.map(fn {start_seed, length, capture_id, pattern_index, layer} ->
      start_byte = rem(start_seed, size + 1)
      Span.new(start_byte, min(start_byte + length, size), capture_id, pattern_index, layer)
    end)
    |> Enum.sort_by(& &1.start_byte)
  end

  defp edit(text, seed, :insert, insert, _delete_length) do
    at = rem(seed, byte_size(text) + 1)
    start = position(text, at)
    new_text = binary_part(text, 0, at) <> insert <> binary_part(text, at, byte_size(text) - at)
    {EditDelta.insertion(at, start, insert, position(new_text, at + byte_size(insert))), new_text}
  end

  defp edit(text, seed, :delete, _insert, delete_length) do
    at = rem(seed, byte_size(text) + 1)
    last = min(at + delete_length, byte_size(text))
    new_text = binary_part(text, 0, at) <> binary_part(text, last, byte_size(text) - last)
    {EditDelta.deletion(at, last, position(text, at), position(text, last)), new_text}
  end

  defp position(text, byte) do
    [last | earlier] =
      text |> binary_part(0, byte) |> :binary.split("\n", [:global]) |> Enum.reverse()

    {length(earlier), byte_size(last)}
  end

  # ── Examples ─────────────────────────────────────────────────────────

  test "a result for text the highlight has not followed yet is held, then compared on every line" do
    # "b" is a keyword and "c" a string.
    # A newline typed above them is drawn before its buffer change reaches the highlight.
    # The parse of the new text arrives before that change too, and makes "b" a string; the highlight holds it.
    # Once the change arrives, line 2 has the bytes line 2 had before, while its row still shows the keyword.
    model =
      start("a\nb\nc")
      |> deliver(0, [Span.new(2, 3, 2), Span.new(4, 5, 1)])
      |> frame()
      |> run({:edit, 0, :insert, "\n", 0})
      |> frame()
      |> deliver(1, [Span.new(3, 4, 1), Span.new(5, 6, 1)])
      |> frame()
      |> run(:event)
      |> frame()

    assert model.rows == paint_all(model.hl, model.text)
  end

  # ── Properties ───────────────────────────────────────────────────────

  property "candidate lines rebuild exactly the rows a compare of every line rebuilds" do
    check all(
            text <- text_gen(),
            actions <- list_of(action_gen(), max_length: 40),
            final_spans <- spans_gen(),
            max_runs: 1000
          ) do
      model = Enum.reduce(actions, start(text), &run(&2, &1))

      # Everything arrives: the buffer changes, then the parse of the final text, then a frame.
      model =
        Enum.reduce(1..:queue.len(model.events)//1, model, fn _, model -> run(model, :event) end)

      final = spans(model.text, final_spans)
      model = model |> deliver(model.sequence, final) |> frame()

      assert model.rows == paint_all(model.hl, model.text)

      for {{line, offset}, index} <- Enum.with_index(lines_with_offsets(model.text)) do
        assert Oracle.merge(Highlight.styles_for_line(model.hl, index, line, nil)) ==
                 Oracle.styles_for_line(
                   final,
                   Highlight.capture_names(model.hl),
                   model.hl.face_registry,
                   line,
                   offset
                 )
      end
    end
  end
end
