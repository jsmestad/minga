defmodule MingaEditor.Renderer.Composition do
  @moduledoc """
  Shared text composition pipeline for the semantic render path.

  Provides the pure operations on styled segment lists used by the window
  render-model builder (semantic 0x80 path):
  1. Conceal application (hide concealed text, insert replacements)
  2. Inline virtual text injection (splice ghost text at anchor columns)
  3. Text splitting at display column boundaries
  4. Invisible-character substitution (tabs → `→`, trailing spaces → `·`)

  All functions are pure calculations with no rendering or viewport
  dependencies. They operate on `[{text, Face.t()}]` styled segments
  and return styled segments.
  """

  alias Minga.Core.Decorations
  alias Minga.Core.Decorations.ConcealRange
  alias Minga.Core.Face
  alias Minga.Core.Unicode
  alias MingaEditor.UI.FontRegistry

  @type styled_segment :: {String.t(), Face.t()}

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  Applies conceal ranges to a list of styled segments.

  Walks segments and conceals together (both sorted by column position).
  Concealed text is removed and optionally replaced with a single
  replacement character.
  """
  @spec apply_conceals([styled_segment()], Decorations.t(), non_neg_integer()) ::
          [styled_segment()]
  def apply_conceals(segments, decorations, buf_line) do
    conceals = Decorations.conceals_for_line(decorations, buf_line)

    if conceals == [] do
      segments
    else
      do_apply_conceals(segments, conceals, %{line: buf_line, col: 0, acc: []})
    end
  end

  @doc """
  Injects inline virtual text segments into a styled segment list at their
  anchor column positions, displacing subsequent content rightward.
  """
  @spec inject_inline_virtual_text([styled_segment()], Decorations.t(), non_neg_integer()) ::
          [styled_segment()]
  def inject_inline_virtual_text(segments, decorations, buf_line) do
    inline_vts = Decorations.inline_virtual_texts_for_line(decorations, buf_line)

    if inline_vts == [] do
      segments
    else
      do_inject_inline(segments, inline_vts, 0, [])
    end
  end

  @doc """
  Runs the full composition pipeline on styled segments:
  merge_highlights → apply_conceals → inject_inline_virtual_text.

  Returns the final composed segments suitable for conversion to
  text + spans by the window render-model builder.
  """
  @spec compose_segments(
          [styled_segment()],
          Decorations.t(),
          non_neg_integer()
        ) :: [styled_segment()]
  def compose_segments(segments, decorations, buf_line) do
    segments
    |> apply_conceals(decorations, buf_line)
    |> inject_inline_virtual_text(decorations, buf_line)
  end

  @doc """
  Replaces visible whitespace markers in composed styled segments.

  Tabs render as `→` plus fill spaces to the next tab stop. Trailing spaces render as `·`. Marker segments use `whitespace_face`, preserving the original face for non-whitespace runs.
  """
  @spec apply_invisible_chars([styled_segment()], pos_integer(), Face.t() | nil) :: [
          styled_segment()
        ]
  def apply_invisible_chars(segments, tab_width, whitespace_face) do
    present_whitespace(segments, tab_width, true, whitespace_face)
  end

  @doc """
  Expands tabs to deterministic tab-stop text and optionally shows invisibles.

  With `show_invisible` disabled, each tab becomes spaces using its source face.
  With it enabled, the first cell is `→`, fill cells remain spaces, and the
  marker uses `whitespace_face`. Trailing spaces become `·` only when visible.
  """
  @spec present_whitespace(
          [styled_segment()],
          pos_integer(),
          boolean(),
          Face.t() | nil
        ) :: [styled_segment()]
  def present_whitespace(segments, tab_width, show_invisible, whitespace_face) do
    cond do
      whitespace_untouched?(segments, show_invisible) ->
        Enum.reject(segments, fn {text, _face} -> text == "" end)

      show_invisible != true and Enum.all?(segments, &ascii_with_tabs?/1) ->
        expand_ascii_tabs(segments, tab_width)

      true ->
        present_whitespace_by_grapheme(segments, tab_width, show_invisible, whitespace_face)
    end
  end

  # Printable ASCII and tabs have one column per byte apart from the tabs, so with invisibles hidden the
  # per-grapheme pass only splits each segment at its tabs and fills each to the next tab stop in the segment's
  # face. Tab-indented sources, such as Go, take this path on nearly every line.
  @spec ascii_with_tabs?(styled_segment()) :: boolean()
  defp ascii_with_tabs?({text, _face}), do: ascii_with_tabs_text?(text)

  @spec ascii_with_tabs_text?(binary()) :: boolean()
  defp ascii_with_tabs_text?(<<byte, rest::binary>>) when byte >= 0x20 and byte <= 0x7E,
    do: ascii_with_tabs_text?(rest)

  defp ascii_with_tabs_text?(<<?\t, rest::binary>>), do: ascii_with_tabs_text?(rest)
  defp ascii_with_tabs_text?(<<>>), do: true
  defp ascii_with_tabs_text?(_other), do: false

  @spec expand_ascii_tabs([styled_segment()], pos_integer()) :: [styled_segment()]
  defp expand_ascii_tabs(segments, tab_width) do
    {parts, _col} =
      Enum.reduce(segments, {[], 0}, fn {text, face}, {acc, col} ->
        text
        |> :binary.split("\t", [:global])
        |> expand_ascii_pieces(face, col, tab_width, acc)
      end)

    Enum.reverse(parts)
  end

  # Each piece but the last is followed by one tab.
  @spec expand_ascii_pieces([binary()], Face.t(), non_neg_integer(), pos_integer(), [
          styled_segment()
        ]) ::
          {[styled_segment()], non_neg_integer()}
  defp expand_ascii_pieces([piece], face, col, _tab_width, acc),
    do: {flush_run(acc, piece, face), col + byte_size(piece)}

  defp expand_ascii_pieces([piece | rest], face, col, tab_width, acc) do
    col = col + byte_size(piece)
    fill = tab_fill(col, tab_width)
    acc = [{tab_presentation(fill, false), face} | flush_run(acc, piece, face)]
    expand_ascii_pieces(rest, face, col + fill, tab_width, acc)
  end

  # Printable ASCII has no tab to expand, and one grapheme per byte, so each segment already is the single run
  # the per-grapheme pass would rebuild. A trailing space matters only when invisibles are shown.
  @spec whitespace_untouched?([styled_segment()], boolean()) :: boolean()
  defp whitespace_untouched?(segments, show_invisible) do
    Enum.all?(segments, fn {text, _face} -> Unicode.printable_ascii?(text) end) and
      not (show_invisible == true and ends_with_space?(segments))
  end

  @spec ends_with_space?([styled_segment()]) :: boolean()
  defp ends_with_space?(segments) do
    case segments |> Enum.reverse() |> Enum.find(fn {text, _face} -> text != "" end) do
      {text, _face} -> :binary.last(text) == ?\s
      nil -> false
    end
  end

  @spec present_whitespace_by_grapheme(
          [styled_segment()],
          pos_integer(),
          boolean(),
          Face.t() | nil
        ) ::
          [styled_segment()]
  defp present_whitespace_by_grapheme(segments, tab_width, show_invisible, whitespace_face) do
    face = marker_face(whitespace_face)
    full_text = Enum.map_join(segments, fn {text, _} -> text end)
    trailing_idx = trailing_ws_start_index(full_text)

    {result, _col, _idx} =
      Enum.reduce(segments, {[], 0, 0}, fn {text, segment_face}, {acc, col, idx} ->
        {segment_parts, new_col, new_idx} =
          transform_segment_text(
            text,
            segment_face,
            col,
            idx,
            tab_width,
            trailing_idx,
            show_invisible,
            face
          )

        {segment_parts ++ acc, new_col, new_idx}
      end)

    Enum.reverse(result)
  end

  @doc """
  Converts a list of composed styled segments into {text, [Span.t()]}
  for the semantic window path.

  The text is the concatenation of all segment texts. Spans are built
  from each segment's Face, with display column coordinates.

  `surface_bg` is the background the row is drawn on (the theme's editor background). Syntax faces inherit that color from the `"default"` face, so a segment whose background equals it has no background of its own: its span carries `bg: 0`, and frontends draw it on whatever band the row shows, such as the cursorline. A segment with any other background keeps it.
  """
  @spec segments_to_text_and_spans([styled_segment()], non_neg_integer(), FontRegistry.t()) ::
          {String.t(), [Minga.RenderModel.Window.Span.t()], FontRegistry.t()}
  def segments_to_text_and_spans(segments, surface_bg, %FontRegistry{} = font_registry)
      when is_integer(surface_bg) do
    alias Minga.RenderModel.Window.Span

    {spans_rev, text_parts, _col, font_registry} =
      Enum.reduce(segments, {[], [], 0, font_registry}, fn
        {text, face}, {spans, parts, col, registry} ->
          width = Unicode.display_width(text)

          if width > 0 do
            {font_id, registry} = font_id_for_face(face, registry)

            span =
              face |> Span.from_face(col, col + width, font_id) |> Span.on_surface(surface_bg)

            {[span | spans], [text | parts], col + width, registry}
          else
            {spans, parts, col, registry}
          end
      end)

    {text_parts |> Enum.reverse() |> Enum.join(), Enum.reverse(spans_rev), font_registry}
  end

  @spec font_id_for_face(Face.t(), FontRegistry.t()) ::
          {non_neg_integer(), FontRegistry.t()}
  defp font_id_for_face(%Face{font_family: nil}, %FontRegistry{} = registry), do: {0, registry}

  defp font_id_for_face(%Face{font_family: family}, %FontRegistry{} = registry)
       when is_binary(family) do
    {font_id, updated_registry, _new?} = FontRegistry.get_or_register(registry, family)
    {font_id, updated_registry}
  end

  # ── Invisible character substitution (private) ─────────────────────────

  @spec marker_face(Face.t() | nil) :: Face.t()
  defp marker_face(nil), do: Face.new()
  defp marker_face(%Face{} = face), do: face

  @spec transform_segment_text(
          String.t(),
          Face.t(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer(),
          boolean(),
          Face.t()
        ) :: {[styled_segment()], non_neg_integer(), non_neg_integer()}
  defp transform_segment_text(
         text,
         face,
         col,
         idx,
         tab_width,
         trailing_idx,
         show_invisible,
         ws_face
       ) do
    graphemes = String.graphemes(text)

    {parts, current_run, current_face, new_col, new_idx} =
      Enum.reduce(graphemes, {[], "", face, col, idx}, fn g, {parts, run, run_face, c, i} ->
        case g do
          "\t" ->
            fill = tab_fill(c, tab_width)
            tab_text = tab_presentation(fill, show_invisible)
            tab_face = tab_face(show_invisible, face, ws_face)
            parts = flush_run(parts, run, run_face)
            {[{tab_text, tab_face} | parts], "", face, c + fill, i + 1}

          " " when show_invisible and i >= trailing_idx ->
            parts = flush_run(parts, run, run_face)
            {[{"·", ws_face} | parts], "", face, c + 1, i + 1}

          _ ->
            w = Unicode.grapheme_width(g)
            {p, r, f, nc} = append_grapheme(parts, run, run_face, face, g, c + w)
            {p, r, f, nc, i + 1}
        end
      end)

    parts = flush_run(parts, current_run, current_face)
    {parts, new_col, new_idx}
  end

  @spec tab_face(boolean(), Face.t(), Face.t()) :: Face.t()
  defp tab_face(true, _source_face, whitespace_face), do: whitespace_face
  defp tab_face(false, source_face, _whitespace_face), do: source_face

  @spec tab_presentation(pos_integer(), boolean()) :: String.t()
  defp tab_presentation(fill, true), do: "→" <> String.duplicate(" ", fill - 1)
  defp tab_presentation(fill, false), do: String.duplicate(" ", fill)

  @spec flush_run([styled_segment()], String.t(), Face.t()) :: [styled_segment()]
  defp flush_run(parts, "", _face), do: parts
  defp flush_run(parts, run, face), do: [{run, face} | parts]

  @spec append_grapheme(
          [styled_segment()],
          String.t(),
          Face.t(),
          Face.t(),
          String.t(),
          non_neg_integer()
        ) :: {[styled_segment()], String.t(), Face.t(), non_neg_integer()}
  defp append_grapheme(parts, run, run_face, face, g, new_col) when run_face == face do
    {parts, run <> g, face, new_col}
  end

  defp append_grapheme(parts, run, run_face, face, g, new_col) do
    {flush_run(parts, run, run_face), g, face, new_col}
  end

  @spec tab_fill(non_neg_integer(), pos_integer()) :: pos_integer()
  defp tab_fill(col, tab_width), do: tab_width - rem(col, tab_width)

  @spec trailing_ws_start_index(String.t()) :: non_neg_integer()
  defp trailing_ws_start_index(text) do
    {last_non_ws, _} =
      text
      |> String.graphemes()
      |> Enum.reduce({0, 0}, fn g, {last, idx} ->
        case g do
          " " -> {last, idx + 1}
          "\t" -> {last, idx + 1}
          _ -> {idx + 1, idx + 1}
        end
      end)

    last_non_ws
  end

  # ── Inline virtual text injection (private) ──────────────────────────────

  @spec do_inject_inline(
          [styled_segment()],
          [Decorations.VirtualText.t()],
          non_neg_integer(),
          [styled_segment()]
        ) :: [styled_segment()]
  defp do_inject_inline([], remaining_vts, _col, acc) do
    vt_segments = Enum.flat_map(remaining_vts, fn vt -> vt.segments end)
    Enum.reverse(acc, vt_segments)
  end

  defp do_inject_inline(segments, [], _col, acc) do
    Enum.reverse(acc, segments)
  end

  defp do_inject_inline(
         [{seg_text, seg_style} | rest_segs],
         [%{anchor: {_l, anchor_col}} = vt | rest_vts],
         col,
         acc
       ) do
    seg_width = Unicode.display_width(seg_text)
    seg_end = col + seg_width

    inject_at_position(
      {seg_text, seg_style},
      rest_segs,
      vt,
      rest_vts,
      col,
      seg_end,
      anchor_col,
      acc
    )
  end

  @spec inject_at_position(
          styled_segment(),
          [styled_segment()],
          Decorations.VirtualText.t(),
          [Decorations.VirtualText.t()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [styled_segment()]
        ) :: [styled_segment()]
  defp inject_at_position(seg, rest_segs, vt, rest_vts, col, _seg_end, anchor_col, acc)
       when anchor_col <= col do
    do_inject_inline([seg | rest_segs], rest_vts, col, vt.segments ++ acc)
  end

  defp inject_at_position(
         {seg_text, seg_style},
         rest_segs,
         vt,
         rest_vts,
         col,
         seg_end,
         anchor_col,
         acc
       )
       when anchor_col < seg_end do
    split_at = anchor_col - col
    {before_text, after_text} = Unicode.split_at_display_col(seg_text, split_at)
    after_part = if after_text != "", do: [{after_text, seg_style}], else: []
    new_acc = after_part ++ Enum.concat(vt.segments, [{before_text, seg_style} | acc])
    do_inject_inline(rest_segs, rest_vts, seg_end, new_acc)
  end

  defp inject_at_position(
         {seg_text, seg_style},
         rest_segs,
         vt,
         rest_vts,
         _col,
         seg_end,
         _anchor_col,
         acc
       ) do
    do_inject_inline(rest_segs, [vt | rest_vts], seg_end, [{seg_text, seg_style} | acc])
  end

  # ── Conceal application (private) ──────────────────────────────────────

  @typep conceal_ctx :: %{
           line: non_neg_integer(),
           col: non_neg_integer(),
           acc: [styled_segment()]
         }

  @dialyzer {:nowarn_function, do_apply_conceals: 3}
  @dialyzer {:nowarn_function, apply_conceal_from_start: 7}
  @dialyzer {:nowarn_function, apply_conceal_mid_segment: 7}
  @dialyzer {:nowarn_function, maybe_emit_replacement: 5}

  @spec do_apply_conceals([styled_segment()], [ConcealRange.t()], conceal_ctx()) ::
          [styled_segment()]
  defp do_apply_conceals([], _conceals, ctx), do: Enum.reverse(ctx.acc)
  defp do_apply_conceals(segments, [], ctx), do: Enum.reverse(ctx.acc, segments)

  defp do_apply_conceals(
         [{seg_text, seg_style} | rest_segs],
         [%ConcealRange{} = conceal | rest_conceals] = conceals,
         ctx
       ) do
    seg_width = Unicode.display_width(seg_text)
    seg_end = ctx.col + seg_width

    {_sl, sc} = conceal.start_pos
    {el, ec} = conceal.end_pos
    conceal_start = if elem(conceal.start_pos, 0) < ctx.line, do: 0, else: sc
    conceal_end = if el > ctx.line, do: seg_end + 1, else: ec

    if conceal_start >= seg_end do
      do_apply_conceals(
        rest_segs,
        conceals,
        %{ctx | col: seg_end, acc: [{seg_text, seg_style} | ctx.acc]}
      )
    else
      if conceal_start <= ctx.col do
        apply_conceal_from_start(
          {seg_text, seg_style},
          rest_segs,
          conceal,
          rest_conceals,
          seg_end,
          conceal_end,
          ctx
        )
      else
        apply_conceal_mid_segment(
          {seg_text, seg_style},
          rest_segs,
          conceal,
          rest_conceals,
          seg_end,
          conceal_start,
          ctx
        )
      end
    end
  end

  @spec apply_conceal_from_start(
          styled_segment(),
          [styled_segment()],
          ConcealRange.t(),
          [ConcealRange.t()],
          non_neg_integer(),
          non_neg_integer(),
          conceal_ctx()
        ) :: [styled_segment()]
  defp apply_conceal_from_start(
         {seg_text, seg_style},
         rest_segs,
         conceal,
         rest_conceals,
         seg_end,
         conceal_end,
         ctx
       ) do
    if conceal_end >= seg_end do
      replacement_acc = maybe_emit_replacement(ctx.acc, conceal, ctx.col, ctx.line, seg_style)

      if conceal_end == seg_end do
        do_apply_conceals(rest_segs, rest_conceals, %{ctx | col: seg_end, acc: replacement_acc})
      else
        do_apply_conceals(
          rest_segs,
          [conceal | rest_conceals],
          %{ctx | col: seg_end, acc: replacement_acc}
        )
      end
    else
      replacement_acc = maybe_emit_replacement(ctx.acc, conceal, ctx.col, ctx.line, seg_style)
      drop_cols = conceal_end - ctx.col
      {_before, after_text} = Unicode.split_at_display_col(seg_text, drop_cols)

      if after_text != "" do
        do_apply_conceals(
          [{after_text, seg_style} | rest_segs],
          rest_conceals,
          %{ctx | col: conceal_end, acc: replacement_acc}
        )
      else
        do_apply_conceals(
          rest_segs,
          rest_conceals,
          %{ctx | col: seg_end, acc: replacement_acc}
        )
      end
    end
  end

  @spec apply_conceal_mid_segment(
          styled_segment(),
          [styled_segment()],
          ConcealRange.t(),
          [ConcealRange.t()],
          non_neg_integer(),
          non_neg_integer(),
          conceal_ctx()
        ) :: [styled_segment()]
  defp apply_conceal_mid_segment(
         {seg_text, seg_style},
         rest_segs,
         conceal,
         rest_conceals,
         seg_end,
         conceal_start,
         ctx
       ) do
    split_at = conceal_start - ctx.col
    {before_text, after_text} = Unicode.split_at_display_col(seg_text, split_at)

    before_acc = if before_text != "", do: [{before_text, seg_style} | ctx.acc], else: ctx.acc

    if after_text != "" do
      do_apply_conceals(
        [{after_text, seg_style} | rest_segs],
        [conceal | rest_conceals],
        %{ctx | col: conceal_start, acc: before_acc}
      )
    else
      do_apply_conceals(
        rest_segs,
        [conceal | rest_conceals],
        %{ctx | col: seg_end, acc: before_acc}
      )
    end
  end

  @spec maybe_emit_replacement(
          [styled_segment()],
          ConcealRange.t(),
          non_neg_integer(),
          non_neg_integer(),
          Face.t()
        ) :: [styled_segment()]
  defp maybe_emit_replacement(acc, %ConcealRange{replacement: nil}, _col, _line, _seg_style),
    do: acc

  defp maybe_emit_replacement(acc, conceal, col, line, seg_style) do
    {sl, sc} = conceal.start_pos
    conceal_start_on_line = if sl < line, do: 0, else: sc

    if col <= conceal_start_on_line do
      merged_style = Decorations.merge_style_props(seg_style, conceal.replacement_style)
      [{conceal.replacement, merged_style} | acc]
    else
      acc
    end
  end
end
