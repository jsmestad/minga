defmodule MingaEditor.RenderModel.Window.RowLayout do
  @moduledoc """
  Every row each source line shows in an unwrapped window.

  A visible line shows a display group: the virtual lines above it, then its own row (or, for the first line of a
  closed fold, the fold's header), then the virtual lines below it. A line a closed fold hides shows nothing, and
  neither do the virtual lines anchored on it. Every other line has exactly one row of its own.

  The layout is built from the folds `MingaEditor.DisplayMap.closed_folds/2` merges and a sparse
  index of the visible lines that carry virtual lines, so building it and every query cost the number of folds and
  decorated lines, never the size of the document. Each query is logarithmic in those numbers.

  Ranks count rows from the top of the document. The row that carries a line's count is its own row or its fold's
  header; the rows above it in its group come first.

  Block decorations are not rows of this layout: a window that shows one is laid out by `MingaEditor.DisplayMap`.

  ## Wire groups

  A resident store groups rows the way the wire does: the row that carries a line's count starts a group, and the
  rows after it up to the next such row belong to it (docs/GUI_PROTOCOL.md, "Resident source lines"). So the rows a
  visible line `n` owns in a store are its own row (or header), the rows below it, and the rows above the next
  visible line. Line 0 also owns the rows above it, the leading run. `wire_group/2` answers that, and a line splice
  for `n` replaces exactly those rows.

  ## The viewport top

  An unwrapped window stores its top as an index among the lines its own folds leave visible, plus a row inside that
  line's display group (`MingaEditor.Viewport`). `top_rank/3` and `put_top_rank/4` convert between that and a rank;
  ranks are derived for each frame and never stored.
  """

  alias Minga.Core.Decorations
  alias Minga.Core.Decorations.VirtualText
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.FoldSplices
  alias MingaEditor.Viewport

  @enforce_keys [:folds, :decorated, :total_rows, :lines]
  defstruct folds: {}, decorated: {}, total_rows: 0, lines: 0

  @typedoc "Who closed a fold: the window (its header shows its first line) or a decoration (only a summary)."
  @type fold_kind :: :window | :decoration

  # One closed fold: its first and last line, the lines the folds before it hide, and who closed it.
  @typep fold_entry ::
           {first :: non_neg_integer(), last :: non_neg_integer(),
            hidden_before :: non_neg_integer(), fold_kind()}

  # One visible line with virtual lines: the line, its index among visible lines, its rows above and below in
  # display order with their counts, and the virtual rows of the decorated lines before it.
  @typep decorated_entry ::
           {line :: non_neg_integer(), visible :: non_neg_integer(), above :: [VirtualText.t()],
            above_count :: non_neg_integer(), below :: [VirtualText.t()],
            below_count :: non_neg_integer(), extra_before :: non_neg_integer()}

  @type t :: %__MODULE__{
          folds: tuple(),
          decorated: tuple(),
          total_rows: non_neg_integer(),
          lines: non_neg_integer()
        }

  @typedoc "What a line shows: its own row, a fold header that also stands for `hidden` lines, or nothing."
  @type role :: :line | {:header, hidden :: pos_integer()} | :hidden

  @typedoc "The role of a line that shows rows."
  @type visible_role :: :line | {:header, hidden :: pos_integer()}

  @typedoc "A visible line's display group: the virtual lines above it, its own row, the virtual lines below it."
  @type group :: {above :: [VirtualText.t()], visible_role(), below :: [VirtualText.t()]}

  @typedoc """
  Where a row sits in its line's display group: the line's own row (or header), or the `k`th row, from 0, of the
  run above or below it.
  """
  @type group_row :: :source_head | {:above, non_neg_integer()} | {:below, non_neg_integer()}

  @typedoc "One virtual line's content: its styled segments and its priority. Never its id."
  @type virtual_content :: {[VirtualText.segment()], integer()}

  @typedoc "What a line's rows show, independent of decoration ids, so equal content gives an equal term."
  @type signature :: {[virtual_content()], visible_role(), [virtual_content()]} | :hidden

  @typedoc """
  The row a visible line shows for itself: its own row, or the header of a closed fold it starts, by who closed the
  fold, with the number of lines the fold hides.
  """
  @type head :: :line | {:window_fold, pos_integer()} | {:decoration_fold, pos_integer()}

  @typedoc """
  The rows a visible line owns in a resident store, in order: the leading run (the virtual lines above line 0, and
  only for line 0), the line's own row or header, the virtual lines below it, then the next visible line and the
  virtual lines above it. `next` is nil for the last visible line.
  """
  @type wire_group ::
          {leading :: [VirtualText.t()], head(), below :: [VirtualText.t()],
           next :: {non_neg_integer(), [VirtualText.t()]} | nil}

  @typedoc """
  What a line's wire group shows, independent of decoration ids. The next line is named only when rows above it
  are part of the group, because those rows are known by it.
  """
  @type wire_signature ::
          {[virtual_content()], head(), [virtual_content()], non_neg_integer() | nil,
           [virtual_content()]}
          | :hidden

  @doc """
  Builds the layout of an unwrapped window from its fold map, its buffer's decorations, and the buffer's line
  count.

  Raises `ArgumentError` when the decorations hold a block decoration, because block rows are not part of this
  layout.
  """
  @spec new(FoldMap.t(), Decorations.t(), non_neg_integer()) :: t()
  def new(%FoldMap{}, %Decorations{block_decorations: [_ | _]}, _total_lines) do
    raise ArgumentError, "a row layout cannot hold block decorations"
  end

  def new(%FoldMap{} = fold_map, %Decorations{} = decorations, total_lines)
      when is_integer(total_lines) and total_lines >= 0 do
    folds =
      fold_map
      |> DisplayMap.closed_fold_headers(decorations)
      |> within_document(total_lines)
      |> fold_entries()

    {decorated, extra} = decorated_entries(folds, decorations, total_lines)

    %__MODULE__{
      folds: folds,
      decorated: decorated,
      total_rows: visible_lines(folds, total_lines) + extra,
      lines: total_lines
    }
  end

  # A fold may run past the last line, or start past it, when its range is older than an edit. It hides only the
  # lines the document has, so its last line is clamped to the document's, and a fold left with no hidden line is
  # dropped. Every query reads the folds from here, so none of them names a line the document does not have.
  @spec within_document([{non_neg_integer(), non_neg_integer(), fold_kind()}], non_neg_integer()) ::
          [{non_neg_integer(), non_neg_integer(), fold_kind()}]
  defp within_document(folds, total_lines) do
    for {first, last, kind} <- folds,
        last = min(last, total_lines - 1),
        first < last,
        do: {first, last, kind}
  end

  @spec visible_lines(tuple(), non_neg_integer()) :: non_neg_integer()
  defp visible_lines(_folds, 0), do: 0
  defp visible_lines(folds, total_lines), do: visible_index(folds, total_lines - 1) + 1

  @spec fold_entries([{non_neg_integer(), non_neg_integer(), fold_kind()}]) :: tuple()
  defp fold_entries(folds) do
    {entries, _hidden} =
      Enum.map_reduce(folds, 0, fn {first, last, kind}, hidden ->
        {{first, last, hidden, kind}, hidden + last - first}
      end)

    List.to_tuple(entries)
  end

  @spec decorated_entries(tuple(), Decorations.t(), non_neg_integer()) ::
          {tuple(), non_neg_integer()}
  defp decorated_entries(_folds, %Decorations{virtual_texts: []}, _total_lines), do: {{}, 0}

  defp decorated_entries(
         folds,
         %Decorations{virtual_texts: virtual_texts} = decorations,
         total_lines
       ) do
    lines =
      for %VirtualText{anchor: {line, _col}, placement: placement} <- virtual_texts,
          placement in [:above, :below],
          line < total_lines,
          uniq: true,
          do: line

    line_entries(folds, decorations, lines)
  end

  # Inline and end-of-line virtual text (inlay hints) adds no row, so a buffer with only those pays the one scan
  # above and never groups its virtual texts by line.
  @spec line_entries(tuple(), Decorations.t(), [non_neg_integer()]) ::
          {tuple(), non_neg_integer()}
  defp line_entries(_folds, _decorations, []), do: {{}, 0}

  defp line_entries(folds, decorations, lines) do
    cached = Decorations.build_vt_line_cache(decorations)

    {entries, extra} =
      lines
      |> Enum.sort()
      |> Enum.reject(&(search_role(folds, &1) == :hidden))
      |> Enum.map_reduce(0, fn line, extra ->
        {above, below} = Decorations.virtual_lines_for_line(cached, line)
        above_count = length(above)
        below_count = length(below)
        entry = {line, visible_index(folds, line), above, above_count, below, below_count, extra}
        {entry, extra + above_count + below_count}
      end)

    {List.to_tuple(entries), extra}
  end

  @doc """
  The layout of a window with no closed fold and no virtual line, for callers that ask only about folds and roles.

  It does not know the document's length, so `total_rows/1` is 0 and `row_at/2` answers `nil`. Use `new/3` when
  ranks are needed.
  """
  @spec none() :: t()
  def none, do: %__MODULE__{folds: {}, decorated: {}, total_rows: 0, lines: 0}

  @doc "Returns true when every line has exactly one row: no fold is closed and no line has a virtual line."
  @spec uniform?(t()) :: boolean()
  def uniform?(%__MODULE__{folds: {}, decorated: {}}), do: true
  def uniform?(%__MODULE__{}), do: false

  @doc "Returns the closed folds as `{first_line, last_line}`, ascending and disjoint."
  @spec folds(t()) :: [FoldSplices.fold()]
  def folds(%__MODULE__{folds: folds}),
    do: for({first, last, _hidden, _kind} <- Tuple.to_list(folds), do: {first, last})

  @doc "Returns the number of source lines the layout was built for."
  @spec line_count(t()) :: non_neg_integer()
  def line_count(%__MODULE__{lines: lines}), do: lines

  @doc "Returns what `line` shows."
  @spec role(t(), non_neg_integer()) :: role()
  def role(%__MODULE__{folds: folds}, line) when is_integer(line) and line >= 0,
    do: search_role(folds, line)

  @doc "Returns the rows a visible line shows, or `:hidden` for a line a closed fold hides."
  @spec group(t(), non_neg_integer()) :: group() | :hidden
  def group(%__MODULE__{folds: folds, decorated: decorated}, line)
      when is_integer(line) and line >= 0 do
    case search_role(folds, line) do
      :hidden ->
        :hidden

      role ->
        case decorated_at(decorated, line) do
          {^line, _visible, above, _, below, _, _} -> {above, role, below}
          _ -> {[], role, []}
        end
    end
  end

  @doc """
  Returns what a line's rows show, as a term that depends only on content: each virtual line's segments and
  priority, never its id. A hidden line's signature is `:hidden`.
  """
  @spec signature(t(), non_neg_integer()) :: signature()
  def signature(layout, line) do
    case group(layout, line) do
      :hidden -> :hidden
      {above, role, below} -> {Enum.map(above, &content/1), role, Enum.map(below, &content/1)}
    end
  end

  @spec content(VirtualText.t()) :: virtual_content()
  defp content(%VirtualText{segments: segments, priority: priority}), do: {segments, priority}

  @doc "Returns the number of rows in the window's whole document."
  @spec total_rows(t()) :: non_neg_integer()
  def total_rows(%__MODULE__{total_rows: total_rows}), do: total_rows

  @doc """
  Returns the rank of the row that carries `line`'s count: the line's own row, or its closed fold's header. A line
  a closed fold hides answers with its fold's header.
  """
  @spec line_rank(t(), non_neg_integer()) :: non_neg_integer()
  def line_rank(%__MODULE__{folds: folds, decorated: decorated}, line)
      when is_integer(line) and line >= 0 do
    head = header_line(folds, line)
    visible_index(folds, head) + rows_before_head(decorated, head)
  end

  @doc """
  Returns the rank of the first row of `line`'s display group, the first of the virtual lines above it. A line a
  closed fold hides answers with its fold header's group.
  """
  @spec group_start(t(), non_neg_integer()) :: non_neg_integer()
  def group_start(%__MODULE__{folds: folds, decorated: decorated}, line)
      when is_integer(line) and line >= 0 do
    head = header_line(folds, line)
    visible_index(folds, head) + extra_before(decorated, head)
  end

  @doc """
  Returns the line whose display group holds the row at `rank`, and where in the group the row sits, or `nil` past
  the last row.
  """
  @spec row_at(t(), non_neg_integer()) :: {non_neg_integer(), group_row()} | nil
  def row_at(%__MODULE__{total_rows: total_rows}, rank)
      when is_integer(rank) and rank >= total_rows,
      do: nil

  def row_at(%__MODULE__{folds: folds, decorated: decorated}, rank)
      when is_integer(rank) and rank >= 0 do
    case search_group_start(decorated, rank, 0, tuple_size(decorated) - 1, nil) do
      nil ->
        {line_at_visible(folds, rank), :source_head}

      {line, visible, _above, above_count, _below, below_count, extra} ->
        offset = rank - visible - extra

        cond do
          offset < above_count -> {line, {:above, offset}}
          offset == above_count -> {line, :source_head}
          offset <= above_count + below_count -> {line, {:below, offset - above_count - 1}}
          true -> {line_at_visible(folds, rank - extra - above_count - below_count), :source_head}
        end
    end
  end

  # ── Wire groups ──────────────────────────────────────────────────────────

  @doc """
  Returns the rows a line owns in a resident store, or `:hidden` for a line a closed fold hides.

  See "Wire groups" in the module documentation. Building every visible line's wire group in order gives every row
  of the layout exactly once.
  """
  @spec wire_group(t(), non_neg_integer()) :: wire_group() | :hidden
  def wire_group(%__MODULE__{folds: folds, decorated: decorated} = layout, line)
      when is_integer(line) and line >= 0 do
    case search_head(folds, line) do
      :hidden ->
        :hidden

      head ->
        {above, below} = virtual_rows(decorated, line)
        leading = if line == 0, do: above, else: []
        {leading, head, below, next_group(layout, head, line)}
    end
  end

  # The next visible line and the virtual lines above it: the line after a closed fold's last line, or the next one.
  @spec next_group(t(), head(), non_neg_integer()) :: {non_neg_integer(), [VirtualText.t()]} | nil
  defp next_group(%__MODULE__{lines: lines, decorated: decorated}, head, line) do
    next =
      case head do
        :line -> line + 1
        {_fold, hidden} -> line + hidden + 1
      end

    if next < lines, do: {next, elem(virtual_rows(decorated, next), 0)}
  end

  @spec virtual_rows(tuple(), non_neg_integer()) :: {[VirtualText.t()], [VirtualText.t()]}
  defp virtual_rows(decorated, line) do
    case decorated_at(decorated, line) do
      {^line, _visible, above, _, below, _, _} -> {above, below}
      _ -> {[], []}
    end
  end

  @doc """
  Returns what a line's wire group shows, as a term that depends only on content and on the lines its rows are
  known by. Two layouts show the same rows for a line exactly when their signatures for it are equal and the line,
  and the next line when it is named, are the same lines in both.
  """
  @spec wire_signature(t(), non_neg_integer()) :: wire_signature()
  def wire_signature(layout, line) do
    case wire_group(layout, line) do
      :hidden ->
        :hidden

      {leading, head, below, next} ->
        {next_line, next_above} =
          case next do
            {next_line, [_ | _] = above} -> {next_line, above}
            _ -> {nil, []}
          end

        {Enum.map(leading, &content/1), head, Enum.map(below, &content/1), next_line,
         Enum.map(next_above, &content/1)}
    end
  end

  @doc """
  Returns the lines, numbered before the frame's edits, whose wire groups show different rows in `new` than they did
  in `old`, ascending.

  `edit_splices` are the frame's edits, ascending and disjoint, addressed before them. A line an edit removes or
  inserts is not reported: the edit's own splice rebuilds it. Only the lines that can differ without an edit or a
  fold change are compared: each fold's first line, each line with virtual lines, and the visible line before each
  line with virtual lines above it, in both layouts. So the cost follows the number of folds and decorated lines,
  never the size of the document. A next line that an edit inserted is never the same line as before.
  """
  @spec changed_lines(t(), t(), [FoldSplices.splice()]) :: [non_neg_integer()]
  def changed_lines(%__MODULE__{} = old, %__MODULE__{} = new, edit_splices) do
    from_old =
      for base <- candidate_lines(old),
          current = FoldSplices.current_line(base, edit_splices),
          current != nil,
          do: {base, current}

    from_new =
      for current <- candidate_lines(new),
          base = FoldSplices.base_line(current, edit_splices),
          base != nil,
          do: {base, current}

    (from_old ++ from_new)
    |> Enum.uniq()
    |> Enum.reject(fn {base, current} ->
      wire_signature(old, base) == base_signature(new, current, edit_splices)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A line's signature in the layout after the edits, with the next line it names renumbered as before them.
  defp base_signature(layout, line, edit_splices) do
    case wire_signature(layout, line) do
      {leading, head, below, next_line, next_above} when is_integer(next_line) ->
        {leading, head, below, FoldSplices.base_line(next_line, edit_splices) || :inserted,
         next_above}

      signature ->
        signature
    end
  end

  @spec candidate_lines(t()) :: [non_neg_integer()]
  defp candidate_lines(%__MODULE__{folds: folds, decorated: decorated}) do
    headers = for {first, _last, _hidden, _kind} <- Tuple.to_list(folds), do: first

    decorated_lines =
      for {line, _visible, _above, above_count, _below, _below_count, _extra} <-
            Tuple.to_list(decorated),
          candidate <- [line | previous_visible(folds, line, above_count)],
          do: candidate

    headers ++ decorated_lines
  end

  # The visible line before `line`, whose wire group holds the rows above `line`.
  defp previous_visible(_folds, 0, _above_count), do: []
  defp previous_visible(_folds, _line, 0), do: []
  defp previous_visible(folds, line, _above_count), do: [header_line(folds, line - 1)]

  # ── The viewport top ─────────────────────────────────────────────────────

  @doc """
  Returns the rank of the row a stored viewport puts on top.

  The viewport's top is an index among the lines `fold_map` leaves visible, and its row anchor names a row inside
  that line's display group (`MingaEditor.Viewport.put_top_mixed/4`). A line a closed decoration fold hides resolves
  to the fold's group. A row anchor the group no longer has resolves to the nearest row it still has.
  """
  @spec top_rank(t(), Viewport.t(), FoldMap.t()) :: non_neg_integer()
  def top_rank(%__MODULE__{lines: 0}, %Viewport{}, %FoldMap{}), do: 0

  def top_rank(
        %__MODULE__{folds: folds, decorated: decorated} = layout,
        %Viewport{} = vp,
        fold_map
      ) do
    line = fold_map |> buffer_line(vp.top) |> min(layout.lines - 1)
    head = header_line(folds, line)
    {above, below} = virtual_rows(decorated, head)
    group_start(layout, head) + group_offset(vp, length(above), length(below))
  end

  @spec buffer_line(FoldMap.t(), non_neg_integer()) :: non_neg_integer()
  defp buffer_line(%FoldMap{} = fold_map, top) do
    if FoldMap.empty?(fold_map), do: top, else: FoldMap.visible_to_buffer(fold_map, top)
  end

  # The same row addresses `MingaEditor.DisplayMap` stores for a decorated top, with a group of one source row.
  defp group_offset(%Viewport{mixed_row_anchor: nil, visual_row_offset: 0}, _above, _below), do: 0
  defp group_offset(%Viewport{mixed_row_anchor: nil}, above, _below), do: above
  defp group_offset(%Viewport{mixed_row_anchor: :source_head}, above, _below), do: above

  defp group_offset(%Viewport{mixed_row_anchor: {:above, row}}, above, _below),
    do: min(row, above)

  defp group_offset(%Viewport{mixed_row_anchor: {:below, _row}}, above, 0), do: above

  defp group_offset(%Viewport{mixed_row_anchor: {:below, row}}, above, below),
    do: above + 1 + min(row, below - 1)

  @doc """
  Stores the row at `rank` as the viewport's top: the index of its group's line among the lines `fold_map` leaves
  visible, and the row's place in that group. The inverse of `top_rank/3`. A rank past the last row is clamped.
  """
  @spec put_top_rank(t(), Viewport.t(), FoldMap.t(), non_neg_integer()) :: Viewport.t()
  def put_top_rank(%__MODULE__{total_rows: 0}, %Viewport{} = vp, _fold_map, _rank),
    do: Viewport.put_top(vp, 0)

  def put_top_rank(%__MODULE__{} = layout, %Viewport{} = vp, %FoldMap{} = fold_map, rank)
      when is_integer(rank) and rank >= 0 do
    rank = min(rank, layout.total_rows - 1)
    {line, group_row} = row_at(layout, rank)

    top =
      if FoldMap.empty?(fold_map), do: line, else: FoldMap.buffer_to_visible(fold_map, line)

    put_group_row(vp, top, group_row, rank - group_start(layout, line))
  end

  defp put_group_row(vp, top, _group_row, 0), do: Viewport.put_top(vp, top)

  defp put_group_row(vp, top, group_row, offset),
    do: Viewport.put_top_mixed(vp, top, group_row, offset)

  # ── Folds ────────────────────────────────────────────────────────────────

  @spec search_role(tuple(), non_neg_integer()) :: role()
  defp search_role(folds, line) do
    case fold_at_or_before(folds, line) do
      {^line, last, _hidden, _kind} -> {:header, last - line}
      {_first, last, _hidden, _kind} when line <= last -> :hidden
      _ -> :line
    end
  end

  @spec search_head(tuple(), non_neg_integer()) :: head() | :hidden
  defp search_head(folds, line) do
    case fold_at_or_before(folds, line) do
      {^line, last, _hidden, :window} -> {:window_fold, last - line}
      {^line, last, _hidden, :decoration} -> {:decoration_fold, last - line}
      {_first, last, _hidden, _kind} when line <= last -> :hidden
      _ -> :line
    end
  end

  # The first line of the closed fold that holds `line`, or `line` itself.
  @spec header_line(tuple(), non_neg_integer()) :: non_neg_integer()
  defp header_line(folds, line) do
    case fold_at_or_before(folds, line) do
      {first, last, _hidden, _kind} when line <= last -> first
      _ -> line
    end
  end

  # A visible line's index among visible lines; a hidden line answers with its header's.
  # The same answer as `FoldMap.buffer_to_visible/2`.
  @spec visible_index(tuple(), non_neg_integer()) :: non_neg_integer()
  defp visible_index(folds, line) do
    case fold_at_or_before(folds, line) do
      nil -> line
      {first, last, hidden, _kind} when line <= last -> first - hidden
      {first, last, hidden, _kind} -> line - hidden - (last - first)
    end
  end

  # The line at a visible index: the inverse of `visible_index/2` on visible lines.
  @spec line_at_visible(tuple(), non_neg_integer()) :: non_neg_integer()
  defp line_at_visible(folds, visible) do
    case search_header(folds, visible, 0, tuple_size(folds) - 1, nil) do
      nil -> visible
      {first, _last, hidden, _kind} when visible == first - hidden -> first
      {first, last, hidden, _kind} -> visible + hidden + (last - first)
    end
  end

  # The last fold whose first line is at or before `line`.
  @spec fold_at_or_before(tuple(), non_neg_integer()) :: fold_entry() | nil
  defp fold_at_or_before(folds, line), do: search_fold(folds, line, 0, tuple_size(folds) - 1, nil)

  defp search_fold(_folds, _line, low, high, found) when low > high, do: found

  defp search_fold(folds, line, low, high, found) do
    middle = div(low + high, 2)

    case elem(folds, middle) do
      {first, _last, _hidden, _kind} = fold when first <= line ->
        search_fold(folds, line, middle + 1, high, fold)

      _fold ->
        search_fold(folds, line, low, middle - 1, found)
    end
  end

  # The last fold whose header's visible index is at or before `visible`.
  defp search_header(_folds, _visible, low, high, found) when low > high, do: found

  defp search_header(folds, visible, low, high, found) do
    middle = div(low + high, 2)

    case elem(folds, middle) do
      {first, _last, hidden, _kind} = fold when first - hidden <= visible ->
        search_header(folds, visible, middle + 1, high, fold)

      _fold ->
        search_header(folds, visible, low, middle - 1, found)
    end
  end

  # ── Virtual lines ────────────────────────────────────────────────────────

  # The virtual rows before the first row of a visible line's group.
  @spec extra_before(tuple(), non_neg_integer()) :: non_neg_integer()
  defp extra_before(decorated, line) do
    case decorated_at(decorated, line) do
      nil ->
        0

      {^line, _visible, _above, _, _below, _, extra} ->
        extra

      {_line, _visible, _above, above_count, _below, below_count, extra} ->
        extra + above_count + below_count
    end
  end

  # The virtual rows before the row that carries a visible line's count.
  @spec rows_before_head(tuple(), non_neg_integer()) :: non_neg_integer()
  defp rows_before_head(decorated, line) do
    case decorated_at(decorated, line) do
      {^line, _visible, _above, above_count, _below, _, extra} -> extra + above_count
      _ -> extra_before(decorated, line)
    end
  end

  # The last decorated line at or before `line`.
  @spec decorated_at(tuple(), non_neg_integer()) :: decorated_entry() | nil
  defp decorated_at(decorated, line),
    do: search_decorated(decorated, line, 0, tuple_size(decorated) - 1, nil)

  defp search_decorated(_decorated, _line, low, high, found) when low > high, do: found

  defp search_decorated(decorated, line, low, high, found) do
    middle = div(low + high, 2)

    case elem(decorated, middle) do
      {decorated_line, _, _, _, _, _, _} = entry when decorated_line <= line ->
        search_decorated(decorated, line, middle + 1, high, entry)

      _entry ->
        search_decorated(decorated, line, low, middle - 1, found)
    end
  end

  # The last decorated line whose group starts at or before `rank`.
  defp search_group_start(_decorated, _rank, low, high, found) when low > high, do: found

  defp search_group_start(decorated, rank, low, high, found) do
    middle = div(low + high, 2)

    case elem(decorated, middle) do
      {_line, visible, _, _, _, _, extra} = entry when visible + extra <= rank ->
        search_group_start(decorated, rank, middle + 1, high, entry)

      _entry ->
        search_group_start(decorated, rank, low, middle - 1, found)
    end
  end
end
