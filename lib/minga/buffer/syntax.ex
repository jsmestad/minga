defmodule Minga.Buffer.Syntax do
  @moduledoc """
  A buffer's accepted syntax: the parser's capture names, its per-line highlight records in a `Minga.Language.Highlight.LineSpans` store, and the parse they came from.

  It is plain data with pure transitions. Two processes hold one: the buffer process owns the accepted syntax, and the Editor keeps a presentation copy of each buffer's syntax. It knows nothing about themes, faces or semantic tokens; the editor's highlight presentation adds those for painting.

  ## The buffer's syntax

  The buffer decides which parse result is current. `for_registration/1` starts the syntax of a new parser registration. `accept_names/3`, `accept_result/4` and `accept_completion/2` take what the parser sends, ordered first by registration `generation`, then by the buffer change sequence the parse read and its `version`: a foreign generation, an older sequence or an older version is stale, and the same or a newer one replaces. The store keeps the records at the sequence they were parsed from (`sequence`). The buffer never moves them through its edits; whoever paints carries them forward.

  ## The Editor's copy

  The copy follows each buffer change with `apply_buffer_change/3`, so its lines stay on their characters between results. `adopt/3` takes a publication of the buffer's syntax together with the buffer's edits since the publication's sequence: it carries the published records through those edits to the copy's sequence and compares them with the copy line by line, so only lines whose records changed are stamped. A snippet or a review side, which has no buffer behind it, takes its one result with `put_snippet_lines/2`. Every adopted result advances `result`, and a store that no longer has a line for each line of the text takes a new `identity`, so a renderer can tell which lines to repaint.

  ## Parser correlation

  The parse a result belongs to is held as plain data: the parser registration `generation`, the parse `version`, and the buffer change sequence the parse read (`parsed_sequence`). `completed` holds the same three values for the newest parse the parser said it finished. The syntax is settled when the newest parse is also the completed one (`parse_settled?/1`).
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.EditDelta
  alias Minga.Language.Highlight.LineSpans
  alias Minga.Language.Highlight.LineSpans.Record

  defstruct capture_names: {},
            lines: nil,
            sequence: 0,
            identity: nil,
            result: 0,
            generation: nil,
            version: 0,
            parsed_sequence: 0,
            completed: nil,
            source: nil

  @typedoc "The parse a result belongs to: its registration generation, its version, and the buffer change sequence it read."
  @type parse :: {generation :: reference(), version :: non_neg_integer(), ChangeLog.sequence()}

  @typedoc "The buffer's edits after a publication's sequence, in edit order, or `:unavailable` when the buffer no longer has them."
  @type deltas :: [EditDelta.t()] | :unavailable

  @typedoc "What `adopt/3` did: took the publication, found it ahead of the copy, or could not align it."
  @type adoption :: {:adopted, t()} | :ahead | :unaligned

  @typedoc "Edits between two buffer change sequences, `(from, to]` in edit order, or `:unavailable`."
  @type edits ::
          (ChangeLog.sequence(), ChangeLog.sequence() -> {:ok, [EditDelta.t()]} | :unavailable)

  @typedoc "A buffer's parser-derived syntax."
  @type t :: %__MODULE__{
          capture_names: tuple(),
          lines: LineSpans.t() | nil,
          sequence: ChangeLog.sequence(),
          identity: reference() | nil,
          result: non_neg_integer(),
          generation: reference() | nil,
          version: non_neg_integer(),
          parsed_sequence: ChangeLog.sequence(),
          completed: parse() | nil,
          source: {reference() | nil, non_neg_integer()} | nil
        }

  @doc "Returns syntax with no capture names, no line store and no parser correlation."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Returns the empty syntax of a new parser registration `generation`, which accepts only that generation's results."
  @spec for_registration(reference()) :: t()
  def for_registration(generation) when is_reference(generation),
    do: %__MODULE__{generation: generation}

  # ── Accepting parser output (the buffer) ────────────────────────────

  @doc """
  Takes the capture names of `parse`, or returns `:stale` for a foreign generation or an older parse version.
  """
  @spec accept_names(t(), parse(), [String.t()]) :: {:accepted, t()} | :stale
  def accept_names(%__MODULE__{} = syntax, parse, names) when is_list(names) do
    if current_parse?(syntax, parse),
      do: {:accepted, syntax |> put_names(names) |> correlate(parse)},
      else: :stale
  end

  @doc """
  Stores the per-line records of one parse result, read from buffer change `parsed_sequence` of `parse`.

  The result is ordered by generation, then by the sequence it was parsed from and its version. A foreign generation, an older sequence than the stored records or an older version is `:stale`; the same or a newer sequence replaces the records, which keep that sequence. A result parsed from text after `current`, the buffer's sequence now, cannot exist and is `:ahead`.
  """
  @spec accept_result(t(), parse(), LineSpans.lines(), ChangeLog.sequence()) ::
          {:accepted, t()} | :stale | :ahead
  def accept_result(%__MODULE__{}, {_generation, _version, parsed}, _lines, current)
      when parsed > current,
      do: :ahead

  def accept_result(
        %__MODULE__{sequence: stored} = syntax,
        {_, _, parsed} = parse,
        lines,
        _current
      )
      when is_tuple(lines) do
    if parsed >= stored and current_parse?(syntax, parse),
      do: {:accepted, syntax |> store_result(parsed, lines) |> correlate(parse)},
      else: :stale
  end

  @doc "Records that the parser finished `parse`, every result of it delivered, or returns `:stale`."
  @spec accept_completion(t(), parse()) :: {:accepted, t()} | :stale
  def accept_completion(%__MODULE__{} = syntax, parse) do
    if current_parse?(syntax, parse),
      do: {:accepted, %{correlate(syntax, parse) | completed: parse}},
      else: :stale
  end

  @spec current_parse?(t(), parse()) :: boolean()
  defp current_parse?(
         %__MODULE__{generation: generation, version: current},
         {generation, version, _}
       )
       when is_reference(generation),
       do: version >= current

  defp current_parse?(%__MODULE__{}, _parse), do: false

  @spec correlate(t(), parse()) :: t()
  defp correlate(syntax, {generation, version, sequence}),
    do: %{syntax | generation: generation, version: version, parsed_sequence: sequence}

  # The records of a result parsed from `sequence`. The first store takes an identity; the buffer's store is never
  # compared line by line, because the Editor compares each result with its own copy.
  @spec store_result(t(), ChangeLog.sequence(), LineSpans.lines()) :: t()
  defp store_result(%__MODULE__{lines: nil} = syntax, sequence, lines),
    do:
      put_lines(
        %{syntax | identity: make_ref()},
        LineSpans.reset(LineSpans.new(0), lines),
        sequence
      )

  defp store_result(%__MODULE__{lines: store} = syntax, sequence, lines),
    do: put_lines(syntax, LineSpans.reset(store, lines), sequence)

  @doc """
  Returns whether the newest parse this syntax has heard from is complete, so nothing more of it is on its way.

  The generation, the version and the sequence the parse read must all match the completed parse.
  """
  @spec parse_settled?(t()) :: boolean()
  def parse_settled?(%__MODULE__{
        generation: generation,
        version: version,
        parsed_sequence: sequence,
        completed: {generation, version, sequence}
      })
      when is_reference(generation),
      do: true

  def parse_settled?(%__MODULE__{}), do: false

  @doc """
  Resets only the parser version while preserving the registration generation.

  A restarted parser counts versions from 1 again, so the completed parse is forgotten too: a new parse that reuses its version is not settled until it completes. Syntax with no correlation is returned as it is.
  """
  @spec reset_parser_version(t()) :: t()
  def reset_parser_version(%__MODULE__{generation: generation} = syntax)
      when is_reference(generation),
      do: %{syntax | version: 0, completed: nil}

  def reset_parser_version(%__MODULE__{} = syntax), do: syntax

  @doc "Returns the parser registration generation the syntax is correlated with, or `nil`."
  @spec parser_generation(t()) :: reference() | nil
  def parser_generation(%__MODULE__{generation: generation}), do: generation

  @doc "Returns the newest parse the syntax has heard from, or `nil` when it has no correlation."
  @spec parse(t()) :: parse() | nil
  def parse(%__MODULE__{generation: nil}), do: nil

  def parse(%__MODULE__{generation: generation, version: version, parsed_sequence: sequence}),
    do: {generation, version, sequence}

  @doc "Returns the newest parse the parser said it finished, or `nil`."
  @spec completed(t()) :: parse() | nil
  def completed(%__MODULE__{completed: completed}), do: completed

  @doc "Returns the buffer change sequence the line store describes."
  @spec sequence(t()) :: ChangeLog.sequence()
  def sequence(%__MODULE__{sequence: sequence}), do: sequence

  # ── Capture names ────────────────────────────────────────────────────

  @doc "Stores capture names from a `highlight_names` event."
  @spec put_names(t(), [String.t()]) :: t()
  def put_names(%__MODULE__{} = syntax, names) when is_list(names),
    do: %{syntax | capture_names: List.to_tuple(names)}

  @doc "Returns the capture names, indexed by capture id."
  @spec capture_names(t()) :: tuple()
  def capture_names(%__MODULE__{capture_names: names}), do: names

  @doc "Returns the name of capture `id`, or `nil` when there is no such capture."
  @spec capture_name(t(), integer()) :: String.t() | nil
  def capture_name(%__MODULE__{capture_names: names}, id)
      when is_integer(id) and id >= 0 and id < tuple_size(names),
      do: elem(names, id)

  def capture_name(%__MODULE__{}, _id), do: nil

  # ── The line store ───────────────────────────────────────────────────

  @doc """
  Stores the per-line records of the one highlight result of a text no buffer holds: a snippet in a hover or a chat message, or one side of a diff review.

  Every line is stamped. The store takes no buffer change sequence, so the text must not change under it; a new text takes new syntax.
  """
  @spec put_snippet_lines(t(), LineSpans.lines()) :: t()
  def put_snippet_lines(%__MODULE__{} = syntax, lines) when is_tuple(lines),
    do: %{
      syntax
      | lines: LineSpans.reset(LineSpans.new(0), lines),
        identity: make_ref(),
        result: syntax.result + 1
    }

  @doc """
  Carries the Editor's copy of the line store through one buffer change, numbered `sequence`.

  A change the store already reflects, because a result parsed from it or from later text arrived first, is skipped. A change with no delta (a replaced document, a batch, an undo too large to describe) cannot say which line moved where, so it drops every line's records and lines paint without syntax until the next result arrives. The emptied store no longer has a line for each line of the text, so it takes a new identity.
  """
  @spec apply_buffer_change(t(), EditDelta.t() | nil, ChangeLog.sequence()) :: t()
  def apply_buffer_change(%__MODULE__{sequence: seen} = syntax, _delta, sequence)
      when sequence <= seen,
      do: syntax

  def apply_buffer_change(%__MODULE__{lines: nil} = syntax, _delta, sequence),
    do: %{syntax | sequence: sequence}

  def apply_buffer_change(%__MODULE__{lines: %LineSpans{} = store} = syntax, nil, sequence),
    do: %{
      syntax
      | lines: LineSpans.reset(store, {}),
        identity: make_ref(),
        sequence: sequence,
        source: nil
    }

  def apply_buffer_change(%__MODULE__{lines: %LineSpans{} = store} = syntax, delta, sequence),
    do: %{syntax | lines: splice_through(store, delta), sequence: sequence}

  @doc """
  Returns the syntax a frame of the text at buffer change `sequence` paints from, without changing this one.

  When the store is behind `sequence`, the result's store is the one `apply_buffer_change/3` will produce from the edits `edits` returns. When they are unavailable, or the store is ahead, the result has no records and no store identity, so it paints lines without syntax and no renderer's cursor matches it. The result keeps this syntax's `sequence`, so `matches?/2` still says the stored syntax has not followed the edits.
  """
  @spec following(t(), ChangeLog.sequence(), edits()) :: t()
  def following(%__MODULE__{lines: nil} = syntax, _sequence, _edits), do: syntax
  def following(%__MODULE__{sequence: sequence} = syntax, sequence, _edits), do: syntax

  def following(
        %__MODULE__{lines: %LineSpans{} = store, sequence: from} = syntax,
        sequence,
        edits
      )
      when sequence > from do
    case edits.(from, sequence) do
      {:ok, deltas} -> %{syntax | lines: Enum.reduce(deltas, store, &splice_through(&2, &1))}
      :unavailable -> without_records(syntax)
    end
  end

  def following(%__MODULE__{} = syntax, _sequence, _edits), do: without_records(syntax)

  # The edit's own splices, one delta at a time, as the buffer events carry them.
  @spec splice_through(LineSpans.t(), EditDelta.t()) :: LineSpans.t()
  defp splice_through(store, delta), do: LineSpans.edit(store, delta)

  # No records and no store identity, so nothing is painted from another line and no cursor matches a real store.
  @spec without_records(t()) :: t()
  defp without_records(syntax), do: %{syntax | lines: LineSpans.new(0), identity: nil}

  @doc """
  Adopts `publication`, the buffer's syntax, into this copy, carrying its records through `deltas`, the buffer's edits after the publication's sequence when it published.

  The publication's records describe the text at its sequence P, and the deltas take them to the buffer's sequence S then. This copy describes the text at its own sequence M:

    * P at or below M, and M at or below S: the records are carried through the first M - P deltas and compared with the copy line by line, so only lines whose records changed are stamped.
    * P above M: `:ahead`. The copy has not followed the edits up to P yet; the caller holds the publication and adopts it again after following them.
    * M above S, or `:unavailable` deltas: `:unaligned`. The copy is left as it is, never blanked.

  A copy with no store yet takes the records carried to S, so the buffer changes up to S that it hears afterwards are skipped. A publication with no store (a new registration, a freed syntax) is adopted whatever the deltas, and so is one whose store has no records (a cleared syntax) when the copy has records and cannot place it: every line is repainted, because no line can keep records the buffer withdrew. A publication of the same records the copy already took (new capture names, a completed parse) updates only the names and the parse correlation.
  """
  @spec adopt(t(), t(), deltas()) :: adoption()
  def adopt(%__MODULE__{} = copy, %__MODULE__{lines: nil} = publication, _deltas),
    do: {:adopted, %{publication | sequence: copy.sequence, result: copy.result + 1, source: nil}}

  def adopt(%__MODULE__{source: source} = copy, %__MODULE__{} = publication, deltas) do
    if source == source(publication),
      do: {:adopted, adopt_correlation(copy, publication)},
      else: copy |> adopt_records(publication, deltas) |> adopt_without_records(copy, publication)
  end

  # Records the copy cannot place are adopted anyway when there are none: no line can keep what they withdrew.
  @spec adopt_without_records(adoption(), t(), t()) :: adoption()
  defp adopt_without_records(:unaligned, copy, %__MODULE__{lines: published} = publication) do
    cond do
      LineSpans.any_records?(published) -> :unaligned
      has_records?(copy) -> {:adopted, adopt_withdrawn(copy, publication)}
      true -> :unaligned
    end
  end

  defp adopt_without_records(adoption, _copy, _publication), do: adoption

  @spec adopt_records(t(), t(), deltas()) :: adoption()
  defp adopt_records(_copy, _publication, :unavailable), do: :unaligned

  defp adopt_records(%__MODULE__{lines: nil} = copy, publication, deltas) do
    published_through = publication.sequence + length(deltas)

    if copy.sequence <= published_through do
      store = Enum.reduce(deltas, publication.lines, &splice_through(&2, &1))
      lines = LineSpans.reset(LineSpans.new(0), LineSpans.lines(store))

      adopted =
        %{adopt_correlation(copy, publication) | identity: make_ref()}
        |> put_lines(lines, published_through)

      {:adopted, adopted}
    else
      :unaligned
    end
  end

  defp adopt_records(%__MODULE__{sequence: seen}, %__MODULE__{sequence: published}, _deltas)
       when published > seen,
       do: :ahead

  # The copy passed the publication's edits when there are fewer of them than the changes it followed since.
  defp adopt_records(%__MODULE__{sequence: seen} = copy, publication, deltas) do
    followed = seen - publication.sequence
    {carried, _rest} = Enum.split(deltas, followed)

    if length(carried) == followed do
      store = Enum.reduce(carried, publication.lines, &splice_through(&2, &1))
      replaced = LineSpans.replace(copy.lines, LineSpans.lines(store))
      {:adopted, put_lines(adopt_correlation(copy, publication), replaced, seen)}
    else
      :unaligned
    end
  end

  # Every line repainted with no records; the copy keeps its sequence.
  @spec adopt_withdrawn(t(), t()) :: t()
  defp adopt_withdrawn(copy, publication) do
    store = LineSpans.reset(copy.lines || LineSpans.new(0), {})

    %{adopt_correlation(copy, publication) | identity: make_ref()}
    |> put_lines(store, copy.sequence)
  end

  # The publication's names and parse correlation, and the records it was taken from.
  @spec adopt_correlation(t(), t()) :: t()
  defp adopt_correlation(copy, publication) do
    %{
      copy
      | capture_names: publication.capture_names,
        generation: publication.generation,
        version: publication.version,
        parsed_sequence: publication.parsed_sequence,
        completed: publication.completed,
        source: source(publication)
    }
  end

  @spec source(t()) :: {reference() | nil, non_neg_integer()}
  defp source(%__MODULE__{identity: identity, result: result}), do: {identity, result}

  @doc """
  Withdraws every syntax highlight of the parser registration `generation`, whatever text the store describes.

  Every line's records go, the result counter advances, the store takes a new identity so every line is repainted, and the store keeps its sequence so the next real result is accepted or dropped by the usual rules. The newest parse counts as completed, since nothing more is coming for it. Syntax correlated with another generation, or with none, is left alone (`:foreign`).
  """
  @spec clear_syntax(t(), reference()) :: {:ok, t()} | :foreign
  def clear_syntax(%__MODULE__{generation: generation} = syntax, generation)
      when is_reference(generation) do
    cleared = clear_line_store(syntax)
    {:ok, %{cleared | completed: {generation, syntax.version, syntax.parsed_sequence}}}
  end

  def clear_syntax(%__MODULE__{}, _generation), do: :foreign

  @spec clear_line_store(t()) :: t()
  defp clear_line_store(%__MODULE__{lines: nil} = syntax),
    do: %{syntax | result: syntax.result + 1}

  # The emptied store has no line for the text's lines, so a new identity makes a renderer repaint every line.
  defp clear_line_store(%__MODULE__{lines: %LineSpans{} = store} = syntax),
    do:
      put_lines(
        %{syntax | identity: make_ref()},
        LineSpans.reset(store, {}),
        syntax.sequence
      )

  @spec put_lines(t(), LineSpans.t(), ChangeLog.sequence()) :: t()
  defp put_lines(syntax, store, sequence),
    do: %{syntax | lines: store, sequence: sequence, result: syntax.result + 1}

  @doc "Returns whether the line store has followed every buffer change up to `sequence`. With no store it has, because it paints nothing."
  @spec matches?(t(), ChangeLog.sequence()) :: boolean()
  def matches?(%__MODULE__{lines: nil}, _sequence), do: true
  def matches?(%__MODULE__{sequence: sequence}, sequence), do: true
  def matches?(%__MODULE__{}, _sequence), do: false

  # ── Queries ──────────────────────────────────────────────────────────

  @doc "Returns the line store's identity: a new reference whenever the store stops having a line for each line of the text, or `nil`."
  @spec identity(t()) :: reference() | nil
  def identity(%__MODULE__{identity: identity}), do: identity

  @doc "Returns the line store's revision, or 0 with no store."
  @spec revision(t()) :: LineSpans.revision()
  def revision(%__MODULE__{lines: nil}), do: 0
  def revision(%__MODULE__{lines: %LineSpans{} = store}), do: LineSpans.revision(store)

  @doc "Returns the lines a result or an edit stamped after `revision`, ascending."
  @spec changed_lines(t(), LineSpans.revision()) :: [non_neg_integer()]
  def changed_lines(%__MODULE__{lines: nil}, _revision), do: []

  def changed_lines(%__MODULE__{lines: %LineSpans{} = store}, revision),
    do: LineSpans.changed_since(store, revision)

  @doc "Returns true when the line store holds any record. It reads no line."
  @spec has_records?(t()) :: boolean()
  def has_records?(%__MODULE__{lines: nil}), do: false
  def has_records?(%__MODULE__{lines: %LineSpans{} = store}), do: LineSpans.any_records?(store)

  @doc "Returns the records of line `line`, in start order, or `[]` with no store."
  @spec records(t(), non_neg_integer()) :: [Record.t()]
  def records(%__MODULE__{lines: nil}, _line), do: []
  def records(%__MODULE__{lines: %LineSpans{} = store}, line), do: LineSpans.records(store, line)

  @doc "Returns the line store, or `nil` before the first result."
  @spec line_store(t()) :: LineSpans.t() | nil
  def line_store(%__MODULE__{lines: lines}), do: lines

  @doc """
  Returns a term that changes whenever the syntax a render cache was built from changes: the capture names, the parse it is correlated with, the store's identity, and every accepted result.

  A buffer change that only moves the store's lines leaves it alone, and so does completing a parse.
  """
  @spec fingerprint_term(t()) :: term()
  def fingerprint_term(%__MODULE__{} = syntax),
    do:
      {syntax.capture_names, syntax.generation, syntax.version, syntax.parsed_sequence,
       syntax.identity, syntax.result}
end
