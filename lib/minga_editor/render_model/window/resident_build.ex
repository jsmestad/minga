defmodule MingaEditor.RenderModel.Window.ResidentBuild do
  @moduledoc "Renderer-owned delta-driven resident composition state."

  alias Minga.Buffer.EditDelta
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.RowSplice
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.UI.FontRegistry

  @type payload :: VisualRow.t()
  @type retained_rows :: %{optional(Row.row_id()) => {non_neg_integer(), Row.t()}}
  @type t :: %__MODULE__{
          store: ResidentStore.t(),
          compose_fp: integer() | nil,
          highlight_fp: integer() | nil,
          palette_fp: integer() | nil,
          line_count: non_neg_integer(),
          revision: pos_integer()
        }
  defstruct store: %ResidentStore{},
            compose_fp: nil,
            highlight_fp: nil,
            palette_fp: nil,
            line_count: 0,
            revision: 1

  @typedoc """
  One replaced run of source lines, addressed in the store before the frame's edits. Splices in a plan are
  ascending and disjoint; the lines one inserts start at its `base_start` plus the net lines added by the
  splices before it.
  """
  @type source_splice :: EditDelta.line_splice()

  @typedoc """
  What a frame does to the store.

  `{:restyle, edit_splices}` is the plan for new highlight spans: the frame's own edit splices (possibly none), to
  which `run/2` adds a one-line splice for every other line whose rows were painted from different styled segments.
  A wrapped line is compared as one line, so its splice replaces all of its rows.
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
          required(:highlight_fp) => integer() | nil,
          required(:palette_fp) => (-> integer() | nil),
          required(:line_hashes) => (-> [non_neg_integer()]),
          required(:reset?) => boolean(),
          required(:hydration_reason) => atom() | nil,
          required(:keyframe?) => boolean(),
          required(:retained_rows) => retained_rows(),
          required(:edit_deltas) => [EditDelta.t()],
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
          splice(prev, inputs, source_splices, :splices)

        {:restyle, edit_splices} ->
          source_splices = restyle_splices(prev.store, edit_splices, inputs.line_hashes.())
          splice(prev, inputs, source_splices, :restyle)
      end

    {state, result} =
      if inputs.keyframe?, do: materialize_keyframe(state, result), else: {state, result}

    {state, result, font_registry}
  end

  @spec validate_source!(source(), plan()) :: :ok
  defp validate_source!(_source, {:hydrate, _reason}), do: :ok
  defp validate_source!(_source, :reuse), do: :ok

  # Restyling compares every line, so it needs the whole document, as hydration does.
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

  # New highlight spans alone do not rebuild the document: lines are compared one by one and only the rows of lines
  # painted from different segments are replaced. A new theme or face registry repaints every row, so it hydrates. The
  # palette is part of the highlight fingerprint, so it is only hashed when that fingerprint changed.
  defp transition(prev, inputs) do
    cond do
      inputs.reset? or prev.compose_fp != inputs.compose_fp ->
        :hydrate

      prev.highlight_fp == inputs.highlight_fp ->
        delta_transition(inputs.edit_deltas, prev.line_count, inputs.line_count)

      prev.palette_fp != inputs.palette_fp.() ->
        :hydrate

      true ->
        restyle_transition(prev, inputs)
    end
  end

  defp restyle_transition(prev, inputs) do
    case delta_transition(inputs.edit_deltas, prev.line_count, inputs.line_count) do
      :reuse -> {:restyle, []}
      {:splices, edit_splices} -> {:restyle, edit_splices}
      :hydrate -> :hydrate
    end
  end

  @doc """
  Returns the splices that bring the store up to date with new highlight spans.

  `edit_splices` are the frame's own edits, addressed in the store before them. `line_hashes` holds one hash per
  current line, in order: the row input hash of an unwrapped line, or the wrap hash of a wrapped line. A line
  outside the edits whose stored rows were painted from a different hash is restyled in place, and neighbouring
  restyled lines share one splice. The result is ascending and disjoint.

  A restyled run is never joined to an edit's splice, even when the two touch. An in-place splice replaces as
  many lines as it removes, so consumers that follow source lines (the diagnostic index, and the frontends that
  apply the row splices to their retained diagnostics) re-project those lines instead of treating them as deleted.
  A wrapped line's splice still replaces as many source lines as it removes, even when the line now wraps onto a
  different number of rows.

  The comparison is by row, not by span: a stored hash is exactly what that row was painted from, so rows painted
  from spans that an earlier edit left misaligned are repainted without any mapping between old and new offsets.
  """
  @spec restyle_splices(ResidentStore.t(), [source_splice()], [non_neg_integer()]) ::
          [source_splice()]
  def restyle_splices(%ResidentStore{} = store, edit_splices, line_hashes)
      when is_list(edit_splices) and is_list(line_hashes) do
    store
    |> stored_line_hashes()
    |> changed_lines(line_hashes, 0, edit_splices, [])
    |> Enum.reverse()
  end

  # One hash per source line, read from the row that starts the line. Wrap continuations stand for no source line,
  # so they add none. The first row of a wrapped line carries the hash of the whole line it was wrapped from.
  defp stored_line_hashes(store) do
    for %{source_lines: 1, payload: payload} <- ResidentStore.entries(store) do
      stored_line_hash(payload)
    end
  end

  defp stored_line_hash(%VisualRow{wrap_line_hash: wrap_line_hash}) when wrap_line_hash != nil,
    do: wrap_line_hash

  defp stored_line_hash(%VisualRow{input_hash: input_hash}), do: input_hash
  defp stored_line_hash(_payload), do: nil

  # Walks stored and current lines together. Returns splices in descending order.
  defp changed_lines(stored, current, line, [], acc),
    do: restyled_runs(stored, current, line, nil, acc)

  defp changed_lines(stored, current, line, [{start, delete_count, insert_count} | edits], acc) do
    {stored_before, stored_rest} = Enum.split(stored, start - line)
    {current_before, current_rest} = Enum.split(current, start - line)
    acc = restyled_runs(stored_before, current_before, line, nil, acc)

    changed_lines(
      Enum.drop(stored_rest, delete_count),
      Enum.drop(current_rest, insert_count),
      start + delete_count,
      edits,
      [{start, delete_count, insert_count} | acc]
    )
  end

  # `run` is the restyled run being extended, as `{first_line, length}`, or nil between runs.
  defp restyled_runs([hash | stored], [hash | current], line, run, acc) when hash != nil,
    do: restyled_runs(stored, current, line + 1, nil, close_run(run, acc))

  defp restyled_runs([_stored | stored], [_current | current], line, nil, acc),
    do: restyled_runs(stored, current, line + 1, {line, 1}, acc)

  defp restyled_runs([_stored | stored], [_current | current], line, {first, length}, acc),
    do: restyled_runs(stored, current, line + 1, {first, length + 1}, acc)

  defp restyled_runs(_stored, _current, _line, run, acc), do: close_run(run, acc)

  defp close_run(nil, acc), do: acc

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

    state = %__MODULE__{
      store: store,
      compose_fp: inputs.compose_fp,
      highlight_fp: inputs.highlight_fp,
      palette_fp: inputs.palette_fp.(),
      line_count: inputs.line_count,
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

  defp splice(prev, inputs, source_splices, operation) do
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

    {:ok, row_delta} =
      RowDelta.new(
        ResidentStore.size(prev.store),
        ResidentStore.size(store),
        Enum.reverse(splices)
      )

    inserted_payloads = Enum.reverse(payloads)
    Minga.Telemetry.execute([:minga, :render, :resident_work], work, %{operation: operation})

    state = %{
      prev
      | store: store,
        highlight_fp: inputs.highlight_fp,
        line_count: inputs.line_count,
        revision: prev.revision + 1
    }

    {state,
     %{
       payloads: inserted_payloads,
       inserted_payloads: inserted_payloads,
       row_delta: row_delta,
       source_splices: source_splices,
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

  defp validate_line_count!(store, expected) do
    count = ResidentStore.line_count(store)

    if count != expected do
      raise ArgumentError, "resident build produced #{count} source starts for #{expected} lines"
    end
  end

  defp empty_delta(count) do
    {:ok, delta} = RowDelta.new(count, count, [])
    delta
  end

  defp hydration_reason(_previous, %{hydration_reason: reason}) when reason != nil, do: reason
  defp hydration_reason(nil, _), do: :initial
  defp hydration_reason(_, %{reset?: true}), do: :reset_required
  defp hydration_reason(_, _), do: :composition_context

  @doc """
  Builds the store entry for a visual row, with the number of source lines the row stands for.

  A wrap continuation belongs to the line its first row starts, so it stands for none. Every other row stands for one line.
  """
  @spec store_entry(VisualRow.t()) :: ResidentStore.entry()
  def store_entry(%VisualRow{row: %Row{row_type: :wrap_continuation} = row} = payload),
    do: ResidentStore.entry(row.row_id, row.content_hash, payload, 0)

  def store_entry(%VisualRow{row: %Row{} = row} = payload),
    do: ResidentStore.entry(row.row_id, row.content_hash, payload, 1)

  defp retained_of(payloads),
    do: Map.new(payloads, &VisualRow.retained_row/1)

  defp rasterized_of(payloads), do: Enum.count(payloads, &(not VisualRow.reused?(&1)))
end
