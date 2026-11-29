defmodule MingaEditor.UI.Highlight do
  @moduledoc """
  Stores and queries tree-sitter highlight state for a buffer.

  Holds the current highlight spans as a tuple of `Minga.Language.Highlight.Span`
  structs, plus capture names, version counter, and theme. Provides `styles_for_line/3`
  to split a line into styled segments for rendering.

  ## Finding the spans at a position

  The span tuple is sorted by start byte, but the end bytes are not ordered: a block comment or heredoc that starts
  far above a position still covers it. Every span set therefore carries a small index of its long spans, those
  wider than 128 bytes, with a running maximum of their end bytes. A lookup of the byte range `[a, b)` reads two
  places. Short spans that reach `a` start after `a - 128`, so a binary search by start finds them. Long spans that
  reach `a` start at or after the first long span whose running maximum end passes `a`. The lookup walks forward
  from both points and merges the two in tuple order, so its work follows the spans near the range, not the spans
  before it.

  ## The line store

  Buffer windows paint from a second copy of the same parse: `put_line_spans/3` keeps the parser's per-line records in a `Minga.Language.Highlight.LineSpans` store, and the line-addressed painters (`styles_for_line/5`, `styles_for_visible_lines/4`, `comment_ranges_for_line/4`) read a line's own records, so they never look at the lines before it. The store matches one buffer change sequence: `apply_buffer_change/3` carries it through each edit, and a result is compared line by line only when it was parsed from that sequence. `cursor/1` and `lines_changed_since/2` tell a renderer which lines may paint differently since it last looked.

  Until semantic tokens move into a store of their own (#4475, slice 4), `compose_semantic_layer/2` also keeps the semantic spans apart, by absolute byte offset, and the line painters add the ones that overlap the line. Any change to them makes every line a candidate.

  The absolute spans, `put_spans/3` and the absolute painters stay for the callers that do not paint buffer windows: scopes, prettify, review windows and snippets.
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

  @enforce_keys [
    :version,
    :spans,
    :span_index,
    :span_identity,
    :capture_names,
    :theme,
    :face_registry
  ]
  defstruct [
    :version,
    :spans,
    :span_index,
    :span_identity,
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
  @typep span_identity :: {:stored, reference()} | {:composed, non_neg_integer()}
  # The tuple positions of the spans wider than @long_span_bytes, in tuple order, and the running maximum of their
  # end bytes.
  @typep span_index :: {long_positions :: tuple(), long_max_ends :: tuple()}
  # The semantic spans of a composed highlight, apart from the parser's, with the parser's own capture names.
  @typep semantic_layer ::
           {identity :: non_neg_integer(), parser_names :: tuple(), spans :: span_tuple(),
            span_index()}
  @typedoc "Highlight state for a buffer."
  @type t :: %__MODULE__{
          version: non_neg_integer(),
          spans: span_tuple(),
          span_index: span_index(),
          span_identity: span_identity(),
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

  @typedoc "Source scope at a byte offset, derived from highlight captures."
  @type scope :: :code | :string | :comment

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
      version: 0,
      spans: {},
      span_index: {{}, {}},
      span_identity: {:stored, make_ref()},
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
      version: 0,
      spans: {},
      span_index: {{}, {}},
      span_identity: {:stored, make_ref()},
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

  Preserves the parsed `spans`, `version`, and `capture_names` (which are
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
  Returns a render cache fingerprint without traversing document spans.

  Stored spans receive a cheap identity on each accepted update, including identical replacements. Composed spans use a content digest so repeated semantic composition during rendering remains stable. Names, palette, face overrides, and parser correlation keep their existing invalidation behavior.
  """
  @spec fingerprint(t()) :: non_neg_integer()
  def fingerprint(%__MODULE__{} = hl) do
    :erlang.phash2(
      {hl.version, hl.span_identity, hl.capture_names, hl.theme, hl.face_registry,
       hl.parser_correlation, hl.syntax_identity, hl.syntax_result}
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

  @doc "Returns the identity of the absolute span tuple, which changes whenever the tuple does."
  @spec span_identity(t()) :: term()
  def span_identity(%__MODULE__{span_identity: identity}), do: identity

  @doc """
  Returns the highlight without its absolute spans and their index, for a receiver that already holds the spans of the same `span_identity/1`. `attach_spans/2` puts them back.
  """
  @spec detach_spans(t()) :: t()
  def detach_spans(%__MODULE__{} = hl), do: %{hl | spans: {}, span_index: {{}, {}}}

  @doc """
  Puts back the absolute spans of a highlight `detach_spans/1` stripped, taken from `holder`.

  The spans are taken only from a holder with the same `span_identity/1`, so a line store is never paired with spans of another parse. From any other holder the highlight keeps no absolute spans.
  """
  @spec attach_spans(t(), t() | nil) :: t()
  def attach_spans(
        %__MODULE__{span_identity: identity} = hl,
        %__MODULE__{span_identity: identity} = holder
      ),
      do: %{hl | spans: holder.spans, span_index: holder.span_index}

  def attach_spans(%__MODULE__{} = hl, _holder), do: hl

  @doc "Stores capture names from a `highlight_names` event."
  @spec put_names(t(), [String.t()]) :: t()
  def put_names(%__MODULE__{} = hl, names) when is_list(names) do
    %{hl | capture_names: List.to_tuple(names)}
  end

  @doc """
  Stores highlight spans from a `highlight_spans` event.

  Only updates if the incoming version is >= the current version,
  preventing stale async results from overwriting newer ones.

  The spans must be `Minga.Language.Highlight.Span` structs sorted by start byte, as the parser decoder produces
  them. They are stored without another pass to check their type.
  """
  @spec put_spans(t(), non_neg_integer(), [Span.t()]) :: t()
  def put_spans(%__MODULE__{version: current} = hl, version, _spans)
      when version < current do
    hl
  end

  def put_spans(%__MODULE__{} = hl, version, spans) when is_list(spans) do
    %{
      hl
      | version: version,
        spans: List.to_tuple(spans),
        span_index: index_spans(spans),
        span_identity: {:stored, make_ref()}
    }
  end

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

    sorted = Enum.sort_by(Tuple.to_list(hl.spans) ++ semantic_spans, & &1.start_byte)
    composed = List.to_tuple(sorted)

    semantic =
      {:erlang.phash2({names, spans}), parser_names, List.to_tuple(semantic_spans),
       index_spans(semantic_spans)}

    %{
      hl
      | capture_names: capture_names,
        spans: composed,
        span_index: index_spans(sorted),
        span_identity: {:composed, :erlang.phash2(composed, 4_294_967_296)},
        semantic: semantic
    }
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

  The result keeps this highlight's `syntax_sequence`, so `syntax_matches?/2` still says the stored highlight has not followed the edits: it is for painting only, and its cursor is never one a renderer should keep. Its absolute spans and their identity are unchanged.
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
  defp splice_through(store, delta), do: LineSpans.splice(store, EditDelta.line_splices([delta]))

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

  The parser manager sends this for a buffer it holds out of parsing because the parser died on it. Unlike a parse result it carries no text to compare with the store, so neither the change sequence nor the parser version can make it stale: the absolute spans and every line's records go, every line is stamped for repainting, and the store keeps its sequence so the next real result is accepted or dropped by the usual rules. The parse counts as settled, since nothing more is coming for it. A highlight correlated with another generation, such as a buffer registered again with another language, is left alone (`:foreign`).
  """
  @spec clear_syntax(t(), EventCorrelation.generation()) :: {:ok, t()} | :foreign
  def clear_syntax(
        %__MODULE__{parser_correlation: %EventCorrelation{generation: generation} = correlation} =
          hl,
        generation
      ) do
    cleared = hl |> put_spans(hl.version + 1, []) |> clear_line_store()
    {:ok, %{cleared | completed_parse: correlation}}
  end

  def clear_syntax(%__MODULE__{}, _generation), do: :foreign

  @spec clear_line_store(t()) :: t()
  defp clear_line_store(%__MODULE__{syntax: nil} = hl), do: hl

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
  Returns the tree-sitter scope at a document byte offset.

  Empty or unavailable highlight data degrades to `:code` so editing features keep their existing behavior when no parser data is available.
  """
  @spec scope_at(t(), non_neg_integer()) :: scope()
  def scope_at(hl, byte_offset), do: scope_at(hl, byte_offset, nil)

  @doc """
  Returns the tree-sitter scope at a document byte offset, using source text to disambiguate style captures that are not semantic scopes.
  """
  @spec scope_at(t(), non_neg_integer(), String.t() | nil) :: scope()
  def scope_at(hl, byte_offset, source_text)

  def scope_at(%__MODULE__{spans: spans}, _byte_offset, _source_text)
      when tuple_size(spans) == 0 do
    :code
  end

  def scope_at(%__MODULE__{} = hl, byte_offset, source_text)
      when is_integer(byte_offset) and byte_offset >= 0 do
    {containing, _read} = overlapping_spans(hl, byte_offset, byte_offset + 1)

    containing
    |> Enum.reduce(nil, &scope_winner(&1, hl, &2))
    |> classify_scope(hl, source_text, byte_offset)
  end

  def scope_at(_hl, _byte_offset, _source_text), do: :code

  @typep scope_candidate ::
           {layer :: non_neg_integer(), width :: non_neg_integer(),
            pattern_index :: non_neg_integer(), capture_id :: non_neg_integer(),
            start_byte :: non_neg_integer(), end_byte :: non_neg_integer()}

  @spec scope_winner(Span.t(), t(), scope_candidate() | nil) :: scope_candidate() | nil
  defp scope_winner(span, hl, winner) do
    if internal_capture?(hl, span.capture_id) do
      winner
    else
      scope_entry = scope_entry(span)
      better_scope_candidate(scope_entry, winner)
    end
  end

  @spec scope_entry(Span.t()) :: scope_candidate()
  defp scope_entry(span) do
    {span.layer, span.end_byte - span.start_byte, span.pattern_index, span.capture_id,
     span.start_byte, span.end_byte}
  end

  @spec better_scope_candidate(scope_candidate(), scope_candidate() | nil) :: scope_candidate()
  defp better_scope_candidate(candidate, nil), do: candidate

  defp better_scope_candidate(
         {layer, _width, _pattern_index, _capture_id, _start_byte, _end_byte} = candidate,
         {winner_layer, _winner_width, _winner_pattern_index, _winner_capture_id,
          _winner_start_byte, _winner_end_byte}
       )
       when layer > winner_layer,
       do: candidate

  defp better_scope_candidate(
         {layer, _width, _pattern_index, _capture_id, _start_byte, _end_byte},
         {winner_layer, _winner_width, _winner_pattern_index, _winner_capture_id,
          _winner_start_byte, _winner_end_byte} = winner
       )
       when layer < winner_layer,
       do: winner

  defp better_scope_candidate(
         {_layer, width, _pattern_index, _capture_id, _start_byte, _end_byte} = candidate,
         {_winner_layer, winner_width, _winner_pattern_index, _winner_capture_id,
          _winner_start_byte, _winner_end_byte}
       )
       when width < winner_width,
       do: candidate

  defp better_scope_candidate(
         {_layer, width, _pattern_index, _capture_id, _start_byte, _end_byte},
         {_winner_layer, winner_width, _winner_pattern_index, _winner_capture_id,
          _winner_start_byte, _winner_end_byte} = winner
       )
       when width > winner_width,
       do: winner

  defp better_scope_candidate(
         {_layer, _width, pattern_index, _capture_id, _start_byte, _end_byte} = candidate,
         {_winner_layer, _winner_width, winner_pattern_index, _winner_capture_id,
          _winner_start_byte, _winner_end_byte}
       )
       when pattern_index > winner_pattern_index,
       do: candidate

  defp better_scope_candidate(_candidate, winner), do: winner

  @spec classify_scope(scope_candidate() | nil, t(), String.t() | nil, non_neg_integer()) ::
          scope()
  defp classify_scope(nil, _hl, _source_text, _byte_offset), do: :code

  defp classify_scope(
         {_layer, _width, _pattern_index, capture_id, start_byte, end_byte},
         hl,
         source_text,
         _byte_offset
       ) do
    hl
    |> capture_name_at(capture_id)
    |> classify_capture_name(source_text, start_byte, end_byte)
  end

  @spec classify_capture_name(
          String.t() | nil,
          String.t() | nil,
          non_neg_integer(),
          non_neg_integer()
        ) :: scope()
  defp classify_capture_name("string", _source_text, _start_byte, _end_byte), do: :string
  defp classify_capture_name("string.escape", _source_text, _start_byte, _end_byte), do: :string
  defp classify_capture_name("string.regexp", _source_text, _start_byte, _end_byte), do: :string

  defp classify_capture_name(
         "comment.documentation" <> _suffix,
         _source_text,
         _start_byte,
         _end_byte
       ),
       do: :comment

  defp classify_capture_name("comment", nil, _start_byte, _end_byte), do: :comment

  defp classify_capture_name("comment", source_text, start_byte, end_byte),
    do: comment_scope_from_source(source_text, start_byte, end_byte)

  defp classify_capture_name(_name, _source_text, _start_byte, _end_byte), do: :code

  @comment_delimiters ["#", "//", "/*", "--", "%", "\"", "<!--", "<%!--", ";", "{-", "(*"]

  @spec comment_scope_from_source(String.t(), non_neg_integer(), non_neg_integer()) :: scope()
  defp comment_scope_from_source(source_text, start_byte, end_byte) do
    source_text
    |> text_slice(start_byte, end_byte)
    |> comment_scope_from_span_text()
  end

  @spec text_slice(String.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  defp text_slice(source_text, start_byte, end_byte) do
    clamped_start = min(start_byte, byte_size(source_text))
    clamped_end = min(max(end_byte, clamped_start), byte_size(source_text))
    binary_part(source_text, clamped_start, clamped_end - clamped_start)
  end

  @spec comment_scope_from_span_text(String.t()) :: scope()
  defp comment_scope_from_span_text(span_text) do
    trimmed = String.trim_leading(span_text)

    if Enum.any?(@comment_delimiters, &String.starts_with?(trimmed, &1)) do
      :comment
    else
      :code
    end
  end

  @doc """
  Splits a line into styled segments based on highlight spans.

  Given a line's text and its starting byte offset within the buffer,
  finds all overlapping spans and produces `[{text_segment, Face.t()}]`.
  Unstyled regions get `Face.new()` as their style (anonymous face with
  all fields nil).
  """
  @spec styles_for_line(t(), String.t(), non_neg_integer(), style_resolver() | nil) ::
          [styled_segment()]
  def styles_for_line(hl, line_text, line_start_byte, resolver \\ nil)

  def styles_for_line(%__MODULE__{spans: spans}, line_text, _line_start_byte, _resolver)
      when tuple_size(spans) == 0 do
    [{line_text, Face.new()}]
  end

  def styles_for_line(%__MODULE__{} = hl, line_text, line_start_byte, resolver)
      when is_binary(line_text) and is_integer(line_start_byte) and line_start_byte >= 0 do
    line_end_byte = line_start_byte + byte_size(line_text)
    {overlapping, _read} = overlapping_spans(hl, line_start_byte, line_end_byte)

    case overlapping do
      [] -> [{line_text, Face.new()}]
      _ -> build_segments(line_text, line_start_byte, overlapping, hl, resolver)
    end
  end

  @doc """
  Batch-compute styled segments for multiple consecutive lines in a single
  pass over the span tuple. Returns a list of `[styled_segment()]` in the
  same order as the input lines.

  This is O(total_spans + total_overlapping_pairs) regardless of file size,
  compared to O(spans × visible_lines) for repeated `styles_for_line/3` calls.
  Use this for rendering visible lines.

  Each element in `lines` is `{line_text, line_start_byte}`.
  """
  @spec styles_for_visible_lines(t(), [{String.t(), non_neg_integer()}], style_resolver() | nil) ::
          [[styled_segment()]]
  def styles_for_visible_lines(hl, lines, resolver \\ nil)

  def styles_for_visible_lines(%__MODULE__{spans: spans}, lines, _resolver)
      when tuple_size(spans) == 0 do
    Enum.map(lines, fn {text, _} -> [{text, Face.new()}] end)
  end

  def styles_for_visible_lines(%__MODULE__{spans: spans} = hl, lines, resolver)
      when is_list(lines) do
    span_count = tuple_size(spans)
    watermark = first_visible_watermark(hl, lines)
    {results_rev, _watermark} = batch_lines(lines, spans, span_count, hl, resolver, watermark, [])
    Enum.reverse(results_rev)
  end

  @doc "Returns true when this highlight state has at least one tree-sitter span."
  @spec has_spans?(t()) :: boolean()
  def has_spans?(%__MODULE__{spans: spans}), do: tuple_size(spans) > 0

  @doc """
  Splits buffer line `line_index` into styled segments from the line store.

  The line's own records give its syntax spans, so no earlier line is read. `line_start_byte` places the semantic spans that `compose_semantic_layer/2` kept by absolute offset; it is not used for syntax. The segments equal those `styles_for_line/4` builds from the same spans in absolute offsets. A line the store does not hold, or a highlight with no store, has no syntax spans.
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

  The ranges are those `comment_ranges_for_line/3` finds in the same spans by absolute offset. Syntax ranges come first, then semantic ones, where the absolute spans interleave the two by start.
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

  It is the line store's counterpart of `has_spans?/1` and costs the same, without reading any line.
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

  # The spans on one buffer line, as the absolute painter selects them: starting before its end, ending after its start.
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

  @doc """
  Returns the spans that overlap the byte range `[first_byte, end_byte)`, in tuple order, with the number of spans
  the lookup read to find them.

  A span overlaps when it starts before `end_byte` and ends after `first_byte`, so an empty range returns the spans
  that start before its position and end after it. The read count includes the binary-search probes. It is
  returned so a caller or test can see that a lookup reads the spans near the range, not every span before it.
  """
  @spec overlapping_spans(t(), non_neg_integer(), non_neg_integer()) ::
          {[Span.t()], read :: non_neg_integer()}
  def overlapping_spans(%__MODULE__{spans: spans, span_index: span_index}, first_byte, end_byte)
      when is_integer(first_byte) and first_byte >= 0 and is_integer(end_byte),
      do: overlapping_in(spans, span_index, first_byte, end_byte)

  @spec overlapping_in(span_tuple(), span_index(), non_neg_integer(), integer()) ::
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

  @doc "Returns byte ranges within a line that are covered by comment captures."
  @spec comment_ranges_for_line(t(), String.t(), non_neg_integer()) :: [
          {non_neg_integer(), non_neg_integer()}
        ]
  def comment_ranges_for_line(%__MODULE__{} = hl, line_text, line_start_byte)
      when is_binary(line_text) and is_integer(line_start_byte) and line_start_byte >= 0 do
    line_end_byte = line_start_byte + byte_size(line_text)
    {overlapping, _read} = overlapping_spans(hl, line_start_byte, line_end_byte)

    overlapping
    |> Enum.filter(&comment_span?(hl, &1))
    |> Enum.map(&span_line_range(&1, line_start_byte, line_end_byte))
    |> Enum.reject(fn {start_byte, end_byte} -> end_byte <= start_byte end)
  end

  @spec comment_span?(t(), Span.t()) :: boolean()
  defp comment_span?(hl, %Span{} = span), do: comment_capture?(hl, span.capture_id)

  @spec comment_capture?(t(), non_neg_integer()) :: boolean()
  defp comment_capture?(hl, capture_id) do
    case capture_name_at(hl, capture_id) do
      "comment" <> _rest -> true
      _ -> false
    end
  end

  @spec span_line_range(Span.t(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp span_line_range(span, line_start_byte, line_end_byte) do
    {max(span.start_byte, line_start_byte) - line_start_byte,
     min(span.end_byte, line_end_byte) - line_start_byte}
  end

  # ── Private: batch rendering ─────────────────────────────────────────

  @spec batch_lines(
          [{String.t(), non_neg_integer()}],
          span_tuple(),
          non_neg_integer(),
          t(),
          style_resolver() | nil,
          non_neg_integer(),
          [[styled_segment()]]
        ) :: {[[styled_segment()]], non_neg_integer()}
  defp batch_lines([], _spans, _count, _hl, _resolver, watermark, acc), do: {acc, watermark}

  defp batch_lines([{line_text, line_start} | rest], spans, count, hl, resolver, watermark, acc) do
    line_end = line_start + byte_size(line_text)

    watermark = advance_watermark(spans, count, watermark, line_start)

    overlapping = collect_overlapping(spans, count, watermark, line_start, line_end, [])

    segments =
      case overlapping do
        [] -> [{line_text, Face.new()}]
        _ -> build_segments(line_text, line_start, overlapping, hl, resolver)
      end

    batch_lines(rest, spans, count, hl, resolver, watermark, [segments | acc])
  end

  @spec advance_watermark(span_tuple(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp advance_watermark(_spans, count, idx, _line_start) when idx >= count, do: idx

  defp advance_watermark(spans, count, idx, line_start) do
    span = elem(spans, idx)

    if span.end_byte <= line_start do
      advance_watermark(spans, count, idx + 1, line_start)
    else
      idx
    end
  end

  # A batch starts its watermark where the index says the first line's spans can begin. Every span before that
  # position ends at or before the first line, so the watermark the batch reaches is the one a walk from 0 reaches.
  @spec first_visible_watermark(t(), [{String.t(), non_neg_integer()}]) :: non_neg_integer()
  defp first_visible_watermark(_hl, []), do: 0

  defp first_visible_watermark(hl, [{_text, first_byte} | _rest]),
    do: first_candidate_position(hl, first_byte)

  @spec first_candidate_position(t(), non_neg_integer()) :: non_neg_integer()
  defp first_candidate_position(
         %__MODULE__{spans: spans, span_index: {long_positions, long_max_ends}},
         first_byte
       ) do
    count = tuple_size(spans)
    {short_from, _probes} = first_start_after(spans, first_byte - @long_span_bytes, 0, count, 0)

    case first_max_end_after(long_max_ends, first_byte, 0, tuple_size(long_max_ends), 0) do
      {long_from, _probes} when long_from < tuple_size(long_positions) ->
        min(short_from, elem(long_positions, long_from))

      _no_long_span_reaches ->
        short_from
    end
  end

  # ── Private: indexed lookup ──────────────────────────────────────────

  @typep byte_range :: {first_byte :: non_neg_integer(), end_byte :: integer()}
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
          non_neg_integer(),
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

  # ── Private: overlap collection ──────────────────────────────────────

  # Collect spans that overlap [line_start, line_end) starting from start_idx.
  # Stops once spans start past the line.
  @spec collect_overlapping(
          span_tuple(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [Span.t()]
        ) :: [Span.t()]
  defp collect_overlapping(_spans, count, idx, _line_start, _line_end, acc) when idx >= count do
    Enum.reverse(acc)
  end

  defp collect_overlapping(spans, count, idx, line_start, line_end, acc) do
    span = elem(spans, idx)
    collect_overlapping_by_span(spans, count, idx, line_start, line_end, acc, span)
  end

  defp collect_overlapping_by_span(
         _spans,
         _count,
         _idx,
         _line_start,
         line_end,
         acc,
         %Span{start_byte: start_byte}
       )
       when start_byte >= line_end do
    Enum.reverse(acc)
  end

  defp collect_overlapping_by_span(
         spans,
         count,
         idx,
         line_start,
         line_end,
         acc,
         %Span{end_byte: end_byte} = span
       )
       when end_byte > line_start do
    collect_overlapping(spans, count, idx + 1, line_start, line_end, [span | acc])
  end

  defp collect_overlapping_by_span(spans, count, idx, line_start, line_end, acc, _span) do
    collect_overlapping(spans, count, idx + 1, line_start, line_end, acc)
  end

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

  @spec build_segments(String.t(), non_neg_integer(), [Span.t()], t(), style_resolver() | nil) ::
          [styled_segment()]
  defp build_segments(line_text, line_start, spans, hl, resolver),
    do: paint_entries(line_text, Enum.map(spans, &span_entry(&1, line_start)), hl, resolver)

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

  Use this to pass to `styles_for_line/4` when you want to override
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
