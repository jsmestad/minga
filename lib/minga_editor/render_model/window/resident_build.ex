defmodule MingaEditor.RenderModel.Window.ResidentBuild do
  @moduledoc "Renderer-owned delta-driven resident composition state."

  alias Minga.Buffer.EditDelta
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.RowSplice
  alias MingaEditor.RenderModel.Window.FoldSplices
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.UI.FontRegistry
  alias MingaEditor.UI.Highlight

  @type payload :: VisualRow.t()
  @type retained_rows :: %{optional(Row.row_id()) => {non_neg_integer(), Row.t()}}

  @typedoc """
  `highlight_cursor` is the highlight the stored rows were last painted from in full or restyled against, so the next restyle asks only for the lines that changed since. It is nil when no such point is known, which makes the next restyle compare every line.

  `layout` is the row layout of an unwrapped store: which rows each line shows, from its folds and virtual lines. The next frame compares its own layout with it and replaces only the lines whose rows differ. A wrapped store keeps the layout of no fold and no virtual line.
  """
  @type t :: %__MODULE__{
          store: ResidentStore.t(),
          compose_fp: integer() | nil,
          compose_base_fp: integer() | nil,
          highlight_fp: integer() | nil,
          palette_fp: integer() | nil,
          highlight_cursor: Highlight.cursor() | nil,
          line_count: non_neg_integer(),
          layout: RowLayout.t(),
          revision: pos_integer()
        }
  defstruct store: %ResidentStore{},
            compose_fp: nil,
            compose_base_fp: nil,
            highlight_fp: nil,
            palette_fp: nil,
            highlight_cursor: nil,
            line_count: 0,
            layout: RowLayout.none(),
            revision: 1

  @typedoc "One candidate line, in current coordinates, with the hash its rows would be painted from now."
  @type candidate_hash :: {line :: non_neg_integer(), hash :: non_neg_integer()}

  @typedoc """
  One replaced run of source lines, addressed in the store before the frame's edits. Splices in a plan are
  ascending and disjoint; the lines one inserts start at its `base_start` plus the net lines added by the
  splices before it.
  """
  @type source_splice :: EditDelta.line_splice()

  @typedoc """
  What a frame does to the store.

  `{:restyle, edit_splices}` is the plan for new highlight spans: the frame's own edit splices (possibly none), to which `run/2` adds a one-line splice for every other candidate line whose rows were painted from a different hash. The candidates are the lines the highlight reports changed since the state's cursor. A wrapped line is compared as one line, so its splice replaces all of its rows.
  """
  @type plan ::
          :reuse
          | {:hydrate, atom()}
          | {:splices, [source_splice()]}
          | {:restyle, [source_splice()]}

  @typedoc "Fetched source text: the whole document, or the line ranges the plan's splices insert."
  @type source ::
          {:complete, [String.t()]} | {:ranges, [{first :: non_neg_integer(), [String.t()]}]}

  @type inputs :: %{
          required(:source) => source(),
          required(:plan) => plan(),
          required(:line_count) => non_neg_integer(),
          required(:compose_fp) => integer(),
          required(:compose_base_fp) => integer(),
          required(:highlight_pending?) => boolean(),
          required(:highlight_fp) => integer() | nil,
          required(:palette_fp) => (-> integer() | nil),
          required(:highlight_cursor) => Highlight.cursor() | nil,
          required(:highlight_synced?) => boolean(),
          required(:candidate_hashes) => (Highlight.cursor() | nil -> [candidate_hash()]),
          required(:reset?) => boolean(),
          required(:hydration_reason) => atom() | nil,
          required(:keyframe?) => boolean(),
          required(:retained_rows) => retained_rows(),
          required(:edit_deltas) => [EditDelta.t()],
          optional(:layout) => RowLayout.t(),
          required(:font_registry) => FontRegistry.t(),
          required(:build_all) => (FontRegistry.t() -> {[payload()], FontRegistry.t()}),
          required(:build_dirty) => (MapSet.t(non_neg_integer()), FontRegistry.t() ->
                                       {%{non_neg_integer() => [payload()]}, FontRegistry.t()})
        }

  @spec run(t() | nil, inputs()) :: {t(), map(), FontRegistry.t()}
  def run(prev, inputs) do
    validate_source!(inputs.source, inputs.plan)

    {state, result, font_registry} =
      case inputs.plan do
        {:hydrate, reason} ->
          hydrate(prev, inputs, reason)

        :reuse ->
          reuse(prev, inputs.font_registry)

        {:splices, source_splices} ->
          edits = EditDelta.line_splices(inputs.edit_deltas)
          lines = line_splices(source_splices, edits, prev, inputs)
          splice(prev, inputs, source_splices, lines, :splices)

        {:restyle, edit_splices} ->
          candidates = inputs.candidate_hashes.(prev.highlight_cursor)
          restyled = restyle_splices(prev.store, edit_splices, candidates)

          if bulk_restyle?(restyled, inputs.line_count) do
            hydrate(prev, inputs, :bulk_restyle)
          else
            source_splices =
              with_layout_changes(restyled, edit_splices, prev.layout, layout(inputs))

            lines = line_splices(source_splices, restyled, prev, inputs)
            splice(prev, inputs, source_splices, lines, :restyle)
          end
      end

    {state, result} =
      if inputs.keyframe?, do: materialize_keyframe(state, result), else: {state, result}

    {state, result, font_registry}
  end

  @spec validate_source!(source(), plan()) :: :ok
  defp validate_source!(_source, {:hydrate, _reason}), do: :ok
  defp validate_source!(_source, :reuse), do: :ok

  # Restyling reads its candidate lines from the whole document, as hydration does.
  defp validate_source!({:complete, _lines}, {:restyle, _edit_splices}), do: :ok

  defp validate_source!(_source, {:restyle, _edit_splices}),
    do: raise(ArgumentError, "resident restyle requires a complete source from line zero")

  defp validate_source!({:complete, lines}, plan),
    do: validate_source!({:ranges, [{0, lines}]}, plan)

  defp validate_source!({:ranges, ranges}, {:splices, source_splices}) do
    covered? = fn {first, last} ->
      Enum.any?(ranges, fn {range_first, lines} ->
        first >= range_first and last < range_first + length(lines)
      end)
    end

    if source_splices |> EditDelta.inserted_line_ranges() |> Enum.all?(covered?),
      do: :ok,
      else: raise(ArgumentError, "resident splice source does not cover inserted rows")
  end

  @doc "Plans source requirements before the orchestration stage fetches lines."
  @spec plan(t() | nil, map()) :: plan()
  def plan(prev, inputs) do
    case transition(prev, inputs) do
      :hydrate -> {:hydrate, hydration_reason(prev, inputs)}
      plan -> plan
    end
  end

  defp transition(nil, _), do: :hydrate

  # New highlight spans alone do not rebuild the document.
  # Candidate lines are compared one by one, and only the rows of lines painted from a different hash are replaced.
  # A new theme, face registry or set of capture names repaints every row, so it hydrates.
  # The palette is part of the highlight fingerprint, so it is only hashed when that fingerprint changed.
  # A highlight that does not yet describe the frame's text would report candidates at the wrong lines.
  # So its change waits for a frame where it does: the buffer change that moves it has reached it.
  defp transition(prev, inputs) do
    cond do
      inputs.reset? ->
        :hydrate

      prev.compose_fp != inputs.compose_fp and awaiting_first_highlight?(prev, inputs) ->
        inputs.edit_deltas
        |> delta_transition(prev.line_count, inputs.line_count)
        |> layout_transition(prev.layout, layout(inputs))

      prev.compose_fp != inputs.compose_fp ->
        :hydrate

      prev.highlight_fp == inputs.highlight_fp or not inputs.highlight_synced? ->
        inputs.edit_deltas
        |> delta_transition(prev.line_count, inputs.line_count)
        |> layout_transition(prev.layout, layout(inputs))

      prev.palette_fp != inputs.palette_fp.() ->
        :hydrate

      true ->
        restyle_transition(prev, inputs)
    end
  end

  # A fold that opened, closed or changed size is an in-place splice of its first line, whose head is the fold's
  # header or its own row; the lines the fold covers keep their rows. A line whose virtual lines changed is an
  # in-place splice of that line. Both are joined with the frame's edits. A layout whose rows all match the store's,
  # as after a refresh that re-adds the same virtual lines, splices nothing.
  @spec layout_transition(
          :reuse | :hydrate | {:splices, [source_splice()]},
          RowLayout.t(),
          RowLayout.t()
        ) :: :reuse | :hydrate | {:splices, [source_splice()]}
  defp layout_transition(:hydrate, _old, _new), do: :hydrate

  defp layout_transition(:reuse, old, new) do
    case with_layout_changes([], [], old, new) do
      [] -> :reuse
      splices -> {:splices, splices}
    end
  end

  defp layout_transition({:splices, edits}, old, new),
    do: {:splices, with_layout_changes(edits, edits, old, new)}

  # Every line has its own group in a store, so the edit splices are already whole groups; only the lines whose
  # groups hold different rows are added, and the header of every closed window fold whose closing line `splices`
  # replace, because the header shows that line's word. With no fold and no virtual line before or after, there are
  # none. `edit_splices` are the frame's own edits; `splices` may also hold restyled lines, which move no line.
  @spec with_layout_changes([source_splice()], [source_splice()], RowLayout.t(), RowLayout.t()) ::
          [source_splice()]
  defp with_layout_changes(splices, edit_splices, old, new) do
    if RowLayout.uniform?(old) and RowLayout.uniform?(new) do
      splices
    else
      changed =
        RowLayout.store_changed_lines(old, new, edit_splices) ++
          RowLayout.closer_header_lines(new, splices, edit_splices)

      FoldSplices.merge(splices, changed)
    end
  end

  # The layout of the frame's rows. A wrapped store has none, which is the layout of no fold and no virtual line.
  @spec layout(map()) :: RowLayout.t()
  defp layout(inputs), do: Map.get(inputs, :layout) || RowLayout.none()

  # Both layouts show one row per line, so the store's rows follow its lines exactly.
  @spec uniform?(t(), map()) :: boolean()
  defp uniform?(prev, inputs),
    do: RowLayout.uniform?(prev.layout) and RowLayout.uniform?(layout(inputs))

  defp restyle_transition(prev, inputs) do
    case delta_transition(inputs.edit_deltas, prev.line_count, inputs.line_count) do
      :reuse -> {:restyle, []}
      {:splices, edit_splices} -> {:restyle, edit_splices}
      :hydrate -> :hydrate
    end
  end

  @doc """
  Returns the splices that bring the store up to date with new highlight spans.

  `edit_splices` are the frame's own edits, addressed in the store before them. `candidate_hashes` holds, for each candidate line in current coordinates and in any order, the hash its rows would be painted from now: the row input hash of an unwrapped line, or the wrap hash of a wrapped line. A candidate inside an edit is skipped, since the edit rebuilds it. Any other candidate whose stored rows were painted from a different hash is restyled in place, and neighbouring restyled lines share one splice. Lines that are not candidates are not read. The result is ascending and disjoint.

  A restyled run is never joined to an edit's splice, even when the two touch. An in-place splice replaces as
  many lines as it removes, so consumers that follow source lines (the diagnostic index, and the frontends that
  apply the row splices to their retained diagnostics) re-project those lines instead of treating them as deleted.
  A wrapped line's splice still replaces as many source lines as it removes, even when the line now wraps onto a
  different number of rows.

  The comparison is by row, not by span: a stored hash is exactly what that row was painted from, so rows painted
  from spans that an earlier edit left misaligned are repainted without any mapping between old and new offsets.
  """
  @spec restyle_splices(ResidentStore.t(), [source_splice()], [candidate_hash()]) ::
          [source_splice()]
  def restyle_splices(%ResidentStore{} = store, edit_splices, candidate_hashes)
      when is_list(edit_splices) and is_list(candidate_hashes) do
    candidate_hashes
    |> Enum.sort()
    |> Enum.dedup_by(&elem(&1, 0))
    |> restyled_base_lines(edit_splices, 0, store, [])
    |> interleave_runs(edit_splices, [])
    |> Enum.reverse()
  end

  # The candidates whose stored rows were painted from a different hash, as lines of the store before the edits.
  # They come out ascending. `shift` is the net number of lines the edits before the head of `edits` added.
  defp restyled_base_lines([], _edits, _shift, _store, acc), do: Enum.reverse(acc)

  defp restyled_base_lines(candidates, [], shift, store, acc),
    do: Enum.reverse(acc, changed_base_lines(candidates, shift, store))

  defp restyled_base_lines(
         candidates,
         [{start, delete_count, insert_count} | edits],
         shift,
         store,
         acc
       ) do
    first_inserted = start + shift
    {before, rest} = Enum.split_while(candidates, fn {line, _hash} -> line < first_inserted end)
    rest = Enum.drop_while(rest, fn {line, _hash} -> line < first_inserted + insert_count end)
    acc = Enum.reverse(changed_base_lines(before, shift, store), acc)
    restyled_base_lines(rest, edits, shift + insert_count - delete_count, store, acc)
  end

  defp changed_base_lines(candidates, shift, store) do
    for {line, hash} <- candidates,
        base = line - shift,
        restyled?(stored_line_hash(store, base), hash),
        do: base
  end

  # A line is repainted when its rows were painted from another hash.
  defp restyled?(stored, hash), do: stored != hash or hash == nil

  # The hash a line's stored rows were painted from, read from the row that carries its count. Every line has one,
  # hidden or not. The first row of a wrapped line carries the hash of the whole line it was wrapped from, and a fold
  # header carries the hash of the line it sits on.
  defp stored_line_hash(store, line) do
    case ResidentStore.source_row(store, line) do
      {:ok, %VisualRow{wrap_line_hash: wrap_line_hash}} when wrap_line_hash != nil ->
        wrap_line_hash

      {:ok, %VisualRow{input_hash: input_hash}} ->
        input_hash

      :error ->
        nil
    end
  end

  # Merges runs of consecutive restyled lines with the edit splices, all addressed in the store before the edits.
  # Returns splices in descending order.
  # A run never crosses an edit: no restyled line lies inside one.
  defp interleave_runs(lines, [], acc), do: push_runs(lines, acc)

  defp interleave_runs(lines, [{start, _delete_count, _insert_count} = edit | edits], acc) do
    {before, rest} = Enum.split_while(lines, &(&1 < start))
    interleave_runs(rest, edits, [edit | push_runs(before, acc)])
  end

  defp push_runs([], acc), do: acc
  defp push_runs([line | lines], acc), do: push_runs(lines, {line, 1}, acc)

  # `run` is the restyled run being extended, as `{first_line, length}`.
  defp push_runs([line | lines], {first, length}, acc) when line == first + length,
    do: push_runs(lines, {first, length + 1}, acc)

  defp push_runs(lines, run, acc), do: push_runs(lines, close_run(run, acc))

  # Two splices cannot share a start, so a run that starts where an edit removing no line starts is joined to it.
  # `EditDelta.line_splices/1` never emits such an edit today: every hunk includes the line the edit started on.
  # If a source of them appears, this join makes the run a deletion again and its diagnostics are dropped until
  # the next keyframe, so that source needs its own handling.
  defp close_run({first, length}, [{first, 0, insert_count} | acc]),
    do: [{first, length, insert_count + length} | acc]

  defp close_run({first, length}, acc), do: [{first, length, length} | acc]

  defp delta_transition([], count, count), do: :reuse
  defp delta_transition([], _, _), do: :hydrate

  # Each run of changed lines becomes its own splice, so two edits far apart never rebuild the lines between
  # them. A plan the old store cannot hold (a delete past its end, or counts that do not add up) hydrates.
  defp delta_transition(deltas, old_count, new_count) do
    source_splices = EditDelta.line_splices(deltas)

    net =
      Enum.reduce(source_splices, 0, fn {_start, delete_count, insert_count}, net ->
        net + insert_count - delete_count
      end)

    fits? =
      Enum.all?(source_splices, fn {start, delete_count, _insert_count} ->
        delete_count >= 0 and start + delete_count <= old_count
      end)

    if fits? and old_count + net == new_count, do: {:splices, source_splices}, else: :hydrate
  end

  defp hydrate(prev, %{source: {:complete, lines}, line_count: count} = inputs, reason) do
    if length(lines) != count do
      raise ArgumentError, "resident hydration requires a complete source from line zero"
    end

    Minga.Telemetry.execute([:minga, :render, :full_hydration], %{count: 1}, %{reason: reason})
    {payloads, font_registry} = inputs.build_all.(inputs.font_registry)
    store = ResidentStore.from_entries(Enum.map(payloads, &store_entry/1))

    validate_line_count!(store, count)
    validate_row_count!(store, inputs)

    # Rows painted from a highlight that does not describe this text get a full compare once it does.
    {highlight_fp, highlight_cursor} =
      if inputs.highlight_synced?,
        do: {inputs.highlight_fp, inputs.highlight_cursor},
        else: {nil, nil}

    state = %__MODULE__{
      store: store,
      compose_fp: inputs.compose_fp,
      compose_base_fp: inputs.compose_base_fp,
      highlight_fp: highlight_fp,
      palette_fp: inputs.palette_fp.(),
      highlight_cursor: highlight_cursor,
      line_count: inputs.line_count,
      layout: layout(inputs),
      revision: if(prev == nil, do: 1, else: prev.revision + 1)
    }

    {state,
     %{
       payloads: payloads,
       inserted_payloads: payloads,
       row_delta: nil,
       source_splices: [],
       digest: ResidentStore.digest(store),
       retained_rows: retained_of(payloads),
       rasterized: rasterized_of(payloads),
       spliced: 0,
       work: ResidentStore.work(store)
     }, font_registry}
  end

  defp hydrate(_prev, _inputs, _reason),
    do: raise(ArgumentError, "resident hydration requires a complete source from line zero")

  defp reuse(prev, font_registry) do
    {prev,
     %{
       payloads: [],
       inserted_payloads: [],
       row_delta: empty_delta(ResidentStore.size(prev.store)),
       source_splices: [],
       digest: ResidentStore.digest(prev.store),
       retained_rows: %{},
       rasterized: 0,
       spliced: 0,
       work: %{rows_visited: 0, rows_copied: 0, rows_emitted: 0, chunks_touched: 0}
     }, font_registry}
  end

  # A frontend keyframe cannot reference or patch its now-empty adapter cache.
  # Materialize the already-complete renderer-owned store directly; this avoids
  # recomposing or refetching the whole buffer while still emitting every row.
  defp materialize_keyframe(state, %{row_delta: nil} = result), do: {state, result}

  defp materialize_keyframe(state, result) do
    payloads = ResidentStore.payloads(state.store)

    {state,
     %{
       result
       | payloads: payloads,
         inserted_payloads: payloads,
         row_delta: nil,
         retained_rows: retained_of(payloads),
         rasterized: result.rasterized,
         work: %{result.work | rows_emitted: length(payloads)}
     }}
  end

  # What the frame did to each source line, for consumers that follow lines. With one row per line before and after,
  # that is the row splices themselves.
  defp line_splices(source_splices, edits, prev, inputs) do
    if uniform?(prev, inputs),
      do: source_splices,
      else: FoldSplices.line_splices(source_splices, edits)
  end

  defp splice(prev, inputs, source_splices, line_splices, operation) do
    # Splices address the store before the edits; the lines they insert are read at their current positions.
    inserted_ranges = EditDelta.inserted_line_ranges(source_splices)

    dirty =
      Enum.reduce(inserted_ranges, MapSet.new(), fn {first, last}, dirty ->
        Enum.reduce(first..last//1, dirty, &MapSet.put(&2, &1))
      end)

    {groups, font_registry} = inputs.build_dirty.(dirty, inputs.font_registry)

    {store, payloads, splices, _shift, work} =
      Enum.reduce(
        Enum.zip(source_splices, inserted_ranges),
        {prev.store, [], [], 0,
         %{rows_visited: 0, rows_copied: 0, rows_emitted: 0, chunks_touched: 0}},
        fn {{start, delete_count, _insert_count}, {current_first, current_last}},
           {store, payloads, splices, shift, work} ->
          inserted = Enum.flat_map(current_first..current_last//1, &Map.fetch!(groups, &1))

          first = ResidentStore.visual_rank(prev.store, start)
          last = ResidentStore.visual_rank(prev.store, start + delete_count)
          removed = last - first

          next =
            ResidentStore.replace_range(
              store,
              first + shift,
              removed,
              Enum.map(inserted, &store_entry/1)
            )

          splice = RowSplice.new(first, removed, Enum.map(inserted, & &1.row))

          {next, Enum.reverse(inserted, payloads), [splice | splices],
           shift + RowSplice.insert_count(splice) - removed,
           Map.merge(work, ResidentStore.work(next), fn _key, a, b -> a + b end)}
        end
      )

    validate_line_count!(store, inputs.line_count)
    validate_row_count!(store, inputs)

    {:ok, row_delta} =
      RowDelta.new(
        ResidentStore.size(prev.store),
        ResidentStore.size(store),
        Enum.reverse(splices)
      )

    inserted_payloads = Enum.reverse(payloads)
    Minga.Telemetry.execute([:minga, :render, :resident_work], work, %{operation: operation})

    state =
      prev
      |> advance(store, inputs, row_delta)
      |> follow_highlight(operation, inputs, fold_lines_replaced?(source_splices, prev, inputs))

    {state,
     %{
       payloads: inserted_payloads,
       inserted_payloads: inserted_payloads,
       row_delta: row_delta,
       source_splices: line_splices,
       digest: ResidentStore.digest(store),
       retained_rows: retained_of(inserted_payloads),
       rasterized: rasterized_of(inserted_payloads),
       spliced:
         Enum.reduce(row_delta.splices, 0, fn splice, count ->
           count + max(splice.delete_count, RowSplice.insert_count(splice))
         end),
       work: work
     }, font_registry}
  end

  # The revision names the resident text a frontend holds, and a frontend moves to the next one only by applying row
  # splices (`gui_resident_semantics` in docs/GUI_PROTOCOL.md). A frame that splices no row, such as a restyle whose
  # candidates all paint as they did, keeps it.
  defp advance(prev, store, inputs, %RowDelta{splices: []}),
    do: %{prev | store: store, line_count: inputs.line_count, layout: layout(inputs)}

  defp advance(prev, store, inputs, %RowDelta{}),
    do: %{
      prev
      | store: store,
        line_count: inputs.line_count,
        layout: layout(inputs),
        revision: prev.revision + 1
    }

  # Invariant: every stored row was painted from a highlight that described the frame's text, or its line is one the
  # highlight stamps once it does, or the state has forgotten its cursor and fingerprint so the next restyle compares
  # every line.
  # A restyle brings every row up to the highlight it read.
  # Edit splices do not: a highlight change they did not look at, and the lines the edits stamped, stay pending.
  # The highlight stamps exactly the lines each edit touched, so an edit frame drawn before it followed the edits
  # keeps the invariant only when its splices replaced no other line. A fold that opens, closes or changes size
  # replaces its first line's row, and a line whose virtual lines changed replaces its group; neither line was
  # stamped by an edit, so such a frame forgets too.
  defp follow_highlight(state, :restyle, inputs, _fold_lines_replaced?),
    do: %{state | highlight_fp: inputs.highlight_fp, highlight_cursor: inputs.highlight_cursor}

  defp follow_highlight(state, :splices, %{highlight_synced?: true}, _fold_lines_replaced?),
    do: state

  defp follow_highlight(state, :splices, _inputs, true), do: forget_highlight(state)

  defp follow_highlight(state, :splices, inputs, false) do
    case EditDelta.line_splices_with_coverage(inputs.edit_deltas) do
      {_splices, :exact} -> state
      {_splices, :widened} -> forget_highlight(state)
    end
  end

  # True when a fold or virtual-line change made the frame replace lines that its edits did not.
  defp fold_lines_replaced?(source_splices, prev, inputs) do
    if uniform?(prev, inputs),
      do: false,
      else: source_splices != EditDelta.line_splices(inputs.edit_deltas)
  end

  defp forget_highlight(state), do: %{state | highlight_fp: nil, highlight_cursor: nil}

  defp validate_line_count!(store, expected) do
    count = ResidentStore.line_count(store)

    if count != expected do
      raise ArgumentError, "resident build produced #{count} source starts for #{expected} lines"
    end
  end

  # An unwrapped store holds a row for every line its layout has, hidden or not. The scroll stage admits, clamps and
  # anchors the window from that layout, so a store with any other row count would put every rank it converted on
  # the wrong row.
  defp validate_row_count!(store, %{layout: %RowLayout{} = layout}) do
    rows = ResidentStore.size(store)
    expected = RowLayout.store_rows(layout)

    if rows != expected do
      raise ArgumentError, "resident build produced #{rows} rows for a layout of #{expected} rows"
    end
  end

  defp validate_row_count!(_store, _inputs), do: :ok

  defp empty_delta(count) do
    {:ok, delta} = RowDelta.new(count, count, [])
    delta
  end

  # A highlight that has just appeared, such as the empty one a buffer publishes when it registers with the parser,
  # has nothing to paint until it describes the frame's text. Rebuilding the store for it would only repaint every row
  # as it is. The rows stay, and so does the composition they were painted with, so the frame that brings the
  # highlight's colors rebuilds the store once, with them. Only the highlight's arrival may differ: any other
  # composition change rebuilds at once.
  @spec awaiting_first_highlight?(t(), map()) :: boolean()
  defp awaiting_first_highlight?(prev, inputs),
    do: prev.compose_base_fp == inputs.compose_base_fp and inputs.highlight_pending?

  # A row splice costs several times what building the same row in a hydration costs, on the BEAM and in every
  # frontend that applies it, so a restyle that replaces a large share of the store rebuilds it whole instead. A
  # document's first colors repaint nearly every line. Small documents keep their splices: hydrating them saves
  # little, and their frames stay small.
  @bulk_restyle_min_lines 256
  @bulk_restyle_share 4

  @spec bulk_restyle?([source_splice()], non_neg_integer()) :: boolean()
  defp bulk_restyle?(splices, line_count) do
    replaced = Enum.reduce(splices, 0, fn {_start, removed, _inserted}, acc -> acc + removed end)
    replaced >= @bulk_restyle_min_lines and replaced * @bulk_restyle_share >= line_count
  end

  defp hydration_reason(_previous, %{hydration_reason: reason}) when reason != nil, do: reason
  defp hydration_reason(nil, _), do: :initial
  defp hydration_reason(_, %{reset?: true}), do: :reset_required

  # Only a highlight appearing or going away changes the composition without changing its base.
  defp hydration_reason(
         %__MODULE__{compose_base_fp: base, compose_fp: painted},
         %{compose_base_fp: base, compose_fp: current}
       )
       when painted != current,
       do: :highlight_presence

  defp hydration_reason(_, _), do: :composition_context

  @doc """
  Builds the store entry for a visual row, with the number of source lines the row stands for.

  The row owns that count (`Row.source_lines/1`): one for a line's first row, a fold header's own count (one in a
  resident store, whose hidden lines keep their rows), and none for a row that belongs to the line before it.
  """
  @spec store_entry(VisualRow.t()) :: ResidentStore.entry()
  def store_entry(%VisualRow{row: %Row{} = row} = payload),
    do: ResidentStore.entry(row.row_id, row.content_hash, payload, Row.source_lines(row))

  defp retained_of(payloads),
    do: Map.new(payloads, &VisualRow.retained_row/1)

  defp rasterized_of(payloads), do: Enum.count(payloads, &(not VisualRow.reused?(&1)))
end
