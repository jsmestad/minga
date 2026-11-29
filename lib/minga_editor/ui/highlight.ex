defmodule MingaEditor.UI.Highlight do
  @moduledoc """
  Stores and queries tree-sitter highlight state for a buffer.

  Holds the parser's capture names, its per-line highlight records in a `Minga.Language.Highlight.LineSpans` store, the theme and the face registry. Every query is addressed by line: `styles_for_line/5` and `styles_for_visible_lines/4` split lines into styled segments for rendering, `comment_ranges_for_line/4` finds the comment captures on a line, `scope_at/4` classifies a position as code, string or comment, and `captures_starting_on_line/4` lists the spans that start on a line. Each reads a line's own records, so its cost follows the line, not the lines before it.

  ## The line store

  `put_line_spans/3` keeps the records of one parse result. The store matches one buffer change sequence: `apply_buffer_change/3` carries it through each edit, and a result is compared line by line only when it was parsed from that sequence. `cursor/1` and `lines_changed_since/2` tell a renderer which lines may paint differently since it last looked. A snippet or a review side, which has no buffer behind it, takes its one result with `put_snippet_lines/2`.

  Until semantic tokens move into a store of their own (#4475, slice 4), `compose_semantic_layer/2` keeps the semantic spans by absolute byte offset with a small index of their long spans, and the line painters add the ones that overlap the line. Any change to them makes every line a candidate.

  ## Finding the semantic spans on a line

  The semantic spans are sorted by start byte, but their end bytes are not ordered. The index records the semantic spans wider than 128 bytes with a running maximum of their end bytes. A lookup of the byte range `[a, b)` reads two places. Short spans that reach `a` start after `a - 128`, so a binary search by start finds them. Long spans that reach `a` start at or after the first long span whose running maximum end passes `a`. The lookup walks forward from both points and merges the two in tuple order, so its work follows the spans near the range, not the spans before it.
  """

  alias Minga.Core.Face
  alias Minga.Buffer.EditDelta
  alias Minga.Language.Highlight.LineSpans
  alias Minga.Language.Highlight.LineSpans.Record
  alias Minga.Language.Highlight.Span
  alias Minga.Parser.EventCorrelation
  alias MingaEditor.UI.Face.Registry, as: FaceRegistry
  alias MingaEditor.UI.Theme

  @long_span_bytes 128

  @enforce_keys [:capture_names, :theme, :face_registry]
  defstruct [
    :capture_names,
    :theme,
    :face_registry,
    :parser_correlation,
    :completed_parse,
    syntax: nil,
    syntax_sequence: 0,
    syntax_identity: nil,
    syntax_result: 0,
    semantic: nil
  ]

  @typep span_tuple :: tuple()
  # The tuple positions of the spans wider than @long_span_bytes, in tuple order, and the running maximum of their
  # end bytes.
  @typep span_index :: {long_positions :: tuple(), long_max_ends :: tuple()}
  # The semantic spans of a composed highlight, apart from the parser's, with the parser's own capture names.
  @typep semantic_layer ::
           {identity :: non_neg_integer(), parser_names :: tuple(), spans :: span_tuple(),
            span_index()}
  @typedoc "Highlight state for a buffer."
  @type t :: %__MODULE__{
          capture_names: tuple(),
          theme: Theme.syntax(),
          face_registry: FaceRegistry.t(),
          parser_correlation: EventCorrelation.t() | nil,
          completed_parse: EventCorrelation.t() | nil,
          syntax: LineSpans.t() | nil,
          syntax_sequence: Minga.Buffer.ChangeLog.sequence(),
          syntax_identity: reference() | nil,
          syntax_result: non_neg_integer(),
          semantic: semantic_layer() | nil
        }

  @typedoc """
  What a renderer last painted from: the line store's identity and revision, the semantic spans' identity, and whether there was any span at all (`has_line_spans?/1`, which decides which TODO markers every line paints). Opaque; compare it only through `lines_changed_since/2`.
  """
  @opaque cursor ::
            {reference() | nil, LineSpans.revision(), semantic :: non_neg_integer() | nil,
             any_spans :: boolean()}

  @typedoc "Style resolver: a function that maps capture names to Face structs."
  @type style_resolver :: (String.t() -> Face.t())

  @typedoc "A styled text segment for rendering."
  @type styled_segment :: {text :: String.t(), style :: Face.t()}

  @typedoc "Source scope at a position, derived from highlight captures."
  @type scope :: :code | :string | :comment

  @typedoc "Reads the text of a buffer line without its newline, or returns `nil` past the last line."
  @type line_text :: (non_neg_integer() -> String.t() | nil)

  @typedoc "A span that starts on a line: its start column and byte width, and its capture name."
  @type line_capture :: {start_col :: non_neg_integer(), width :: non_neg_integer(), String.t()}

  @doc "Creates an empty highlight state with the default theme."
  @spec new() :: t()
  def new do
    theme = Theme.get!(Theme.default())
    from_theme(theme)
  end

  @doc """
  Creates an empty highlight state with a syntax theme map.

  Builds a `Face.Registry` from the syntax map so face inheritance
  is always available.
  """
  @spec new(Theme.syntax()) :: t()
  def new(syntax) when is_map(syntax) do
    registry = FaceRegistry.from_syntax(syntax)

    %__MODULE__{
      capture_names: {},
      theme: syntax,
      face_registry: registry,
      parser_correlation: nil,
      completed_parse: nil
    }
  end

  @doc "Creates an empty highlight state using the syntax map from a `MingaEditor.UI.Theme.t()` struct."
  @spec from_theme(MingaEditor.UI.Theme.t()) :: t()
  def from_theme(%MingaEditor.UI.Theme{} = theme) do
    registry = FaceRegistry.from_theme(theme)

    %__MODULE__{
      capture_names: {},
      theme: theme.syntax,
      face_registry: registry,
      parser_correlation: nil,
      completed_parse: nil
    }
  end

  @doc "Stores the manager-owned correlation for parser events targeting this presentation."
  @spec correlate(t(), EventCorrelation.t()) :: t()
  def correlate(%__MODULE__{} = highlight, %EventCorrelation{} = correlation) do
    %{highlight | parser_correlation: correlation}
  end

  @doc """
  Records that the parser finished the parse `correlation` names: every result of that parse has been applied.
  """
  @spec complete_parse(t(), EventCorrelation.t()) :: t()
  def complete_parse(%__MODULE__{} = highlight, %EventCorrelation{} = correlation) do
    %{highlight | parser_correlation: correlation, completed_parse: correlation}
  end

  @doc """
  Returns whether the newest parse this presentation has heard from is complete, so no fold ranges, conceals or
  symbols of it are still on their way.
  """
  @spec parse_settled?(t()) :: boolean()
  def parse_settled?(%__MODULE__{
        parser_correlation: %EventCorrelation{} = newest,
        completed_parse: newest
      }),
      do: true

  def parse_settled?(%__MODULE__{}), do: false

  @doc "Returns whether an event belongs to the current generation and is not stale."
  @spec accepts_correlation?(t(), EventCorrelation.t()) :: boolean()
  def accepts_correlation?(
        %__MODULE__{
          parser_correlation: %EventCorrelation{generation: generation, version: current}
        },
        %EventCorrelation{generation: generation, version: version}
      ),
      do: version >= current

  def accepts_correlation?(%__MODULE__{}, %EventCorrelation{}), do: false

  @doc "Advances the accepted parser correlation after applying an event."
  @spec accept_correlation(t(), EventCorrelation.t()) :: t()
  def accept_correlation(%__MODULE__{} = highlight, %EventCorrelation{} = correlation) do
    %{highlight | parser_correlation: correlation}
  end

  @doc """
  Resets only parser-version correlation while preserving its registration generation.

  A restarted parser counts versions from 1 again, so the completed parse is forgotten too: a new parse that reuses
  its version is not settled until it completes.
  """
  @spec reset_parser_version(t()) :: t()
  def reset_parser_version(
        %__MODULE__{parser_correlation: %EventCorrelation{} = correlation} = highlight
      ) do
    %{highlight | parser_correlation: %{correlation | version: 0}, completed_parse: nil}
  end

  def reset_parser_version(%__MODULE__{} = highlight), do: highlight

  @doc """
  Rebuilds the theme and face registry from a new `MingaEditor.UI.Theme.t()`.

  Preserves the line store and `capture_names` (which are
  theme-independent) while swapping the color mapping. Used when the editor
  theme changes so existing tree-sitter highlights re-render with the new
  palette instead of the stale one baked into the old `face_registry`.
  """
  @spec retheme(t(), MingaEditor.UI.Theme.t()) :: t()
  def retheme(%__MODULE__{} = hl, %MingaEditor.UI.Theme{} = theme) do
    %{hl | theme: theme.syntax, face_registry: FaceRegistry.from_theme(theme)}
  end

  @doc "Applies the effective face registry, including buffer-local overrides."
  @spec with_face_registry(t(), FaceRegistry.t()) :: t()
  def with_face_registry(%__MODULE__{} = hl, %FaceRegistry{} = registry) do
    %{hl | face_registry: registry}
  end

  @doc """
  Returns a render cache fingerprint without reading any line.

  Every accepted result changes it, including an identical one, and so does a change of the semantic spans. Names, palette, face overrides, and parser correlation keep their existing invalidation behavior. A buffer change that only moves the store's lines leaves it alone: `lines_changed_since/2` reports those lines.
  """
  @spec fingerprint(t()) :: non_neg_integer()
  def fingerprint(%__MODULE__{} = hl) do
    :erlang.phash2(
      {hl.capture_names, hl.theme, hl.face_registry, hl.parser_correlation, hl.syntax_identity,
       hl.syntax_result, semantic_identity(hl)}
    )
  end

  @doc """
  Returns a fingerprint of what turns capture ids into faces: the theme, the face registry and the parser's capture names.

  New spans change which text a face applies to, which rows can detect one by one. A new theme, registry or set of names changes what an unchanged line's records look like, and a row cannot detect that from its own text and records. The semantic layer's names are left out: they change whenever the tokens do, which makes every line a candidate (`lines_changed_since/2`) instead.
  """
  @spec palette_fingerprint(t()) :: non_neg_integer()
  def palette_fingerprint(%__MODULE__{theme: theme, face_registry: face_registry} = hl),
    do: :erlang.phash2({theme, face_registry, parser_names(hl)})

  @spec parser_names(t()) :: tuple()
  defp parser_names(%__MODULE__{semantic: {_identity, names, _spans, _index}}), do: names
  defp parser_names(%__MODULE__{capture_names: names}), do: names

  @doc "Stores capture names from a `highlight_names` event."
  @spec put_names(t(), [String.t()]) :: t()
  def put_names(%__MODULE__{} = hl, names) when is_list(names) do
    %{hl | capture_names: List.to_tuple(names)}
  end

  @doc """
  Stores the per-line records of the one highlight result of a text no buffer holds: a snippet in a hover or a chat message, or one side of a diff review.

  Every line is stamped. The store takes no buffer change sequence, so the text must not change under it; a new text takes a new highlight.
  """
  @spec put_snippet_lines(t(), LineSpans.lines()) :: t()
  def put_snippet_lines(%__MODULE__{} = hl, lines) when is_tuple(lines),
    do: %{
      hl
      | syntax: LineSpans.reset(LineSpans.new(0), lines),
        syntax_identity: make_ref(),
        syntax_result: hl.syntax_result + 1
    }

  @doc """
  Adds a buffer's semantic token spans to the highlight a renderer paints from, beside the parser's line store.

  The semantic names join the parser's (a name both use keeps the parser's id), and the spans are kept by absolute byte offset with their own index, which the line painters read. Takes `{version, names, spans}` or `{names, spans}`.
  """
  @spec compose_semantic_layer(t(), {non_neg_integer(), tuple(), tuple()} | {tuple(), tuple()}) ::
          t()
  def compose_semantic_layer(%__MODULE__{} = hl, {_version, names, spans}),
    do: compose_semantic_layer(hl, {names, spans})

  def compose_semantic_layer(%__MODULE__{} = hl, {names, spans})
      when is_tuple(names) and is_tuple(spans) do
    parser_names = parser_names(hl)

    {capture_names, semantic_to_merged_ids} =
      merge_capture_names(Tuple.to_list(parser_names), Tuple.to_list(names))

    semantic_spans =
      spans
      |> Tuple.to_list()
      |> Enum.map(fn %Span{capture_id: id} = span ->
        %{span | capture_id: elem(semantic_to_merged_ids, id)}
      end)
      |> Enum.sort_by(& &1.start_byte)

    semantic =
      {:erlang.phash2({names, spans}), parser_names, List.to_tuple(semantic_spans),
       index_spans(semantic_spans)}

    %{hl | capture_names: capture_names, semantic: semantic}
  end

  @doc """
  Carries the line store through one buffer change, numbered `sequence`.

  A change the store already reflects, because a result parsed from it or from later text arrived first, is skipped. A change with no delta (a replaced document, a batch, an undo too large to describe) cannot say which line moved where, so it drops every line's records and lines paint without syntax until the next result arrives.
  """
  @spec apply_buffer_change(t(), EditDelta.t() | nil, Minga.Buffer.ChangeLog.sequence()) :: t()
  def apply_buffer_change(%__MODULE__{syntax_sequence: seen} = hl, _delta, sequence)
      when sequence <= seen,
      do: hl

  def apply_buffer_change(%__MODULE__{syntax: nil} = hl, _delta, sequence),
    do: %{hl | syntax_sequence: sequence}

  def apply_buffer_change(%__MODULE__{syntax: %LineSpans{} = store} = hl, nil, sequence),
    do: %{hl | syntax: LineSpans.reset(store, {}), syntax_sequence: sequence}

  def apply_buffer_change(%__MODULE__{syntax: %LineSpans{} = store} = hl, delta, sequence),
    do: %{hl | syntax: splice_through(store, delta), syntax_sequence: sequence}

  @doc """
  Returns the highlight a frame of the text at buffer change `sequence` paints from, without changing this one.

  The buffer events that move the line store can reach the Editor after a frame of the edited text is built. Painting that frame from the store as it is would give the lines below an inserted or deleted line another line's records. `edits` returns the edits between two sequences, `(from, to]` in edit order, or `:unavailable`. When the store is behind `sequence`, the result's store is the one `apply_buffer_change/3` will produce from those edits. When they are unavailable, or the store is ahead, the result has no records at all and paints lines without syntax.

  The result keeps this highlight's `syntax_sequence`, so `syntax_matches?/2` still says the stored highlight has not followed the edits: it is for painting only, and its cursor is never one a renderer should keep.
  """
  @spec following(
          t(),
          Minga.Buffer.ChangeLog.sequence(),
          (Minga.Buffer.ChangeLog.sequence(), Minga.Buffer.ChangeLog.sequence() ->
             {:ok, [EditDelta.t()]} | :unavailable)
        ) :: t()
  def following(%__MODULE__{syntax: nil} = hl, _sequence, _edits), do: hl
  def following(%__MODULE__{syntax_sequence: sequence} = hl, sequence, _edits), do: hl

  def following(
        %__MODULE__{syntax: %LineSpans{} = store, syntax_sequence: from} = hl,
        sequence,
        edits
      )
      when sequence > from do
    case edits.(from, sequence) do
      {:ok, deltas} -> %{hl | syntax: Enum.reduce(deltas, store, &splice_through(&2, &1))}
      :unavailable -> without_records(hl)
    end
  end

  def following(%__MODULE__{} = hl, _sequence, _edits), do: without_records(hl)

  # The edit's own splices, one delta at a time, as the buffer events carry them.
  @spec splice_through(LineSpans.t(), EditDelta.t()) :: LineSpans.t()
  defp splice_through(store, delta), do: LineSpans.edit(store, delta)

  # No records and no store identity, so nothing is painted from another line and no cursor matches a real store.
  @spec without_records(t()) :: t()
  defp without_records(hl), do: %{hl | syntax: LineSpans.new(0), syntax_identity: nil}

  @doc """
  Stores the per-line records of one parse result, sliced by `Minga.Parser.Protocol`.

  The correlation's sequence says which text the parse read. A result for the text the store matches is compared line by line. A result for later text than the store has seen is taken whole, every line stamped, and the store adopts its sequence, so the buffer changes up to it that arrive afterwards are skipped. A result for earlier text is dropped. The first result always replaces an empty store, stamping every line.
  """
  @spec put_line_spans(t(), EventCorrelation.t(), LineSpans.lines()) :: t()
  def put_line_spans(%__MODULE__{syntax_sequence: seen} = hl, %EventCorrelation{sequence: seq}, _)
      when seq < seen,
      do: hl

  def put_line_spans(%__MODULE__{syntax: nil} = hl, %EventCorrelation{sequence: seq}, lines)
      when is_tuple(lines),
      do:
        put_syntax(
          %{hl | syntax_identity: make_ref()},
          LineSpans.reset(LineSpans.new(0), lines),
          seq
        )

  def put_line_spans(
        %__MODULE__{syntax: %LineSpans{} = store, syntax_sequence: seq} = hl,
        %EventCorrelation{sequence: seq},
        lines
      )
      when is_tuple(lines),
      do: put_syntax(hl, LineSpans.replace(store, lines), seq)

  def put_line_spans(
        %__MODULE__{syntax: %LineSpans{} = store} = hl,
        %EventCorrelation{sequence: seq},
        lines
      )
      when is_tuple(lines),
      do: put_syntax(hl, LineSpans.reset(store, lines), seq)

  @doc """
  Withdraws every syntax highlight of the parser registration `generation`, whatever text the store describes.

  The parser manager sends this for a buffer it holds out of parsing because the parser died on it. Unlike a parse result it carries no text to compare with the store, so neither the change sequence nor the parser version can make it stale: every line's records go, the result counter advances so render caches see a new result, every line is repainted (the highlight loses its last span), and the store keeps its sequence so the next real result is accepted or dropped by the usual rules. The parse counts as settled, since nothing more is coming for it. A highlight correlated with another generation, such as a buffer registered again with another language, is left alone (`:foreign`).
  """
  @spec clear_syntax(t(), EventCorrelation.generation()) :: {:ok, t()} | :foreign
  def clear_syntax(
        %__MODULE__{parser_correlation: %EventCorrelation{generation: generation} = correlation} =
          hl,
        generation
      ) do
    {:ok, %{clear_line_store(hl) | completed_parse: correlation}}
  end

  def clear_syntax(%__MODULE__{}, _generation), do: :foreign

  @spec clear_line_store(t()) :: t()
  defp clear_line_store(%__MODULE__{syntax: nil} = hl),
    do: %{hl | syntax_result: hl.syntax_result + 1}

  defp clear_line_store(%__MODULE__{syntax: %LineSpans{} = store} = hl),
    do: put_syntax(hl, LineSpans.reset(store, {}), hl.syntax_sequence)

  @spec put_syntax(t(), LineSpans.t(), Minga.Buffer.ChangeLog.sequence()) :: t()
  defp put_syntax(hl, store, sequence),
    do: %{hl | syntax: store, syntax_sequence: sequence, syntax_result: hl.syntax_result + 1}

  @doc "Returns whether the line store describes the text at buffer change `sequence`. With no store yet it does, because it paints nothing."
  @spec syntax_matches?(t(), Minga.Buffer.ChangeLog.sequence()) :: boolean()
  def syntax_matches?(%__MODULE__{syntax: nil}, _sequence), do: true
  def syntax_matches?(%__MODULE__{syntax_sequence: sequence}, sequence), do: true
  def syntax_matches?(%__MODULE__{}, _sequence), do: false

  @doc "Returns the point a renderer paints from now, for a later `lines_changed_since/2`."
  @spec cursor(t()) :: cursor()
  def cursor(%__MODULE__{syntax: nil} = hl),
    do: {nil, 0, semantic_identity(hl), has_line_spans?(hl)}

  def cursor(%__MODULE__{syntax: %LineSpans{} = store} = hl),
    do:
      {hl.syntax_identity, LineSpans.revision(store), semantic_identity(hl), has_line_spans?(hl)}

  @doc """
  Returns the lines that may paint differently than they did at `cursor`, ascending, or `:all`.

  A line is reported when a result or an edit stamped it since. Every line is reported for a `nil` cursor, a cursor from another store, when the semantic spans changed, or when the highlight gained its first span or lost its last one: with no span at all every TODO marker is painted, with any span only those in comments. The list can hold lines whose records did not change; it never misses one that did.
  """
  @spec lines_changed_since(t(), cursor() | nil) :: [non_neg_integer()] | :all
  def lines_changed_since(
        %__MODULE__{syntax_identity: identity} = hl,
        {identity, revision, semantic, any_spans?}
      ) do
    if semantic == semantic_identity(hl) and any_spans? == has_line_spans?(hl),
      do: stamped_lines(hl.syntax, revision),
      else: :all
  end

  def lines_changed_since(%__MODULE__{}, _foreign_or_nil), do: :all

  @spec stamped_lines(LineSpans.t() | nil, LineSpans.revision()) :: [non_neg_integer()]
  defp stamped_lines(nil, _revision), do: []
  defp stamped_lines(%LineSpans{} = store, revision), do: LineSpans.changed_since(store, revision)

  @spec semantic_identity(t()) :: non_neg_integer() | nil
  defp semantic_identity(%__MODULE__{semantic: {identity, _names, _spans, _index}}), do: identity
  defp semantic_identity(%__MODULE__{semantic: nil}), do: nil

  # One pass over the start-sorted spans that records the position of every long span and the running maximum of
  # their end bytes.
  @spec index_spans([Span.t()]) :: span_index()
  defp index_spans(spans), do: index_long_spans(spans, 0, 0, [], [])

  @spec index_long_spans(
          [Span.t()],
          non_neg_integer(),
          non_neg_integer(),
          [non_neg_integer()],
          [non_neg_integer()]
        ) :: span_index()
  defp index_long_spans([], _position, _max_end, positions, max_ends),
    do:
      {positions |> :lists.reverse() |> List.to_tuple(),
       max_ends |> :lists.reverse() |> List.to_tuple()}

  defp index_long_spans(
         [%{start_byte: start_byte, end_byte: end_byte} | rest],
         position,
         max_end,
         positions,
         max_ends
       )
       when end_byte - start_byte > @long_span_bytes do
    max_end = max(max_end, end_byte)
    index_long_spans(rest, position + 1, max_end, [position | positions], [max_end | max_ends])
  end

  defp index_long_spans([_short | rest], position, max_end, positions, max_ends),
    do: index_long_spans(rest, position + 1, max_end, positions, max_ends)

  @spec merge_capture_names([String.t()], [String.t()]) :: {tuple(), tuple()}
  defp merge_capture_names(parser_names, semantic_names) do
    name_to_id = parser_names |> Enum.with_index() |> Map.new()

    {semantic_to_merged_ids, {names, _ids, _next_id}} =
      Enum.map_reduce(
        semantic_names,
        {Enum.reverse(parser_names), name_to_id, length(parser_names)},
        fn name, {names, ids, next_id} = acc ->
          case Map.fetch(ids, name) do
            {:ok, id} -> {id, acc}
            :error -> {next_id, {[name | names], Map.put(ids, name, next_id), next_id + 1}}
          end
        end
      )

    {names |> Enum.reverse() |> List.to_tuple(), List.to_tuple(semantic_to_merged_ids)}
  end

  @doc """
  Computes the byte offset for a given line index within a list of lines.

  Each line is separated by a newline (1 byte), so the offset is the
  cumulative `byte_size` of all preceding lines plus their newlines.
  """
  @spec byte_offset_for_line([String.t()], non_neg_integer()) :: non_neg_integer()
  def byte_offset_for_line(lines, line_index)
      when is_list(lines) and is_integer(line_index) and line_index >= 0 do
    lines
    |> Enum.take(line_index)
    |> Enum.reduce(0, fn line, acc -> acc + byte_size(line) + 1 end)
  end

  @doc """
  Returns the tree-sitter scope at byte column `col` of buffer line `line`, from the line store.

  Among the non-internal records that cover the column, a higher layer wins, then a narrower span, then a higher pattern index, then the record that comes first on the line, which is the span that starts first. A `string` capture is `:string` and a `comment.documentation` capture `:comment`. A `comment` capture is `:comment` when the span's text, from its start and with leading whitespace trimmed, begins with a comment delimiter; when the span started on an earlier line, its start is found by walking up the lines it continues from. With `line_text` `nil` every comment capture is `:comment`. `col` is at most the line's byte length, where the newline is. No store or no covering record degrades to `:code`, so editing features keep their existing behavior when no parser data is available.

  Only the parser's records are read, never semantic spans: the Editor's highlights, which every caller holds, have none.

  The store can be one edit behind the text. A line inserted inside a span carries a continuation record for it (`Minga.Language.Highlight.LineSpans.splice/2`), so the walk crosses inserted lines. A splice that deleted lines can leave two lines whose continuing records differ in number: the walk then follows only a record whose span no other record above could be. When it cannot follow the span to its start, the chain is broken and the capture's own name decides, without the start-text check: a `comment` capture is `:comment`. That is the safe answer for the editing features that ask, which then treat the position as text, not code. Text slices are clamped to the lines `line_text` returns.
  """
  @spec scope_at(t(), {non_neg_integer(), non_neg_integer()}, line_text() | nil) :: scope()
  def scope_at(%__MODULE__{syntax: %LineSpans{} = store} = hl, {line, col}, line_text)
      when is_integer(line) and line >= 0 and is_integer(col) and col >= 0 do
    store
    |> LineSpans.records(line)
    |> Enum.with_index()
    |> Enum.reduce(nil, &scope_winner(&1, hl, col, &2))
    |> classify_scope(hl, store, line, line_text)
  end

  def scope_at(%__MODULE__{}, {_line, _col}, _line_text), do: :code

  # A record with its position among the line's records. Two lines inserted inside the same spans hold identical
  # records for different spans, so the walk up follows positions, not record values.
  @typep placed :: {Record.t(), non_neg_integer()}

  # Only a record that covers the column can win, and a tie keeps the earlier record.
  @spec scope_winner(placed(), t(), non_neg_integer(), placed() | nil) :: placed() | nil
  defp scope_winner({record, _index} = placed, hl, col, winner) do
    if covers?(record, col) and not internal_capture?(hl, record.capture_id) and
         precedes?(record, winner),
       do: placed,
       else: winner
  end

  @spec covers?(Record.t(), non_neg_integer()) :: boolean()
  defp covers?(%Record{} = record, col),
    do:
      (record.continued_above or record.start_col <= col) and
        (record.end_col == :line_end or col < record.end_col)

  @spec precedes?(Record.t(), placed() | nil) :: boolean()
  defp precedes?(_record, nil), do: true
  defp precedes?(record, {winner, _index}), do: scope_rank(record) > scope_rank(winner)

  @spec scope_rank(Record.t()) :: {non_neg_integer(), integer(), non_neg_integer()}
  defp scope_rank(%Record{layer: layer, width: width, pattern_index: pattern_index}),
    do: {layer, -width, pattern_index}

  @spec classify_scope(placed() | nil, t(), LineSpans.t(), non_neg_integer(), line_text() | nil) ::
          scope()
  defp classify_scope(nil, _hl, _store, _line, _line_text), do: :code

  defp classify_scope({%Record{} = record, index}, hl, store, line, line_text) do
    case capture_name_at(hl, record.capture_id) do
      name when name in ["string", "string.escape", "string.regexp"] -> :string
      "comment.documentation" <> _suffix -> :comment
      "comment" when is_nil(line_text) -> :comment
      "comment" -> comment_scope(store, span_start(store, line, index), line_text)
      _other -> :code
    end
  end

  # The line where the span of the record at `index` starts, and its record's position there. The k-th record
  # continued from above on a line belongs to the k-th record that continues below on the line above, because both
  # lines keep their spans in start order.
  @spec span_start(LineSpans.t(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()} | :unknown
  defp span_start(store, line, index) do
    records = LineSpans.records(store, line)
    record = Enum.at(records, index)

    cond do
      not record.continued_above ->
        {line, index}

      line == 0 ->
        :unknown

      true ->
        continued = for {%Record{continued_above: true}, at} <- Enum.with_index(records), do: at
        ordinal = Enum.find_index(continued, &(&1 == index))
        above = LineSpans.records(store, line - 1)
        below = for {%Record{continues_below: true}, at} <- Enum.with_index(above), do: at

        case partner(length(continued) == length(below), ordinal, below, above, record) do
          nil -> :unknown
          above_index -> span_start(store, line - 1, above_index)
        end
    end
  end

  # When both lines hold the same number of continuing records they pair by position, which the record order
  # guarantees. A splice that deleted lines can leave the counts unequal; then only a record whose span no other
  # record above could be is taken, and anything else is a broken chain.
  @spec partner(boolean(), non_neg_integer(), [non_neg_integer()], [Record.t()], Record.t()) ::
          non_neg_integer() | nil
  defp partner(true, ordinal, below, above, record) do
    at = Enum.at(below, ordinal)
    if same_span?(Enum.at(above, at), record), do: at
  end

  defp partner(false, _ordinal, below, above, record) do
    case Enum.filter(below, &same_span?(Enum.at(above, &1), record)) do
      [only] -> only
      _none_or_ambiguous -> nil
    end
  end

  @spec same_span?(Record.t(), Record.t()) :: boolean()
  defp same_span?(above, below),
    do:
      {above.capture_id, above.width, above.layer, above.pattern_index} ==
        {below.capture_id, below.width, below.layer, below.pattern_index}

  @comment_delimiters ["#", "//", "/*", "--", "%", "\"", "<!--", "<%!--", ";", "{-", "(*"]

  # The span's text with leading whitespace trimmed begins with a delimiter. Leading whitespace can run over several
  # lines, so the check follows the span's records down line by line until it shows a byte that is not whitespace,
  # or ends. The records bound the text, not the record width, which an edit leaves stale until the next result.
  # A delimiter has no newline, so the first such line decides.
  @spec comment_scope(
          LineSpans.t(),
          {non_neg_integer(), non_neg_integer()} | :unknown,
          line_text()
        ) :: scope()
  defp comment_scope(_store, :unknown, _line_text), do: :comment

  defp comment_scope(store, {line, index}, line_text) do
    record = store |> LineSpans.records(line) |> Enum.at(index)

    case line_text.(line) do
      text when is_binary(text) ->
        from = if record.continued_above, do: 0, else: min(record.start_col, byte_size(text))
        to = record |> record_end(byte_size(text)) |> max(from)
        trimmed = text |> binary_part(from, to - from) |> String.trim_leading()

        cond do
          trimmed != "" ->
            delimiter_scope(trimmed)

          record.continues_below ->
            comment_scope(store, span_below(store, line, index), line_text)

          true ->
            :code
        end

      nil ->
        :code
    end
  end

  @spec record_end(Record.t(), non_neg_integer()) :: non_neg_integer()
  defp record_end(%Record{end_col: :line_end}, line_size), do: line_size
  defp record_end(%Record{end_col: end_col}, line_size), do: min(end_col, line_size)

  # The position on the next line of the record that continues the span of the record at `index`.
  @spec span_below(LineSpans.t(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()} | :unknown
  defp span_below(store, line, index) do
    records = LineSpans.records(store, line)
    record = Enum.at(records, index)
    continuing = for {%Record{continues_below: true}, at} <- Enum.with_index(records), do: at
    ordinal = Enum.find_index(continuing, &(&1 == index))
    next = LineSpans.records(store, line + 1)
    continued = for {%Record{continued_above: true}, at} <- Enum.with_index(next), do: at

    case partner(length(continuing) == length(continued), ordinal, continued, next, record) do
      nil -> :unknown
      next_index -> {line + 1, next_index}
    end
  end

  @spec delimiter_scope(String.t()) :: scope()
  defp delimiter_scope(text) do
    if Enum.any?(@comment_delimiters, &String.starts_with?(text, &1)),
      do: :comment,
      else: :code
  end

  @doc """
  Returns the spans that start on buffer line `line_index`, in start order: each one's start column, byte width and capture name.

  The parser's records come from the line store, and the semantic spans from their own index, placed by `line_start_byte`; the line's own newline counts as part of the line, `line_byte_size` long without it. A span that starts on the line and goes on past it keeps its whole width. Equal starts keep the parser's span first.
  """
  @spec captures_starting_on_line(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          [line_capture()]
  def captures_starting_on_line(%__MODULE__{} = hl, line_index, line_start_byte, line_byte_size)
      when is_integer(line_index) and line_index >= 0 and is_integer(line_start_byte) and
             line_start_byte >= 0 and is_integer(line_byte_size) and line_byte_size >= 0 do
    syntax =
      for %Record{continued_above: false} = record <- syntax_records(hl.syntax, line_index),
          do: {record.start_col, record.width, record.capture_id}

    semantic = semantic_starts(hl.semantic, line_start_byte, line_byte_size)

    for {start_col, width, capture_id} <- Enum.sort_by(syntax ++ semantic, &elem(&1, 0)),
        do: {start_col, width, capture_name_at(hl, capture_id) || ""}
  end

  @spec syntax_records(LineSpans.t() | nil, non_neg_integer()) :: [Record.t()]
  defp syntax_records(nil, _line_index), do: []
  defp syntax_records(%LineSpans{} = store, line_index), do: LineSpans.records(store, line_index)

  @spec semantic_starts(semantic_layer() | nil, non_neg_integer(), non_neg_integer()) ::
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp semantic_starts(nil, _line_start, _line_size), do: []

  defp semantic_starts({_identity, _names, spans, span_index}, line_start, line_size) do
    # From one byte before the line, so a zero-width span at the line's start is found too.
    {found, _read} = overlapping_in(spans, span_index, line_start - 1, line_start + line_size + 1)

    for %Span{start_byte: start} = span <- found,
        start >= line_start,
        do: {start - line_start, span.end_byte - start, span.capture_id}
  end

  @doc """
  Splits buffer line `line_index` into styled segments from the line store.

  The line's own records give its syntax spans, so no earlier line is read. `line_start_byte` places the semantic spans that `compose_semantic_layer/2` kept by absolute offset; it is not used for syntax. A line the store does not hold, or a highlight with no store, has no syntax spans.
  """
  @spec styles_for_line(
          t(),
          non_neg_integer(),
          String.t(),
          non_neg_integer(),
          style_resolver() | nil
        ) :: [styled_segment()]
  def styles_for_line(%__MODULE__{} = hl, line_index, line_text, line_start_byte, resolver)
      when is_integer(line_index) and line_index >= 0 and is_binary(line_text) and
             is_integer(line_start_byte) and line_start_byte >= 0 do
    paint_entries(
      line_text,
      line_entries(hl, line_index, line_text, line_start_byte),
      hl,
      resolver
    )
  end

  @doc """
  Splits consecutive buffer lines, starting at `first_line`, into styled segments from the line store.

  Each element of `lines` is `{line_text, line_start_byte}`. Each line costs what `styles_for_line/5` costs for it alone.
  """
  @spec styles_for_visible_lines(
          t(),
          non_neg_integer(),
          [{String.t(), non_neg_integer()}],
          style_resolver() | nil
        ) :: [[styled_segment()]]
  def styles_for_visible_lines(%__MODULE__{} = hl, first_line, lines, resolver)
      when is_integer(first_line) and first_line >= 0 and is_list(lines) do
    {segments, _next_line} =
      Enum.map_reduce(lines, first_line, fn {line_text, line_start_byte}, line_index ->
        {styles_for_line(hl, line_index, line_text, line_start_byte, resolver), line_index + 1}
      end)

    segments
  end

  @doc """
  Returns the byte ranges of buffer line `line_index` covered by comment captures, from the line store.

  Syntax ranges come first, in the order of the line's records, then semantic ones.
  """
  @spec comment_ranges_for_line(t(), non_neg_integer(), String.t(), non_neg_integer()) :: [
          {non_neg_integer(), non_neg_integer()}
        ]
  def comment_ranges_for_line(%__MODULE__{} = hl, line_index, line_text, line_start_byte)
      when is_integer(line_index) and line_index >= 0 and is_binary(line_text) and
             is_integer(line_start_byte) and line_start_byte >= 0 do
    line_len = byte_size(line_text)

    for {rel_start, rel_end, {_layer, _width, _pattern_index, capture_id}} <-
          line_entries(hl, line_index, line_text, line_start_byte),
        comment_capture?(hl, capture_id),
        start_col = max(rel_start, 0),
        end_col = min(rel_end, line_len),
        end_col > start_col,
        do: {start_col, end_col}
  end

  @doc """
  Returns true when the line painters have any span to paint: a record in the line store or a semantic span.

  It reads no line.
  """
  @spec has_line_spans?(t()) :: boolean()
  def has_line_spans?(%__MODULE__{syntax: syntax, semantic: semantic}),
    do: syntax_records?(syntax) or semantic_spans?(semantic)

  @spec syntax_records?(LineSpans.t() | nil) :: boolean()
  defp syntax_records?(nil), do: false
  defp syntax_records?(%LineSpans{} = store), do: LineSpans.any_records?(store)

  @spec semantic_spans?(semantic_layer() | nil) :: boolean()
  defp semantic_spans?(nil), do: false
  defp semantic_spans?({_identity, _names, spans, _index}), do: tuple_size(spans) > 0

  # The spans on one buffer line: starting before its end, ending after its start.
  # Syntax spans come from the line's records, then the semantic spans that overlap the line.
  # The two groups have different layers, so the order between them changes no segment.
  @spec line_entries(t(), non_neg_integer(), String.t(), non_neg_integer()) :: [line_entry()]
  defp line_entries(hl, line_index, line_text, line_start) do
    line_len = byte_size(line_text)

    syntax_entries(hl.syntax, line_index, line_len) ++
      semantic_entries(hl.semantic, line_start, line_start + line_len)
  end

  @spec syntax_entries(LineSpans.t() | nil, non_neg_integer(), non_neg_integer()) ::
          [line_entry()]
  defp syntax_entries(nil, _line_index, _line_len), do: []

  defp syntax_entries(%LineSpans{} = store, line_index, line_len) do
    for record <- LineSpans.records(store, line_index),
        {rel_start, rel_end, _entry} = entry = record_entry(record, line_len),
        rel_start < line_len and rel_end > 0,
        do: entry
  end

  # A span that started on an earlier line starts before this one, and one that goes on ends past this line's end.
  # Only the clipped columns matter after that.
  @spec record_entry(Record.t(), non_neg_integer()) :: line_entry()
  defp record_entry(%Record{} = record, line_len) do
    rel_start = if record.continued_above, do: -1, else: record.start_col
    rel_end = if record.end_col == :line_end, do: line_len + 1, else: record.end_col

    {rel_start, rel_end, {record.layer, record.width, record.pattern_index, record.capture_id}}
  end

  @spec semantic_entries(semantic_layer() | nil, non_neg_integer(), non_neg_integer()) ::
          [line_entry()]
  defp semantic_entries(nil, _first_byte, _end_byte), do: []

  defp semantic_entries({_identity, _names, spans, span_index}, first_byte, end_byte) do
    {found, _read} = overlapping_in(spans, span_index, first_byte, end_byte)
    Enum.map(found, &span_entry(&1, first_byte))
  end

  @spec overlapping_in(span_tuple(), span_index(), integer(), integer()) ::
          {[Span.t()], read :: non_neg_integer()}
  defp overlapping_in(spans, {long_positions, long_max_ends}, first_byte, end_byte) do
    count = tuple_size(spans)

    {short_from, short_probes} =
      first_start_after(spans, first_byte - @long_span_bytes, 0, count, 0)

    range = {first_byte, end_byte}
    {short, short_read} = walk_short_spans(spans, count, short_from, range, [], 0)

    {long_from, long_probes} =
      first_max_end_after(long_max_ends, first_byte, 0, tuple_size(long_max_ends), 0)

    {long, long_read} = walk_long_spans(spans, long_positions, long_from, range, [], 0)

    {merge_by_position(short, long, []), short_probes + short_read + long_probes + long_read}
  end

  @spec comment_capture?(t(), non_neg_integer()) :: boolean()
  defp comment_capture?(hl, capture_id) do
    case capture_name_at(hl, capture_id) do
      "comment" <> _rest -> true
      _ -> false
    end
  end

  # ── Private: indexed lookup ──────────────────────────────────────────

  @typep byte_range :: {first_byte :: integer(), end_byte :: integer()}
  @typep positioned_spans :: [{non_neg_integer(), Span.t()}]

  # The first tuple position whose span starts after `threshold`, with the number of probes. A short span that
  # starts at or before `first_byte - @long_span_bytes` ends at or before `first_byte`.
  @spec first_start_after(
          span_tuple(),
          integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          {non_neg_integer(), non_neg_integer()}
  defp first_start_after(_spans, _threshold, low, high, probes) when low >= high,
    do: {low, probes}

  defp first_start_after(spans, threshold, low, high, probes) do
    middle = div(low + high, 2)

    if elem(spans, middle).start_byte > threshold,
      do: first_start_after(spans, threshold, low, middle, probes + 1),
      else: first_start_after(spans, threshold, middle + 1, high, probes + 1)
  end

  # The first long-span entry whose running maximum end passes `first_byte`, with the number of probes. Every long
  # span before it ends at or before `first_byte`.
  @spec first_max_end_after(
          tuple(),
          integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          {non_neg_integer(), non_neg_integer()}
  defp first_max_end_after(_max_ends, _first_byte, low, high, probes) when low >= high,
    do: {low, probes}

  defp first_max_end_after(max_ends, first_byte, low, high, probes) do
    middle = div(low + high, 2)

    if elem(max_ends, middle) > first_byte,
      do: first_max_end_after(max_ends, first_byte, low, middle, probes + 1),
      else: first_max_end_after(max_ends, first_byte, middle + 1, high, probes + 1)
  end

  # Walks the span tuple from `position` until a span starts at or after the range end. Long spans are skipped
  # here because the long-span walk finds them.
  @spec walk_short_spans(
          span_tuple(),
          non_neg_integer(),
          non_neg_integer(),
          byte_range(),
          positioned_spans(),
          non_neg_integer()
        ) :: {positioned_spans(), non_neg_integer()}
  defp walk_short_spans(_spans, count, position, _range, acc, read) when position >= count,
    do: {:lists.reverse(acc), read}

  defp walk_short_spans(spans, count, position, {first_byte, end_byte} = range, acc, read) do
    case elem(spans, position) do
      %{start_byte: start_byte} when start_byte >= end_byte ->
        {:lists.reverse(acc), read + 1}

      %{start_byte: start_byte, end_byte: span_end} = span
      when span_end > first_byte and span_end - start_byte <= @long_span_bytes ->
        walk_short_spans(spans, count, position + 1, range, [{position, span} | acc], read + 1)

      _outside_or_long ->
        walk_short_spans(spans, count, position + 1, range, acc, read + 1)
    end
  end

  # Walks the long-span entries from `entry` until a long span starts at or after the range end.
  @spec walk_long_spans(
          span_tuple(),
          tuple(),
          non_neg_integer(),
          byte_range(),
          positioned_spans(),
          non_neg_integer()
        ) :: {positioned_spans(), non_neg_integer()}
  defp walk_long_spans(spans, long_positions, entry, range, acc, read)
       when entry < tuple_size(long_positions) do
    {first_byte, end_byte} = range
    position = elem(long_positions, entry)

    case elem(spans, position) do
      %{start_byte: start_byte} when start_byte >= end_byte ->
        {:lists.reverse(acc), read + 1}

      %{end_byte: span_end} = span when span_end > first_byte ->
        walk_long_spans(
          spans,
          long_positions,
          entry + 1,
          range,
          [{position, span} | acc],
          read + 1
        )

      _ended_before ->
        walk_long_spans(spans, long_positions, entry + 1, range, acc, read + 1)
    end
  end

  defp walk_long_spans(_spans, _long_positions, _entry, _range, acc, read),
    do: {:lists.reverse(acc), read}

  # Merges two position-ordered lists into tuple order, so ties between equal spans resolve as a full scan does.
  @spec merge_by_position(positioned_spans(), positioned_spans(), [Span.t()]) :: [Span.t()]
  defp merge_by_position([], [], acc), do: :lists.reverse(acc)

  defp merge_by_position([{_p, span} | rest], [], acc),
    do: merge_by_position(rest, [], [span | acc])

  defp merge_by_position([], [{_p, span} | rest], acc),
    do: merge_by_position([], rest, [span | acc])

  defp merge_by_position([{p, span} | rest], [{q, _} | _] = long, acc) when p < q,
    do: merge_by_position(rest, long, [span | acc])

  defp merge_by_position(short, [{_q, span} | rest], acc),
    do: merge_by_position(short, rest, [span | acc])

  # ── Private: innermost-wins span resolution ──────────────────────────
  #
  # Tree-sitter queries emit captures on both parent and child nodes. The
  # correct rendering is *innermost-wins*: a child node's capture overrides
  # its parent's capture for the child's byte range. The parent's style
  # resumes after the child ends. Injection spans (layer > 0) always beat
  # outer spans (layer 0) at the same position.
  #
  # Algorithm:
  #   1. Convert overlapping spans to boundary events (:open / :close)
  #   2. Sort events by position (close before open at same byte)
  #   3. Walk events maintaining a sorted active set
  #   4. Priority: layer DESC, width ASC, pattern_index DESC
  #   5. Emit segments at each style-change boundary

  # One span on one line: its start and end relative to the line's start, and its precedence entry.
  # The start may lie before the line and the end past it.
  @typep line_entry :: {rel_start :: integer(), rel_end :: integer(), active_entry()}

  @spec span_entry(Span.t(), non_neg_integer()) :: line_entry()
  defp span_entry(%Span{} = span, line_start) do
    {span.start_byte - line_start, span.end_byte - line_start,
     {span.layer, span.end_byte - span.start_byte, span.pattern_index, span.capture_id}}
  end

  # `entries` are the spans that overlap the line, in the order their ties resolve.
  @spec paint_entries(String.t(), [line_entry()], t(), style_resolver() | nil) ::
          [styled_segment()]
  defp paint_entries(line_text, entries, hl, resolver) do
    # Filter out internal captures (names starting with _) before the sweep.
    # These are used by tree-sitter queries for predicate matching only,
    # not for highlighting. Neovim and Helix both skip these.
    case Enum.reject(entries, fn {_s, _e, {_l, _w, _p, id}} -> internal_capture?(hl, id) end) do
      [] ->
        [{line_text, Face.new()}]

      visible ->
        visible
        |> entries_to_events(byte_size(line_text))
        |> sweep_events(line_text, hl, resolver, 0, [], [])
    end
  end

  @spec internal_capture?(t(), non_neg_integer()) :: boolean()
  defp internal_capture?(hl, capture_id) do
    case capture_name_at(hl, capture_id) do
      "_" <> _ -> true
      _ -> false
    end
  end

  # O(1) capture name lookup via tuple elem/2.
  @spec capture_name_at(t(), non_neg_integer()) :: String.t() | nil
  defp capture_name_at(%__MODULE__{capture_names: names}, id) when id >= 0 do
    if id < tuple_size(names), do: elem(names, id), else: nil
  end

  defp capture_name_at(_hl, _id), do: nil

  @typep span_event :: {non_neg_integer(), :open | :close, active_entry()}

  @spec entries_to_events([line_entry()], non_neg_integer()) :: [span_event()]
  defp entries_to_events(entries, line_len) do
    entries
    |> Enum.flat_map(fn {rel_start, rel_end, entry} ->
      s = max(rel_start, 0)
      e = min(rel_end, line_len)

      if e > s do
        [{s, :open, entry}, {e, :close, entry}]
      else
        []
      end
    end)
    |> Enum.sort_by(fn
      # Close before open at same position. Among closes, narrower first.
      # Among opens, broader first (parent opens before child).
      {pos, :close, {_layer, width, _pattern_index, _capture_id}} -> {pos, 0, width}
      {pos, :open, {_layer, width, _pattern_index, _capture_id}} -> {pos, 1, -width}
    end)
  end

  # Walk events left-to-right, emitting segments at each style change.
  # `active` is a sorted list of {layer, width, pattern_index, capture_id}
  # where hd(active) is always the winning span.
  @typep active_entry ::
           {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @spec sweep_events(
          [span_event()],
          String.t(),
          t(),
          style_resolver() | nil,
          non_neg_integer(),
          [active_entry()],
          [styled_segment()]
        ) :: [styled_segment()]
  defp sweep_events([], line_text, _hl, _resolver, pos, _active, acc) do
    line_len = byte_size(line_text)

    if pos < line_len do
      seg = safe_binary_slice(line_text, pos, line_len - pos)
      Enum.reverse([{seg, Face.new()} | acc])
    else
      Enum.reverse(acc)
    end
  end

  defp sweep_events([{event_pos, type, entry} | rest], line_text, hl, resolver, pos, active, acc) do
    acc =
      if event_pos > pos do
        style = winning_style(active, hl, resolver)
        seg = safe_binary_slice(line_text, pos, event_pos - pos)
        [{seg, style} | acc]
      else
        acc
      end

    new_pos = max(pos, event_pos)

    active =
      case type do
        :open -> insert_active(active, entry)
        :close -> remove_active(active, entry)
      end

    sweep_events(rest, line_text, hl, resolver, new_pos, active, acc)
  end

  @spec winning_style([active_entry()], t(), style_resolver() | nil) :: Face.t()
  defp winning_style([], _hl, _resolver), do: Face.new()

  defp winning_style([{_layer, _width, _pidx, capture_id} | _], hl, resolver),
    do: resolve_style(hl, capture_id, resolver)

  # Insert into active set maintaining priority order:
  # (layer DESC, width ASC, pattern_index DESC)
  # The head is always the winner.
  @spec insert_active([active_entry()], active_entry()) :: [active_entry()]
  defp insert_active([], entry), do: [entry]

  defp insert_active([{hl, hw, hp, _} = head | tail], {el, ew, ep, _} = entry)
       when el > hl or (el == hl and ew < hw) or (el == hl and ew == hw and ep > hp) do
    [entry, head | tail]
  end

  defp insert_active([head | tail], entry) do
    [head | insert_active(tail, entry)]
  end

  @spec remove_active([active_entry()], active_entry()) :: [active_entry()]
  defp remove_active([], _entry), do: []
  defp remove_active([entry | tail], entry), do: tail
  defp remove_active([head | tail], entry), do: [head | remove_active(tail, entry)]

  @spec resolve_style(t(), non_neg_integer(), style_resolver() | nil) :: Face.t()
  defp resolve_style(hl, capture_id, resolver) do
    case capture_name_at(hl, capture_id) do
      nil ->
        Face.new()

      name ->
        if resolver do
          resolver.(name)
        else
          FaceRegistry.style_for(hl.face_registry, name)
        end
    end
  end

  @doc """
  Returns a style resolver function for the given face registry.

  Use this to pass to `styles_for_line/5` when you want to override
  the Highlight struct's built-in face registry (e.g., with buffer-local
  face overrides applied).
  """
  @spec resolver_for(FaceRegistry.t()) :: style_resolver()
  def resolver_for(registry) do
    fn name -> FaceRegistry.style_for(registry, name) end
  end

  # Safely extract a substring using byte offsets. When highlight spans are
  # stale (buffer edited since last highlight), byte offsets can land
  # mid-codepoint, producing invalid UTF-8. This snaps offsets to the nearest
  # valid character boundary to avoid downstream crashes in display_width.
  @spec safe_binary_slice(binary(), non_neg_integer(), non_neg_integer()) :: binary()
  defp safe_binary_slice(text, start, len) when start >= 0 and len >= 0 do
    text_len = byte_size(text)
    clamped_start = min(start, text_len)
    clamped_len = min(len, text_len - clamped_start)

    result = binary_part(text, clamped_start, clamped_len)

    if String.valid?(result) do
      result
    else
      # Byte offsets are misaligned with character boundaries. Fall back to
      # the full remaining text from `start` so we don't lose content.
      remaining = binary_part(text, clamped_start, text_len - clamped_start)

      if String.valid?(remaining) do
        remaining
      else
        # Extremely stale spans. Return empty to skip rather than crash.
        ""
      end
    end
  end
end
