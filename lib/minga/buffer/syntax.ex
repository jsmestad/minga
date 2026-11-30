defmodule Minga.Buffer.Syntax do
  @moduledoc """
  A buffer's accepted syntax: the parser's capture names, its per-line highlight records in a `Minga.Language.Highlight.LineSpans` store, and the parse they came from.

  It is plain data with pure transitions. Two processes hold one: the buffer process owns the accepted syntax, and the Editor keeps a presentation copy of each buffer's syntax. It knows nothing about themes, faces or semantic tokens; the editor's highlight presentation adds those for painting.

  ## The buffer's syntax

  The buffer decides which parse result is current. `for_registration/1` starts the syntax of a new parser registration. `accept_names/3`, `accept_result/4` and `accept_completion/2` take what the parser sends, ordered first by registration `generation`, then by the buffer change sequence the parse read and its `version`: a foreign generation, an older sequence or an older version is stale, and the same or a newer one replaces. The store keeps the records at the sequence they were parsed from (`sequence`). The buffer never moves them through its edits; whoever paints carries them forward.

  ## The Editor's copy

  The copy follows each buffer change with `apply_buffer_change/3`, so its lines stay on their characters between results. `adopt/3` takes a publication of the buffer's syntax together with the buffer's edits since the publication's sequence: it carries the published records through those edits to the copy's sequence and compares them with the copy line by line, so only lines whose records changed are stamped. A snippet or a review side, which has no buffer behind it, takes its one result with `put_snippet_lines/2`. Every adopted result advances `result`, and a store that no longer has a line for each line of the text takes a new `identity`, so a renderer can tell which lines to repaint.

  ## Injection ranges, conceals and fold ranges

  A parse also reports which embedded language is where (injection ranges), which characters tree-sitter conceals, and which line ranges fold (`folds`). `accept_injections/3`, `accept_conceals/2` and `accept_folds/3` take them only from the parse whose records the store holds, so they describe the text at the store's sequence; the parser always sends a parse's line spans first. Each keeps the parse it came from (`injected`, `concealed`, `folded`), so when a later parse's records replace the store before its own outputs arrive, they still say which text they describe. A completed parse that holds the records and sent none of one kind has none, so its completion withdraws the old ones. A registration, an unregistration, a cleared syntax and a parser restart withdraw them too.

  Injection ranges stay with the buffer and are never published: `for_publication/1` strips them from what the buffer publishes, and `injected_language_at/4` maps a position of the current text back through the buffer's edits to the text they describe. The buffer applies the conceals to its own decorations; this syntax remembers only the parse they came from. Fold ranges are published: the Editor's copy follows them through each buffer change, and every window showing the buffer reads them from the copy. A window's closed folds are compared with these ranges, so the copy keeps its ranges at the last buffer change it heard (`folds_sequence`), the change the windows' folds have followed too, even when its line store took a publication carried ahead of it. Ranges published for a change it has not heard yet wait in `pending_folds` until it hears that change.

  ## Parser correlation

  The parse a result belongs to is held as plain data: the parser registration `generation`, the parse `version`, and the buffer change sequence the parse read (`parsed_sequence`). `completed` holds the same three values for the newest parse the parser said it finished. The syntax is settled when the newest parse is also the completed one (`parse_settled?/1`).
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.EditDelta
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Language.Highlight.InjectionRange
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
            source: nil,
            injections: [],
            injected: nil,
            concealed: nil,
            folds: [],
            folded: nil,
            folds_sequence: nil,
            pending_folds: nil,
            folds_guessed: false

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
          source: {reference() | nil, non_neg_integer()} | nil,
          injections: [InjectionRange.t()],
          injected: parse() | nil,
          concealed: parse() | nil,
          folds: [FoldRange.t()],
          folded: parse() | nil,
          folds_sequence: ChangeLog.sequence() | nil,
          pending_folds: {[FoldRange.t()], parse(), ChangeLog.sequence()} | nil,
          folds_guessed: boolean()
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

  @doc """
  Records that the parser finished `parse`, every result of it delivered, or returns `:stale`.

  When the store holds the records of `parse`, every output of it has arrived: injection ranges, conceals and fold ranges that came from an earlier parse are withdrawn, because the parser sends none for a parse that has none. A parse that sent no fold ranges has none of its own (`folds_settled?/1` holds), which differs from withdrawn ranges.
  """
  @spec accept_completion(t(), parse()) :: {:accepted, t()} | :stale
  def accept_completion(%__MODULE__{} = syntax, parse) do
    if current_parse?(syntax, parse),
      do: {:accepted, settle_outputs(%{correlate(syntax, parse) | completed: parse}, parse)},
      else: :stale
  end

  # The outputs of a completed parse that holds the records are exactly what it sent.
  @spec settle_outputs(t(), parse()) :: t()
  defp settle_outputs(
         %__MODULE__{lines: %LineSpans{}, sequence: sequence} = syntax,
         {_, _, sequence} = parse
       ) do
    syntax = if syntax.injected == parse, do: syntax, else: without_injections(syntax)
    syntax = if syntax.concealed == parse, do: syntax, else: without_conceals(syntax)
    if syntax.folded == parse, do: syntax, else: %{syntax | folds: [], folded: parse}
  end

  defp settle_outputs(%__MODULE__{} = syntax, _parse), do: syntax

  @doc """
  Takes the injection ranges of `parse`, or returns `:stale` unless the store holds the records of `parse` and the parse has not completed.

  The ranges describe the text at the store's sequence and keep that sequence when a later parse's records replace them; the next parse's own ranges, or its completion, replace them in turn.
  """
  @spec accept_injections(t(), parse(), [InjectionRange.t()]) :: {:accepted, t()} | :stale
  def accept_injections(%__MODULE__{} = syntax, parse, ranges) when is_list(ranges),
    do: accept_output(syntax, parse, &%{&1 | injections: ranges, injected: parse})

  @doc """
  Records that the buffer shows the conceals of `parse`, or returns `:stale` unless the store holds the records of `parse` and the parse has not completed.

  The conceals themselves are decorations the buffer places; this syntax keeps only the parse they came from, so the parse's completion knows whether it sent any.
  """
  @spec accept_conceals(t(), parse()) :: {:accepted, t()} | :stale
  def accept_conceals(%__MODULE__{} = syntax, parse),
    do: accept_output(syntax, parse, &%{&1 | concealed: parse})

  @doc """
  Takes the fold ranges of `parse`, or returns `:stale` unless the store holds the records of `parse` and the parse has not completed.

  The ranges are line numbers in the text at the store's sequence, and keep the parse they came from (`folded`) when a later parse's records replace the store, until that parse's own ranges, or its completion, replace them in turn.
  """
  @spec accept_folds(t(), parse(), [FoldRange.t()]) :: {:accepted, t()} | :stale
  def accept_folds(%__MODULE__{} = syntax, parse, ranges) when is_list(ranges),
    do: accept_output(syntax, parse, &%{&1 | folds: ranges, folded: parse})

  # An output of a parse other than its records is taken only from the parse whose records the store holds.
  @spec accept_output(t(), parse(), (t() -> t())) :: {:accepted, t()} | :stale
  defp accept_output(syntax, parse, put) do
    if holds_records?(syntax, parse), do: {:accepted, put.(syntax)}, else: :stale
  end

  # The newest parse this syntax heard from, whose records the store holds at the sequence it read, and which has not
  # completed: every output of a parse arrives before its completion, and a cleared syntax counts as completed.
  @spec holds_records?(t(), parse()) :: boolean()
  defp holds_records?(
         %__MODULE__{lines: %LineSpans{}, sequence: sequence, completed: completed} = syntax,
         {_, _, sequence} = parse
       ),
       do: parse(syntax) == parse and completed != parse

  defp holds_records?(%__MODULE__{}, _parse), do: false

  @spec without_injections(t()) :: t()
  defp without_injections(syntax), do: %{syntax | injections: [], injected: nil}

  @spec without_conceals(t()) :: t()
  defp without_conceals(syntax), do: %{syntax | concealed: nil}

  @spec without_folds(t()) :: t()
  defp without_folds(syntax), do: %{syntax | folds: [], folded: nil}

  @doc """
  Returns whether the fold ranges are a parse's own, possibly none, rather than withdrawn or not known yet.

  A new registration, an unregistration, a cleared syntax and a parser restart withdraw the ranges, and a copy that adopted such a publication has none until the next completed parse says which ranges exist. A caller can tell "this parse has no fold here" from "no parse has spoken yet".

  A copy that had no buffer change to go by (the buffer's first copy, or one after eviction or an Editor restart) guesses that it heard the change the buffer had when it published (`folds_guessed`). Its ranges are not settled until it hears that change, because a window's closed folds may not have followed it yet.
  """
  @spec folds_settled?(t()) :: boolean()
  def folds_settled?(%__MODULE__{folded: nil}), do: false
  def folds_settled?(%__MODULE__{folds_guessed: true}), do: false
  def folds_settled?(%__MODULE__{}), do: true

  @doc "Returns the fold ranges, line numbers in the text this syntax describes, or `[]`."
  @spec folds(t()) :: [FoldRange.t()]
  def folds(%__MODULE__{folds: folds}), do: folds

  @doc "Returns whether the buffer shows the tree-sitter conceals of a parse."
  @spec concealed?(t()) :: boolean()
  def concealed?(%__MODULE__{concealed: nil}), do: false
  def concealed?(%__MODULE__{}), do: true

  @doc """
  Returns the innermost embedded language at byte `offset` of the text at buffer change `sequence`, or `nil` when the offset lies in no injected region.

  The offset is mapped back through the edits `edits` returns, from the sequence the ranges describe to `sequence`. An offset inside inserted text maps to where the insertion started. When the edits are unavailable the language is unknown, and so `nil`.
  """
  @spec injected_language_at(t(), non_neg_integer(), ChangeLog.sequence(), edits()) ::
          String.t() | nil
  def injected_language_at(%__MODULE__{injected: nil}, _offset, _sequence, _edits), do: nil

  def injected_language_at(
        %__MODULE__{injections: ranges, injected: {_, _, from}},
        offset,
        sequence,
        edits
      )
      when sequence >= from do
    case edits.(from, sequence) do
      {:ok, deltas} ->
        InjectionRange.language_at(ranges, EditDelta.byte_before_edits(deltas, offset))

      :unavailable ->
        nil
    end
  end

  def injected_language_at(%__MODULE__{}, _offset, _sequence, _edits), do: nil

  @doc "Returns the syntax to publish: everything but the injection ranges, which stay with the buffer. The fold ranges are published."
  @spec for_publication(t()) :: t()
  def for_publication(%__MODULE__{} = syntax), do: %{syntax | injections: []}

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

  A restarted parser counts versions from 1 again, so the completed parse is forgotten too: a new parse that reuses its version is not settled until it completes. The injection ranges, conceals and fold ranges of the old parser are withdrawn, because a new parse could reuse their parse's correlation. Syntax with no correlation is returned as it is.
  """
  @spec reset_parser_version(t()) :: t()
  def reset_parser_version(%__MODULE__{generation: generation} = syntax)
      when is_reference(generation),
      do: %{without_outputs(syntax) | version: 0, completed: nil}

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

  The fold ranges follow every change the copy hears (`Minga.Editing.Fold.Range.apply_edits/2`), also one the store skips, since the windows' closed folds follow it too; `folds_sequence` records the last. A change with no delta leaves them where they were until the next result, so a closed fold that still matches is kept. Ranges waiting for this change (`pending_folds`) take over when it arrives.
  """
  @spec apply_buffer_change(t(), EditDelta.t() | nil, ChangeLog.sequence()) :: t()
  def apply_buffer_change(%__MODULE__{} = syntax, delta, sequence),
    do: syntax |> follow_store(delta, sequence) |> follow_fold_ranges(delta, sequence)

  @spec follow_store(t(), EditDelta.t() | nil, ChangeLog.sequence()) :: t()
  defp follow_store(%__MODULE__{sequence: seen} = syntax, _delta, sequence)
       when sequence <= seen,
       do: syntax

  defp follow_store(%__MODULE__{lines: nil} = syntax, _delta, sequence),
    do: %{syntax | sequence: sequence}

  defp follow_store(%__MODULE__{lines: %LineSpans{} = store} = syntax, nil, sequence),
    do: %{
      syntax
      | lines: LineSpans.reset(store, {}),
        identity: make_ref(),
        sequence: sequence,
        source: nil
    }

  defp follow_store(%__MODULE__{lines: %LineSpans{} = store} = syntax, delta, sequence),
    do: %{syntax | lines: splice_through(store, delta), sequence: sequence}

  # The fold ranges follow every change the copy hears, whether or not the store already reflects it, because the
  # windows' closed folds follow the same changes. Ranges waiting for this change describe its text, so they replace
  # the followed ones; ranges waiting for a change the copy passed are dropped.
  @spec follow_fold_ranges(t(), EditDelta.t() | nil, ChangeLog.sequence()) :: t()
  # Hearing the change a guess named confirms it: the windows' folds have followed it now.
  defp follow_fold_ranges(
         %__MODULE__{folds_sequence: heard, folds_guessed: true} = syntax,
         _delta,
         heard
       ),
       do: %{syntax | folds_guessed: false}

  defp follow_fold_ranges(%__MODULE__{folds_sequence: heard} = syntax, _delta, sequence)
       when is_integer(heard) and sequence <= heard,
       do: syntax

  defp follow_fold_ranges(
         %__MODULE__{pending_folds: {folds, folded, sequence}} = syntax,
         _delta,
         sequence
       ),
       do: %{put_folds(syntax, folds, folded, sequence) | folds_guessed: false}

  defp follow_fold_ranges(%__MODULE__{} = syntax, delta, sequence) do
    folds = if delta, do: follow_folds(syntax.folds, delta), else: syntax.folds

    pending =
      case syntax.pending_folds do
        {_folds, _folded, waiting} when waiting < sequence -> nil
        pending -> pending
      end

    %{
      syntax
      | folds: folds,
        folds_sequence: sequence,
        pending_folds: pending,
        folds_guessed: false
    }
  end

  @spec put_folds(t(), [FoldRange.t()], parse() | nil, ChangeLog.sequence()) :: t()
  defp put_folds(syntax, folds, folded, sequence),
    do: %{syntax | folds: folds, folded: folded, folds_sequence: sequence, pending_folds: nil}

  @doc """
  Starts `syntax`, a new copy of a buffer's syntax, at the buffer change the copy it replaces last heard, so the fold ranges of its first parse are carried to the change the windows' folds have followed. With no previous copy the change is unknown, and the first publication's ranges are carried to the buffer's change then.
  """
  @spec continue_from(t(), t()) :: t()
  def continue_from(%__MODULE__{} = syntax, %__MODULE__{} = previous),
    do: %{syntax | folds_sequence: previous.folds_sequence, folds_guessed: previous.folds_guessed}

  # An edit that starts and ends on one line, which is nearly every keystroke, leaves every line where it was.
  @spec follow_folds([FoldRange.t()], EditDelta.t()) :: [FoldRange.t()]
  defp follow_folds([], _delta), do: []

  defp follow_folds(folds, %EditDelta{
         start_position: {line, _},
         old_end_position: {line, _},
         new_end_position: {line, _}
       }),
       do: folds

  defp follow_folds(folds, delta), do: FoldRange.apply_edits(folds, delta)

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

  A copy with no store yet takes the records carried to S, so the buffer changes up to S that it hears afterwards are skipped. A publication with no store (a new registration, a freed syntax) is adopted whatever the deltas, and so is one whose store has no records (a cleared syntax) when the copy has records, whether or not it aligns: every line is repainted under a new identity, because no line can keep records the buffer withdrew. A publication of the same records the copy already took (new capture names, a completed parse) updates the names, the parse correlation and the fold ranges.

  The fold ranges are carried the same way as the records, to the last buffer change the copy heard (`folds_sequence`), which may be behind the store of a copy that took a publication carried ahead of it; ranges for a change it has not heard yet wait for it. When the publication's ranges came from an earlier parse than its records, because the parse that replaced the records has not sent its own yet, the copy keeps the ranges it has followed. A publication without ranges (none sent by its completed parse, or withdrawn) empties them. A publication the copy cannot align leaves them as they are.
  """
  @spec adopt(t(), t(), deltas()) :: adoption()
  def adopt(%__MODULE__{} = copy, %__MODULE__{lines: nil} = publication, _deltas),
    do:
      {:adopted,
       %{
         publication
         | sequence: copy.sequence,
           result: copy.result + 1,
           source: nil,
           folds: [],
           folded: nil,
           folds_sequence: copy.folds_sequence,
           pending_folds: nil,
           folds_guessed: copy.folds_guessed
       }}

  def adopt(
        %__MODULE__{source: source} = copy,
        %__MODULE__{lines: published} = publication,
        deltas
      ) do
    cond do
      source == source(publication) ->
        {:adopted, copy |> adopt_correlation(publication) |> adopt_folds(publication, deltas)}

      withdraws?(copy, published) ->
        {:adopted, copy |> adopt_withdrawn(publication) |> adopt_folds(publication, deltas)}

      true ->
        adopt_records(copy, publication, deltas)
    end
  end

  # A store without records withdraws every record the copy has, wherever it would align: no line keeps any, so
  # every line is repainted under a new identity, which also repaints lines another layer painted over.
  @spec withdraws?(t(), LineSpans.t()) :: boolean()
  defp withdraws?(copy, published),
    do: has_records?(copy) and not LineSpans.any_records?(published)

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
        |> adopt_folds(publication, deltas)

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

      adopted =
        copy
        |> adopt_correlation(publication)
        |> put_lines(replaced, seen)
        |> adopt_folds(publication, deltas)

      {:adopted, adopted}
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

  # The publication's fold ranges carried through its first deltas to `adopted`'s sequence, which the copy has already
  # taken. Ranges from an earlier parse than the publication's records wait for their own parse's ranges, and ranges
  # that cannot be carried leave the copy's own.
  @spec adopt_folds(t(), t(), deltas()) :: t()
  defp adopt_folds(adopted, publication, deltas),
    do: adopted |> assume_heard(publication, deltas) |> take_folds(publication, deltas)

  # A copy that has heard no change yet guesses it heard the buffer's change when it published. The windows' folds
  # have followed at most that change, so the guess carries the ranges no further than they could have gone, and the
  # ranges are not settled until the copy hears that change (`folds_settled?/1`).
  @spec assume_heard(t(), t(), deltas()) :: t()
  defp assume_heard(%__MODULE__{folds_sequence: nil} = adopted, publication, deltas)
       when is_list(deltas),
       do: %{
         adopted
         | folds_sequence: publication.sequence + length(deltas),
           folds_guessed: true
       }

  defp assume_heard(adopted, _publication, _deltas), do: adopted

  @spec take_folds(t(), t(), deltas()) :: t()
  defp take_folds(adopted, %__MODULE__{folded: nil}, _deltas),
    do: %{adopted | folds: [], folded: nil, pending_folds: nil}

  defp take_folds(adopted, %__MODULE__{folded: {_, _, at}, sequence: published}, _deltas)
       when at != published,
       do: adopted

  # The copy has not heard the change the ranges describe yet; they wait for it.
  defp take_folds(%__MODULE__{folds_sequence: heard} = adopted, publication, _deltas)
       when is_integer(heard) and heard < publication.sequence,
       do: %{
         adopted
         | pending_folds: {publication.folds, publication.folded, publication.sequence}
       }

  defp take_folds(%__MODULE__{folds_sequence: heard} = adopted, publication, deltas)
       when is_integer(heard) and is_list(deltas) do
    followed = heard - publication.sequence
    {carried, _rest} = Enum.split(deltas, followed)

    if length(carried) == followed,
      do:
        put_folds(
          adopted,
          Enum.reduce(carried, publication.folds, &follow_folds(&2, &1)),
          publication.folded,
          heard
        ),
      else: adopted
  end

  defp take_folds(adopted, _publication, _deltas), do: adopted

  @spec source(t()) :: {reference() | nil, non_neg_integer()}
  defp source(%__MODULE__{identity: identity, result: result}), do: {identity, result}

  @doc """
  Withdraws every syntax highlight of the parser registration `generation`, whatever text the store describes.

  Every line's records go, and so do the injection ranges, conceals and fold ranges; the result counter advances, the store takes a new identity so every line is repainted, and the store keeps its sequence so the next real result is accepted or dropped by the usual rules. The newest parse counts as completed, since nothing more is coming for it. Syntax correlated with another generation, or with none, is left alone (`:foreign`).
  """
  @spec clear_syntax(t(), reference()) :: {:ok, t()} | :foreign
  def clear_syntax(%__MODULE__{generation: generation} = syntax, generation)
      when is_reference(generation) do
    cleared = syntax |> clear_line_store() |> without_outputs()
    {:ok, %{cleared | completed: {generation, syntax.version, syntax.parsed_sequence}}}
  end

  def clear_syntax(%__MODULE__{}, _generation), do: :foreign

  @spec without_outputs(t()) :: t()
  defp without_outputs(syntax),
    do: syntax |> without_injections() |> without_conceals() |> without_folds()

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
